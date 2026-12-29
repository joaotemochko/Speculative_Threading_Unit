// =============================================================================
// stu_sim.cpp — testbench Verilator. Compilado com -DTOP=<classe> -DNCORES=N
// -DTW=<commits por ciclo>, de duas formas:
//   -DBASELINE : cluster original do núcleo (referência "sem STU")
//   (padrão)   : stu_cluster, uma STU por par de harts (--stu=máscara; 0 desliga)
//
// Imprime uma linha "RESULT chave=valor ...". pc_hash cobre a sequência de PCs
// arquiteturais do hart 0 (próprios + épocas aceitas do worker) e ram_hash a
// memória final: com um hart ativo, ambos têm que ser iguais aos da referência.
// Com mais harts ativos, h<i>_* traz o mesmo por hart.
//
//   stu_sim [--stu=M] [--compose=0|1] [--warm=0|1] [--rd-lat=N] [--wr-lat=N] [--max-cycles=N] [--pcs=arq] [--dump=arq]
//           [--irq-every=N] [--verbose] prog.elf
// =============================================================================
#define STR_(x) #x
#define STR(x) STR_(x)
#include STR(TOP.h)
using Top = TOP;
#include "verilated.h"
#include "soc_model.h"

static uint64_t g_cycle = 0;
double sc_time_stamp() { return (double)g_cycle; }

template <typename T> static uint64_t bits(const T& v, int lsb, int w) {
    uint64_t x = (uint64_t)(v >> lsb);
    return w >= 64 ? x : (x & ((1ULL << w) - 1));
}
template <std::size_t N> static uint64_t bits(const VlWide<N>& v, int lsb, int w) {
    uint64_t r = 0;
    for (int i = 0; i < w; i += 32) r |= (uint64_t)v[(lsb + i) / 32] << i;   // campos alinhados a 32
    return w >= 64 ? r : (r & ((1ULL << w) - 1));
}
static void fnv(uint64_t& h, uint64_t v) { h = (h ^ v) * 0x100000001b3ULL; h ^= h >> 29; }

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint64_t max_cycles = 20000000; int rd_lat = 10, wr_lat = 2, stu = -1, compose = 1, warm = 0; uint64_t irq_every = 0;
    bool verbose = false; std::string elf, pcs, dump;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        auto val = [&](const char* k) -> const char* { size_t n = strlen(k); return a.compare(0, n, k) == 0 ? a.c_str() + n : nullptr; };
        if (const char* v = val("--max-cycles=")) max_cycles = strtoull(v, 0, 0);
        else if (const char* v = val("--rd-lat=")) rd_lat = atoi(v);
        else if (const char* v = val("--wr-lat=")) wr_lat = atoi(v);
        else if (const char* v = val("--stu=")) stu = atoi(v);
        else if (const char* v = val("--compose=")) compose = atoi(v);
        else if (const char* v = val("--warm=")) warm = atoi(v);
        else if (const char* v = val("--irq-every=")) irq_every = strtoull(v, 0, 0);
        else if (const char* v = val("--pcs=")) pcs = v;
        else if (const char* v = val("--dump=")) dump = v;
        else if (a == "--verbose") verbose = true;
        else if (a[0] != '-') elf = a;
        else { fprintf(stderr, "opção desconhecida: %s\n", a.c_str()); return 2; }
    }
    Soc soc(16);
    ElfInfo info;
    if (elf.empty() || !load_elf(elf.c_str(), soc, info)) return 2;
    if (info.syms.count("tohost")) soc.tohost_addr = info.syms["tohost"];
    uint64_t roi_b = info.syms.count("roi_begin") ? info.syms["roi_begin"] : 0;
    uint64_t roi_e = info.syms.count("roi_end") ? info.syms["roi_end"] : 0;
    FILE* pf = pcs.empty() ? nullptr : fopen(pcs.c_str(), "w");

    Top* top = new Top;
    top->clk = 0; top->rst_n = 0; top->mem_ack = 0; top->mem_error = 0; top->mtime = 0;
    top->timer_irq = 0; top->software_irq = 0; top->external_irq = 0; top->s_external_irq = 0;
    top->reset_vector = info.entry;
#ifndef BASELINE
    top->stu_enable = stu & ((1 << (NCORES / 2)) - 1); top->stu_compose_en = compose; top->stu_warm_en = warm;
#endif
    for (int i = 0; i < 5; i++) { top->clk = 0; top->eval(); top->clk = 1; top->eval(); }
    top->clk = 0; top->eval(); top->rst_n = 1;

    struct { bool busy = false, we = false, unc = false; int count = 0; uint64_t addr = 0, strb = 0; uint32_t d[16]; } mp;
    uint64_t last = 0, xfers = 0;
    struct Hart { uint64_t instr = 0, pch = 0xcbf29ce484222325ULL, c0 = 0, c1 = 0, i0 = 0, i1 = 0; } H[NCORES];
    std::vector<uint64_t> spec[NCORES];         // PCs da época em curso em cada worker
    bool th_done = false; int ret = 0;

    // IPI: fica pendente até o hart acordar e efetivar instruções dele mesmo
    uint32_t ipi = 0; uint64_t ipi_n[NCORES] = {}, own[NCORES] = {};
    uint64_t spin = info.syms.count("spin") ? info.syms["spin"] : 0;
    if (rd_lat < 1 || wr_lat < 1) { fprintf(stderr, "latência mínima: 1\n"); return 2; }
    auto arch = [&](int hart, uint64_t pc) {
        if (pc == spin) return;
        Hart& h = H[hart];
        h.instr++; fnv(h.pch, pc); last = g_cycle;
        if (pf && !hart) fprintf(pf, "%lx %lu\n", (unsigned long)pc, (unsigned long)g_cycle);
        if (roi_b && pc == roi_b) { h.c0 = g_cycle; h.i0 = h.instr; }
        if (roi_e && pc == roi_e) { h.c1 = g_cycle; h.i1 = h.instr; }
    };

    for (g_cycle = 0; g_cycle < max_cycles; g_cycle++) {
        if (g_cycle % 100 == 0 && g_cycle) soc.mtime++;
        uint64_t ti = 0, si = 0;
        for (int h = 0; h < NCORES; h++) {
            ti |= (uint64_t)(soc.mtime >= soc.mtimecmp[h]) << h;
            si |= (uint64_t)(soc.msip[h] & 1) << h;
        }
#ifndef BASELINE
        // interrupções periódicas aos workers: a STU tem que devolvê-lo
        if (irq_every && g_cycle % irq_every == 0 && g_cycle)
            for (int h = 1; h < NCORES; h += 2) if (!(ipi >> h & 1)) { ipi |= 1u << h; ipi_n[h] = own[h]; }
        si |= ipi;
#endif
        top->mtime = soc.mtime; top->timer_irq = ti; top->software_irq = si;

        top->mem_ack = 0; top->mem_error = 0;
        if (mp.busy && mp.count == 0) {
            bool ok = true;
            for (int w = 0; w < 16; w++) top->mem_rdata[w] = 0;
            if (mp.we) {
                for (int dw = 0; dw < 8; dw++) {
                    uint8_t be = mp.strb >> (8 * dw);
                    if (!be) continue;
                    uint64_t aw = (mp.addr & ~63ULL) + 8 * dw;
                    uint64_t data = mp.d[2 * dw] | ((uint64_t)mp.d[2 * dw + 1] << 32);
                    if (soc.tohost_addr && aw == (soc.tohost_addr & ~7ULL) && (data & 1)) { th_done = true; ret = (int)(data >> 1); }
                    if (mp.unc) ok &= soc.uncached_write(aw, data, be);
                    else if (uint8_t* p = soc.ptr(aw)) { for (int i = 0; i < 8; i++) if (be >> i & 1) p[i] = data >> (8 * i); }
                    else ok = false;
                }
            } else if (mp.unc) {
                int lane = (mp.addr >> 3) & 7; uint64_t v = 0;
                ok = soc.uncached_read(mp.addr & ~7ULL, (mp.strb >> (8 * lane)) & 0xFF, v);
                top->mem_rdata[2 * lane] = (uint32_t)v; top->mem_rdata[2 * lane + 1] = v >> 32;
            } else {
                uint8_t* p = soc.ptr(mp.addr & ~63ULL);
                if (p) for (int w = 0; w < 16; w++) { uint32_t v; memcpy(&v, p + 4 * w, 4); top->mem_rdata[w] = v; }
                else ok = false;
            }
            top->mem_ack = 1; top->mem_error = !ok; xfers++;
        }
        top->clk = 0; top->eval();

        if (!mp.busy && top->mem_req) {
            mp.busy = true; mp.addr = top->mem_addr; mp.we = top->mem_we; mp.unc = top->mem_uncached; mp.strb = top->mem_wstrb;
            for (int w = 0; w < 16; w++) mp.d[w] = top->mem_wdata[w];
            mp.count = mp.we ? wr_lat : rd_lat;
        }

        for (int h = 0; h < NCORES; h++) {
            bool sp = false;
#ifndef BASELINE
            sp = (h & 1) && bits(top->stu_spec, h / 2, 1);
#endif
            for (int s = h * TW; s < (h + 1) * TW; s++)
                if (bits(top->trace_valid, s, 1)) {
                    uint64_t pc = bits(top->trace_pc, 64 * s, 64);
                    if (sp) spec[h].push_back(pc); else { own[h]++; arch(h, pc); }
                }
            if (own[h] > ipi_n[h] + 1) ipi &= ~(1u << h);
        }
#ifndef BASELINE
        for (int p = 0; p < NCORES / 2; p++) {
            bool e = bits(top->stu_epoch, p, 1), c = bits(top->stu_commit, p, 1), q = bits(top->stu_squash, p, 1);
            auto& v = spec[2 * p + 1];
            if (c) { for (uint64_t pc : v) arch(2 * p, pc); }
            if (e || c || q) v.clear();
            if (verbose && (e || c || q))
                fprintf(stderr, "%lu STU%d %s%s%s\n", (unsigned long)g_cycle, p, e ? "EPOCA " : "", c ? "COMMIT " : "", q ? "SQUASH" : "");
        }
#endif
        top->clk = 1; top->eval();
        if (mp.busy) { if (mp.count == 0) mp.busy = false; else mp.count--; }
        if (th_done || soc.finished) break;
        if (g_cycle - last > 200000) { fprintf(stderr, "TRAVOU no ciclo %lu\n", (unsigned long)g_cycle); ret = 4; break; }
    }
    if (soc.finished) ret = soc.exit_code;
    else if (!th_done && !ret) ret = 5;

    if (!dump.empty()) { FILE* f = fopen(dump.c_str(), "w"); for (uint64_t i = 0; i + 8 <= soc.ram_size; i += 8) { uint64_t v; memcpy(&v, &soc.ram[i], 8); if (v) fprintf(f, "%lx %lx\n", (unsigned long)(0x80000000 + i), (unsigned long)v); } fclose(f); }
    // tohost guarda o próprio código de saída; o restante da RAM é comparado
    uint64_t rh = 0xcbf29ce484222325ULL;
    for (uint64_t i = 0; i + 8 <= soc.ram_size; i += 8) { uint64_t v; memcpy(&v, &soc.ram[i], 8); if (v) { fnv(rh, i); fnv(rh, v); } }
    // só os dados: sem as pilhas, onde ficam restos de laços de espera
    uint64_t dh = 0xcbf29ce484222325ULL, top_ = info.syms.count("__stack_top") ? info.syms["__stack_top"] - 0x80000000 - NCORES * 0x4000 : 0;
    for (uint64_t i = 0; i < top_; i += 8) { uint64_t v; memcpy(&v, &soc.ram[i], 8); if (v) { fnv(dh, i); fnv(dh, v); } }
    auto roi = [&](int i, uint64_t& c, uint64_t& n) {
        bool ok = H[i].c1 > H[i].c0; c = ok ? H[i].c1 - H[i].c0 : g_cycle; n = ok ? H[i].i1 - H[i].i0 : H[i].instr;
    };
    uint64_t rc, ri; roi(0, rc, ri);
    printf("RESULT ret=%d cycles=%lu instr=%lu roi_cycles=%lu roi_instr=%lu pc_hash=%016lx ram_hash=%016lx xfers=%lu",
           ret, (unsigned long)g_cycle, (unsigned long)H[0].instr, (unsigned long)rc, (unsigned long)ri,
           (unsigned long)H[0].pch, (unsigned long)rh, (unsigned long)xfers);
    if (NCORES > 2) printf(" data_hash=%016lx", (unsigned long)dh);
    if (NCORES > 2)
        for (int i = 0; i < NCORES; i++) {
            roi(i, rc, ri);
            printf(" h%d_cycles=%lu h%d_instr=%lu h%d_hash=%016lx", i, (unsigned long)rc, i, (unsigned long)ri, i, (unsigned long)H[i].pch);
        }
#ifndef BASELINE
    static const char* nm[] = {"miss_avoided", "cyc_par", "cyc_commit", "cyc_fork", "merges", "regs_sent", "unprofitable",
                               "opaque_loops", "l0_loops", "disc_instr", "spec_instr", "sq_int", "sq_sync", "sq_exc",
                               "sq_exit", "sq_reg", "sq_mem", "commits", "forks_l2", "forks_l1"};
    for (int p = 0; p < NCORES / 2; p++)
        for (int i = 0; i < 20; i++) {
            if (p) printf(" s%d_", p); else printf(" ");
            printf("%s=%lu", nm[i], (unsigned long)bits(top->stu_stats, 640 * p + 32 * i, 32));
        }
#endif
    printf("\n");
    if (pf) fclose(pf);
    top->final(); delete top;
    return ret;
}
