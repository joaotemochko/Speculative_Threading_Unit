// =============================================================================
// stu_sim_nax.cpp — testbench Verilator do SoC de 2 harts do NaxRiscv, com e sem STU.
//   -DBASELINE : SoC original (referência "sem STU"); (padrão): com a STU no par
//
// Memória TileLink atrás da L2 (--lat=ciclos até o 1º beat, 8 bytes por ciclo).
// Saída do programa: 0x10000000 = código, 0x10000008/C = hash do estado final, que o
// próprio hart 0 calcula lendo a memória (as caches são write-back).
// pc_hash cobre os PCs arquiteturais do hart 0: os próprios + as épocas aceitas.
//
//   sim [--lat=N] [--max-cycles=N] [--pcs=arq] [--stu=0|1] [--compose=0|1]
//       [--irq-every=N] [--verbose] [--hang=N] prog.elf
// 0x10000010 = console: cada byte vai para a saída padrão (usado pelo Linux, tests/linux).
// =============================================================================
#define STR_(x) #x
#define STR(x) STR_(x)
#include STR(TOP.h)
using Top = TOP;
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>
typedef uint64_t u64;
static u64 g_cycle = 0;
double sc_time_stamp() { return (double)g_cycle; }
static void fnv(u64& h, u64 v) { h = (h ^ v) * 0x100000001b3ULL; h ^= h >> 29; }

static const u64 RB = 0x80000000ULL, RS = 64u << 20;
static std::vector<uint8_t> ram(RS, 0);
static std::map<std::string, u64> syms;
static bool load_elf(const char* path) {
    FILE* f = fopen(path, "rb"); if (!f) { perror(path); return false; }
    std::vector<uint8_t> d; fseek(f, 0, SEEK_END); d.resize(ftell(f)); fseek(f, 0, SEEK_SET);
    size_t n = fread(d.data(), 1, d.size(), f); fclose(f);
    if (n < 64 || memcmp(d.data(), "\177ELF\2", 5)) return false;
    auto g = [&](size_t o, int w) { u64 v = 0; memcpy(&v, &d[o], w); return v; };
    u64 ph = g(32, 8), sh = g(40, 8);
    for (u64 i = 0; i < g(56, 2); i++) {
        size_t p = ph + i * g(54, 2); if (g(p, 4) != 1) continue;
        u64 off = g(p + 8, 8), pa = g(p + 24, 8), fs = g(p + 32, 8), ms = g(p + 40, 8);
        if (pa < RB || pa + ms > RB + RS) { fprintf(stderr, "segmento fora da RAM\n"); return false; }
        memcpy(&ram[pa - RB], &d[off], fs);
    }
    for (u64 i = 0; i < g(60, 2); i++) {
        size_t s = sh + i * g(58, 2); if (g(s + 4, 4) != 2) continue;
        u64 st = g(sh + g(s + 40, 4) * g(58, 2) + 24, 8);
        for (u64 k = 0; k < g(s + 32, 8) / 24; k++) { size_t e = g(s + 24, 8) + 24 * k; syms[(const char*)&d[st + g(e, 4)]] = g(e + 8, 8); }
    }
    return true;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    u64 max_cycles = 100000000, irq_every = 0, hang = 100000, sample = 0, lpc = 0; int lat = 40, stu = 1, compose = 1, mainh = 0; bool verbose = false; std::string elf, pcs;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        auto val = [&](const char* k) -> const char* { size_t n = strlen(k); return a.compare(0, n, k) == 0 ? a.c_str() + n : nullptr; };
        if (const char* v = val("--max-cycles=")) max_cycles = strtoull(v, 0, 0);
        else if (const char* v = val("--sample=")) sample = strtoull(v, 0, 0);
        else if (const char* v = val("--main=")) mainh = atoi(v);     // hart que roda main()
        else if (const char* v = val("--hang=")) hang = strtoull(v, 0, 0);
        else if (const char* v = val("--lat=")) lat = atoi(v);
        else if (const char* v = val("--stu=")) stu = atoi(v);
        else if (const char* v = val("--compose=")) compose = atoi(v);
        else if (const char* v = val("--irq-every=")) irq_every = strtoull(v, 0, 0);
        else if (const char* v = val("--pcs=")) pcs = v;
        else if (a == "--verbose") verbose = true;
        else if (a[0] == '+') continue;
        else if (a[0] != '-') elf = a;
        else { fprintf(stderr, "opção desconhecida: %s\n", a.c_str()); return 2; }
    }
    if (elf.empty() || !load_elf(elf.c_str())) return 2;
    auto sym = [&](const char* n) { auto i = syms.find(n); return i == syms.end() ? 0 : i->second & 0xffffffffffULL; };
    const u64 rb = sym("roi_begin"), re = sym("roi_end"), spin = sym("spin");
    if (mainh) {                                 // troca o 'bnez a0, idle' de crt_nax.S por 'beqz': quem dorme é o hart 0
        u64 o = sym("_start") - RB; int k = 0;
        while (k < 256 && ((ram[o + k + 1] << 8 | ram[o + k]) & 0xE383) != 0xE101) k += 2;
        if (k == 256) { fprintf(stderr, "--main: desvio não encontrado\n"); return 2; }
        ram[o + k + 1] ^= 0x20;
    }
    FILE* pf = pcs.empty() ? nullptr : fopen(pcs.c_str(), "w");

    Top* top = new Top;
    top->clk = 0; top->reset = 1; top->peripheral_custom_mei = 0; top->peripheral_custom_sei = 0;
    top->mem_node_bus_a_ready = 0; top->mem_node_bus_d_valid = 0; top->mem_node_bus_d_payload_param = 0;
    top->mem_node_bus_d_payload_denied = 0; top->mem_node_bus_d_payload_corrupt = 0;
    top->peripheral_emulated_node_bus_a_ready = 1; top->peripheral_emulated_node_bus_d_valid = 0;
    top->peripheral_emulated_node_bus_d_payload_param = 0; top->peripheral_emulated_node_bus_d_payload_denied = 0;
    top->peripheral_emulated_node_bus_d_payload_corrupt = 0;
#ifndef BASELINE
    top->stu_enable = stu; top->stu_compose = compose;
#endif
    for (int i = 0; i < 10; i++) { top->clk = 0; top->eval(); top->clk = 1; top->eval(); }
    top->clk = 0; top->eval(); top->reset = 0;

    struct Rsp { u64 at, addr; int beats, src, size; bool data; };
    std::deque<Rsp> q; int beat = 0;            // respostas em ordem, um beat por ciclo
    int wleft = 0; u64 waddr = 0;               // rajada de escrita em curso
    struct { bool v = false, rd = false; int src = 0, size = 0; } io;
    u64 pch = 0xcbf29ce484222325ULL, instr = 0, c0 = 0, c1 = 0, i0 = 0, i1 = 0, last = 0, rds = 0, wrs = 0, hash = 0, w1 = 0;
    bool done = false; int ret = 5; std::vector<u64> ep; int eph = 1; bool irq = false; u64 irq_n = 0;
    auto arch = [&](u64 pc) {
        if (pc == spin) return;
        instr++; fnv(pch, pc); last = g_cycle; lpc = pc;
        if (pf) fprintf(pf, "%lx %lu\n", (unsigned long)pc, (unsigned long)g_cycle);
        if (rb && pc == rb && !c0) { c0 = g_cycle; i0 = instr; }
        if (re && pc == re) { c1 = g_cycle; i1 = instr; }
    };
    for (g_cycle = 0; g_cycle < max_cycles && !done; g_cycle++) {
#ifndef BASELINE
        if (irq_every && g_cycle % irq_every == 0 && g_cycle > 2000 && !irq) { irq = true; irq_n = w1; }
#endif
        top->peripheral_custom_mei = irq;
        bool dv = !q.empty() && q.front().at <= g_cycle;
        top->mem_node_bus_a_ready = q.size() < 16;
        top->mem_node_bus_d_valid = dv;
        if (dv) {
            Rsp& r = q.front();
            top->mem_node_bus_d_payload_opcode = r.data; top->mem_node_bus_d_payload_source = r.src; top->mem_node_bus_d_payload_size = r.size;
            u64 v = 0; if (r.data && r.addr + 8 * beat + 8 <= RS) memcpy(&v, &ram[r.addr + 8 * beat], 8);
            top->mem_node_bus_d_payload_data = v;
        }
        top->peripheral_emulated_node_bus_a_ready = !io.v;
        top->peripheral_emulated_node_bus_d_valid = io.v;
        top->peripheral_emulated_node_bus_d_payload_opcode = io.rd; top->peripheral_emulated_node_bus_d_payload_source = io.src;
        top->peripheral_emulated_node_bus_d_payload_size = io.size; top->peripheral_emulated_node_bus_d_payload_data = 0;
        top->clk = 0; top->eval();

        // memória
        if (dv && top->mem_node_bus_d_ready && ++beat == q.front().beats) { q.pop_front(); beat = 0; }
        if (top->mem_node_bus_a_valid && top->mem_node_bus_a_ready) {
            int sz = top->mem_node_bus_a_payload_size, beats = sz > 3 ? 1 << (sz - 3) : 1; u64 a = top->mem_node_bus_a_payload_address;
            if (top->mem_node_bus_a_payload_opcode == 4) { q.push_back({g_cycle + lat, a & ~7ULL, beats, (int)top->mem_node_bus_a_payload_source, sz, true}); rds++; }
            else {
                if (!wleft) { wleft = beats; waddr = a & ~7ULL; wrs++; }
                u64 d = top->mem_node_bus_a_payload_data; uint8_t m = top->mem_node_bus_a_payload_mask;
                for (int i = 0; i < 8; i++) if ((m >> i & 1) && waddr + i < RS) ram[waddr + i] = d >> (8 * i);
                waddr += 8;
                if (--wleft == 0) q.push_back({g_cycle + lat, 0, 1, (int)top->mem_node_bus_a_payload_source, sz, false});
            }
        }
        // dispositivo de saída
        if (io.v && top->peripheral_emulated_node_bus_d_ready) io.v = false;
        else if (!io.v && top->peripheral_emulated_node_bus_a_valid) {
            io.v = true; io.rd = top->peripheral_emulated_node_bus_a_payload_opcode == 4;
            io.src = top->peripheral_emulated_node_bus_a_payload_source; io.size = top->peripheral_emulated_node_bus_a_payload_size;
            u64 a = top->peripheral_emulated_node_bus_a_payload_address & 0xfff, d = top->peripheral_emulated_node_bus_a_payload_data;
            if (!io.rd) {
                if (a == 0) { ret = (int)d; done = true; }
                if (a == 16) { putchar((int)(d & 0xff)); if ((d & 0xff) == '\n') fflush(stdout); }
                if (a == 8) hash = (hash & ~0xffffffffULL) | d;
                if (a == 12) hash = (hash & 0xffffffffULL) | d << 32;
            }
        }
        // instruções efetivadas
        int sp = 0;                              // quem está emprestado, por hart
#ifndef BASELINE
        sp = top->stu_spec;
#endif
        const u64 p0[2] = {top->trace_harts_0_pc_0, top->trace_harts_0_pc_1}, p1[2] = {top->trace_harts_1_pc_0, top->trace_harts_1_pc_1};
        auto own = [&](int h, u64 pc) { if (h == mainh) arch(pc); else { w1++; last = g_cycle; } };
        for (int h = 0; h < 2; h++) for (int s = 0; s < 2; s++)
            if ((h ? top->trace_harts_1_mask : top->trace_harts_0_mask) >> s & 1) { u64 pc = (h ? p1 : p0)[s]; if (sp >> h & 1) { ep.push_back(pc); eph = h; } else own(h, pc); }
        if (irq && w1 > irq_n + 3) irq = false;
#ifndef BASELINE
        if (top->stu_commit) for (u64 pc : ep) own(!eph, pc);
        if (top->stu_epoch || top->stu_commit || top->stu_squash) {
            if (verbose) fprintf(stderr, "%lu %s%s%s n=%zu\n", (unsigned long)g_cycle, top->stu_epoch ? "EPOCA " : "", top->stu_commit ? "COMMIT " : "", top->stu_squash ? "SQUASH" : "", ep.size());
            ep.clear();
        }
#endif
        top->clk = 1; top->eval();
        if (sample && g_cycle % sample == 0) fprintf(stderr, "PC %lu %lx\n", (unsigned long)g_cycle, (unsigned long)lpc);
        if (g_cycle - last > hang) { fprintf(stderr, "TRAVOU no ciclo %lu\n", (unsigned long)g_cycle); ret = 4; break; }
    }
    bool ok = c1 > c0;
    printf("RESULT ret=%d cycles=%lu instr=%lu roi_cycles=%lu roi_instr=%lu pc_hash=%016lx ram_hash=%016lx rds=%lu wrs=%lu",
           ret, (unsigned long)g_cycle, (unsigned long)instr, (unsigned long)(ok ? c1 - c0 : g_cycle), (unsigned long)(ok ? i1 - i0 : instr),
           (unsigned long)pch, (unsigned long)hash, (unsigned long)rds, (unsigned long)wrs);
#ifndef BASELINE
    static const char* nm[] = {"miss_avoided", "cyc_par", "cyc_commit", "cyc_fork", "merges", "regs_sent", "unprofitable",
                               "opaque_loops", "l0_loops", "disc_instr", "spec_instr", "sq_int", "sq_sync", "sq_exc",
                               "sq_exit", "sq_reg", "sq_mem", "commits", "forks_l2", "forks_l1"};
    for (int i = 0; i < 20; i++) printf(" %s=%u", nm[i], top->stu_stats[i]);
#endif
    printf("\n"); if (pf) fclose(pf);
    top->final(); delete top;
    return ret;
}
