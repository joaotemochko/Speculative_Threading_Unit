// limite.cpp — estudo de limite: quanto dois núcleos renderiam repassando dependências?
// Lê o log de commits do Spike (stdin) e reagenda o trecho medido em vários modelos ideais.
//   limite INI FIM < log       (INI/FIM = endereços de roi_begin/roi_end em hexadecimal)
// Modelos (núcleo parecido com o NaxRiscv: decodifica 2, ROB 64, 2 ALUs, 1 load, 1 store, 1 FPU):
//   um      : um núcleo
//   largo   : um núcleo duas vezes maior (4 de largura, ROB 128): teto do paralelismo de instrução
//   fino/L  : cada instrução vai para o núcleo onde termina antes; operando do outro núcleo custa L
//   fino4/L : o mesmo, com as duas frentes de busca somadas
//   bloco/L : blocos de G instruções alternam entre os núcleos; RAW de registrador e de memória é
//             repassado em L ciclos após o produtor efetivar, sem nunca cancelar; o melhor G
//   comp/L  : bloco + composição da STU (r = r + x inteiro não espera o outro núcleo)
// São tetos: a fronteira do bloco e quem é o último escritor são sempre adivinhados certo.
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_map>
#include <vector>
typedef uint64_t u64; typedef uint32_t u32;
enum { ALU, BR, MUL, DIV, FP, FDIV, LD, ST, SYS };
struct I { u64 pc, addr = 0, val = 0; u32 lt = 1; int8_t s[3] = {-1, -1, -1}, d = -1; uint8_t op = ALU, sz = 0; bool self = false, miss = false; int p[3] = {-1, -1, -1}, pm = -1; };
static std::vector<I> T;

static void dec(I& i, u32 w, int len) {
    auto S = [&](int k, int r, bool f) { if (f || r) i.s[k] = r + (f ? 32 : 0); };
    if (len == 4) {
        int op = w & 127, f3 = w >> 12 & 7, r1 = w >> 15 & 31, r2 = w >> 20 & 31, f7 = w >> 25, rd = w >> 7 & 31;
        switch (op) {
        case 0x03: i.op = LD; i.sz = 1 << (f3 & 3); S(0, r1, 0); break;
        case 0x07: i.op = LD; i.sz = 1 << (f3 & 3); S(0, r1, 0); break;
        case 0x23: i.op = ST; i.sz = 1 << (f3 & 3); S(0, r1, 0); S(1, r2, 0); break;
        case 0x27: i.op = ST; i.sz = 1 << (f3 & 3); S(0, r1, 0); S(1, r2, 1); break;
        case 0x13: case 0x1b: S(0, r1, 0); i.self = f3 == 0 && rd == r1; break;
        case 0x33: case 0x3b: S(0, r1, 0); S(1, r2, 0); if (f7 == 1) i.op = f3 & 4 ? DIV : MUL; else i.self = (f3 == 0 || f3 == 4 || f3 >= 6) && (rd == r1 || rd == r2); break;
        case 0x63: i.op = BR; S(0, r1, 0); S(1, r2, 0); break;
        case 0x67: i.op = BR; S(0, r1, 0); break;
        case 0x6f: i.op = BR; break;
        case 0x2f: i.op = SYS; i.sz = 1 << (f3 & 3); S(0, r1, 0); S(1, r2, 0); break;
        case 0x43: case 0x47: case 0x4b: case 0x4f: i.op = FP; S(0, r1, 1); S(1, r2, 1); S(2, w >> 27, 1); break;
        case 0x53: { int k = f7 >> 2; i.op = (k == 3 || k == 11) ? FDIV : FP; bool xi = k == 0x1a || k == 0x1e; S(0, r1, !xi); if (k < 0x08 || k == 0x14) S(1, r2, 1); break; }
        case 0x0f: case 0x73: i.op = SYS; break;
        }
        return;
    }
    int q = w & 3, f3 = w >> 13 & 7, r = w >> 7 & 31, r2 = w >> 2 & 31, a = (w >> 7 & 7) + 8, b = (w >> 2 & 7) + 8;
    if (q == 0) {
        if (f3 == 0) S(0, 2, 0);
        else { bool st = f3 & 4, fp = (f3 & 3) == 1; i.op = st ? ST : LD; i.sz = (f3 & 3) == 2 ? 4 : 8; S(0, a, 0); if (st) S(1, b, fp); }
    } else if (q == 1) {
        if (f3 <= 1) { S(0, r, 0); i.self = true; }
        else if (f3 == 3 && r == 2) { S(0, 2, 0); i.self = true; }
        else if (f3 == 4) { S(0, a, 0); if ((w >> 10 & 3) == 3) { S(1, b, 0); i.self = true; } }
        else if (f3 == 5) i.op = BR;
        else if (f3 >= 6) { i.op = BR; S(0, a, 0); }
    } else {
        if (f3 == 0) S(0, r, 0);
        else if (f3 == 1 || f3 == 2 || f3 == 3) { i.op = LD; i.sz = f3 == 2 ? 4 : 8; S(0, 2, 0); }
        else if (f3 == 4) { bool add = w >> 12 & 1; if (!r2) { i.op = BR; S(0, r, 0); } else { S(1, r2, 0); if (add) { S(0, r, 0); i.self = true; } } }
        else { i.op = ST; i.sz = f3 == 6 ? 4 : 8; S(0, 2, 0); S(1, r2, f3 == 5); }
    }
}

struct Slots {      // vagas por ciclo de uma unidade
    std::vector<std::pair<u64, uint8_t>> v; int w;
    Slots(int w = 1) : v(1 << 14, {~0ULL, 0}), w(w) {}
    u64 take(u64 c, int busy = 1) {
        for (;; c++) { auto& e = v[c & (v.size() - 1)]; if (e.first != c) { e = {c, 0}; } if (e.second < w) { for (int k = 0; k < busy; k++) { auto& x = v[(c + k) & (v.size() - 1)]; if (x.first != c + k) x = {c + k, 0}; x.second++; } return c; } }
    }
    u64 peek(u64 c) { for (;; c++) { auto& e = v[c & (v.size() - 1)]; if (e.first != c || e.second < w) return c; } }
};
struct L1 { u64 t[64][4]; u32 a[64][4], n = 0; L1() { memset(t, 255, sizeof t); memset(a, 0, sizeof a); }
    bool hit(u64 l) { int s = l & 63, v = 0; for (int k = 0; k < 4; k++) { if (t[s][k] == l) { a[s][k] = ++n; return true; } if (a[s][k] < a[s][v]) v = k; } t[s][v] = l; a[s][v] = ++n; return false; }
    void inv(u64 l) { for (int k = 0; k < 4; k++) if (t[l & 63][k] == l) { t[l & 63][k] = ~0ULL; a[l & 63][k] = 0; } } };
struct Core {
    int W, R; Slots al, ld{1}, st{1}, mu{1}, fp{1}; std::vector<u64> rob; u64 n = 0, fc = 0, cc = 0; int fs = 0, cs = 0; L1 c;
    Core(int W, int R) : W(W), R(R), al(W), ld(W / 2), st(W / 2), mu(W / 2), fp(W / 2), rob(R, 0) {}
    u64 fetch(u64 lo) { lo = std::max(lo, rob[n % R]); if (lo > fc) { fc = lo; fs = 0; } u64 r = fc; if (++fs == W) { fc++; fs = 0; } return r; }
    u64 commit(u64 t) { t = std::max(t, cc); if (t > cc) { cc = t; cs = 0; } else if (cs == W) { cc++; cs = 0; } cs++; rob[n++ % R] = cc; return cc; }
};
static const int FRONT = 8, REDIR = 4;     // busca -> emissão; fim do desvio -> busca nova
static int lat(int op) { static const int L[] = {1, 1, 3, 20, 9, 24, 4, 1, 10}; return L[op]; }
static Slots& unit(Core& c, int op) { switch (op) { case MUL: case DIV: return c.mu; case FP: case FDIV: return c.fp; case LD: return c.ld; case ST: case SYS: return c.st; default: return c.al; } }

// --- por laço ----------------------------------------------------------------
// Cada laço vira tarefas de K iterações. Um registrador que a tarefa lê e a anterior escreveu é
// "conhecido" se andou em passo constante, ou se é redução inteira (só r = r + x o usa).
//   par  : as duas tarefas começam juntas e a dupla seguinte só depois do commit das duas (STU atual)
//   roda : a tarefa t começa quando t-2 foi aceita (os núcleos trocam de papel)
//   O    : ciclos parados por commit.  L: atraso do repasse; -1 = RAW cancela e a tarefa refaz em série
struct Pol { const char* n; bool roda; int O, Lr, Lm, R, W, H = 0; };   // H: volta para casa ao fim do laço
                                                                      //     // R/W: linhas lidas/escritas que o especulativo guarda
static const Pol PS[] = {{"atual", 0, 35, -1, -1, 56, 22}, {"R112", 0, 35, -1, -1, 112, 22}, {"R224", 0, 35, -1, -1, 224, 22}, {"R224W56", 0, 35, -1, -1, 224, 56}, {"+mem", 0, 35, -1, 10, 224, 56}, {"+reg", 0, 35, 10, -1, 224, 56},
    {"+r+m", 0, 35, 10, 10, 224, 56}, {"O15", 0, 15, -1, -1, 224, 56}, {"O15+r+m", 0, 15, 10, 10, 224, 56}, {"roda15", 1, 15, -1, -1, 224, 56}, {"roda15+rm", 1, 15, 10, 10, 224, 56}, {"sem lim.", 1, 0, 10, 10, 1 << 30, 1 << 30},
    {"par35real", 0, 35, -1, 10, 128, 22}, {"par15real", 0, 15, -1, 10, 128, 22}, {"roda35real", 1, 35, -1, 10, 128, 22, 60}, {"roda15real", 1, 15, -1, 10, 128, 22, 60}};
enum { NP = 16 };
struct Inst { u32 a, b; std::vector<u32> it; int par = -1; bool sys = false; u64 um = 0; u64 g[NP] = {}; int K[NP] = {}; u64 pc = 0; };   // it = inícios de iteração
static Core X[2] = {{2, 64}, {2, 64}}; static u64 now = 0;
static std::vector<u64> dn, cm; static std::vector<std::vector<bool>> kn;       // kn[iteração][reg]: valor previsível
static u64 seg(Core& k, u32 a, u32 b, u64 t0, u32 pa, int Lr, int Lm, const std::vector<bool>* pred, bool& bad, int R = 1 << 30, int WM = 1 << 30, u32* cut = nullptr) {
    static std::unordered_map<u64, int> rs, ws; static int ep = 0; int nr = 0, nw = 0; if (cut) { ep++; if (rs.size() > 100000) rs.clear(); if (ws.size() > 100000) ws.clear(); }
    u64 redir = t0, e = t0;
    for (u32 n = a; n < b; n++) {
        I& i = T[n];
        if (cut && i.sz) { int& e1 = (i.op == LD ? rs : ws)[i.addr >> 6]; if (e1 != ep) { e1 = ep; (i.op == LD ? nr : nw)++; } if (nr > R || nw > WM) { *cut = n; return e; } }
        u64 f = k.fetch(redir), r = f + FRONT; bool dv = i.op == DIV || i.op == FDIV;
        for (int j = 0; j < 3; j++) { int p = i.p[j]; if (p < (int)pa) continue; u64 t = dn[p];
            if (p < (int)a) { int q = i.s[j]; if (!pred || (*pred)[q] || (T[p].self && i.self && i.d == q)) continue; if (Lr < 0) { bad = true; return 0; } t = cm[p] + Lr; } r = std::max(r, t); }
        if (i.pm >= (int)a) r = std::max(r, dn[i.pm]);
        else if (i.pm >= (int)pa && pred) { if (Lm >= 0) r = std::max(r, cm[i.pm] + Lm); else if (r < cm[i.pm] + 4) { bad = true; return 0; } }
        u64 d = unit(k, i.op).take(r, dv ? 16 : 1) + i.lt; dn[n] = d; if (i.miss) redir = std::max(redir, d + REDIR); e = cm[n] = k.commit(d);
    }
    return e;
}
static void lacos() {
    // cache: a do núcleo único, igual para todos
    { L1 c; std::unordered_map<u64, bool> seen; for (auto& i : T) { i.lt = lat(i.op); if (i.op == LD || i.op == ST) { u64 l = i.addr >> 6; bool& w = seen[l]; if (!c.hit(l) && i.op == LD) i.lt += w ? 16 : 60; w = true; } } }
    dn.assign(T.size(), 0); cm.assign(T.size(), 0);
    // instâncias: pilha de laços abertos; desvio para trás tomado abre ou continua um laço
    std::vector<Inst> V; std::vector<std::pair<u64, u64>> key; std::vector<int> st; std::vector<int> dep; int d = 0; std::vector<u64> hi;
    for (u32 n = 0; n + 1 < T.size(); n++) {
        I& i = T[n]; u64 nx = T[n + 1].pc; if (i.op != BR) continue; bool call = i.d == 1, ret = i.d < 0 && i.s[0] == 1 && i.s[1] < 0;
        if (call) { d++; continue; } if (ret) { d--; while (!st.empty() && dep[st.back()] > d) { V[st.back()].b = n; st.pop_back(); } continue; }
        while (!st.empty() && dep[st.back()] == d && (nx < key[st.back()].first || (nx > hi[st.back()] && i.pc <= hi[st.back()] ))) { V[st.back()].b = n + 1; st.pop_back(); }
        if (nx <= i.pc) {
            int f = -1; for (int k = (int)st.size() - 1; k >= 0; k--) if (dep[st[k]] == d && key[st[k]].first == nx) { f = k; break; }
            if (f >= 0) { while ((int)st.size() > f + 1) { V[st.back()].b = n + 1; st.pop_back(); } int v = st[f]; hi[v] = std::max(hi[v], i.pc); V[v].it.push_back(n + 1); }
            else { Inst v; v.a = n + 1; v.b = T.size(); v.it.push_back(n + 1); v.par = st.empty() ? -1 : st.back(); st.push_back(V.size()); V.push_back(v); key.push_back({nx, i.pc}); hi.push_back(i.pc); dep.push_back(d); }
        } else if (!st.empty() && dep[st.back()] == d && n + 1 == V[st.back()].b) {}
    }
    { std::vector<u32> cs(T.size() + 1, 0); for (u32 n = 0; n < T.size(); n++) cs[n + 1] = cs[n] + (T[n].op == SYS); for (auto& v : V) v.sys = cs[v.b] != cs[v.a]; }   // FENCE/AMO/CSR no corpo: a STU não especula
    // valores dos registradores no início de cada iteração, para saber o que é previsível
    std::unordered_map<u64, std::vector<int>> S; for (size_t v = 0; v < V.size(); v++) S[key[v].first].push_back(v);
    std::vector<std::vector<std::pair<u32, u64>>> W(64); for (u32 n = 0; n < T.size(); n++) if (T[n].d > 0) W[T[n].d].push_back({n, T[n].val});
    auto at = [&](int r, u32 n) { auto& w = W[r]; auto it = std::lower_bound(w.begin(), w.end(), std::make_pair(n, (u64)0)); return it == w.begin() ? 0 : (it - 1)->second; };
    for (auto& kv : S) {
        u64 best[NP] = {}; int bk[NP] = {}; std::vector<u64> keep[NP]; std::vector<int> L; u64 ni = 0; for (int v : kv.second) if (V[v].it.size() >= 3 && !V[v].sys) { L.push_back(v); ni += V[v].it.size(); }
        if (L.empty()) continue;
        for (int v : L) { bool b = false; now += 1000; X[0].fc = now; X[0].cc = now; V[v].um = seg(X[0], V[v].a, V[v].b, now, V[v].a, 0, 0, nullptr, b) - now; now += V[v].um; }
        std::vector<std::vector<std::vector<bool>>> P(L.size());
        for (size_t x = 0; x < L.size(); x++) { auto& it = V[L[x]].it; P[x].assign(it.size(), std::vector<bool>(64, false)); for (size_t j = 2; j < it.size(); j++) for (int r = 1; r < 64; r++) { u64 a = at(r, it[j - 2]), b = at(r, it[j - 1]), c = at(r, it[j]); P[x][j][r] = r < 32 ? c - b == b - a : c == b; } }
        for (int p = 0; p < NP; p++) for (int K = 1; K <= 1024; K *= 2) {
            std::vector<u64> g; u64 tot = 0; bool any = false;
            for (size_t x = 0; x < L.size(); x++) {
                Inst& v = V[L[x]]; auto& it = v.it; size_t nt = (it.size() + K - 1) / K; now += 1000; u64 t0 = now, end = now, c1 = now, s1 = now; const Pol& q = PS[p]; u64 gain = 0;
                if ((int)it.size() > K + 2) {
                    any = true; u64 c2 = now; int fails = 0;       // c1/c2: commit da tarefa anterior e da retrasada
                    for (size_t t = 0; t < nt; t++) {
                        u32 a = it[t * K], b = t + 1 < nt ? it[(t + 1) * K] : v.b, pa = t ? it[(t - 1) * K] : a; Core& k = X[t & 1]; bool bad = false; u32 cut = 0; bool first = q.roda ? t == 0 : !(t & 1);
                        u64 s = q.roda ? (t < 2 ? now + (t ? 10 : 0) : std::max(c2 + q.O, s1 + 10)) : (t & 1 ? s1 : (t ? c1 + q.O : now));
                        k.fc = std::max(k.fc, s); u64 e = first ? seg(k, a, b, s, a, 0, 0, nullptr, bad) : seg(k, a, b, s, pa, q.Lr, q.Lm, &P[x][t * K], bad, q.R, q.W, &cut);
                        if (bad) { s = c1 + q.O; k.fc = std::max(k.fc, s); bad = false; e = seg(k, a, b, s, a, 0, 0, nullptr, bad); if (++fails >= 3 && fails * 2 > (int)t) { fails = -1; break; } }
                        if (cut) { u64 z = std::max(e, c1) + q.O; X[0].fc = std::max(X[0].fc, z); e = seg(X[0], cut, b, z, cut, 0, 0, nullptr, bad); }
                        e = std::max(e, c1); s1 = s; c2 = c1; c1 = e; end = e;
                    }
                    if (nt % 2 == 0) end += q.H;                // terminou no núcleo emprestado: devolve os registradores
                    if (fails >= 0 && end - t0 < v.um) gain = v.um - (end - t0);
                    now = std::max(end, now) + 1000;
                }
                g.push_back(gain); tot += gain;
            }
            if (tot > best[p]) { best[p] = tot; keep[p] = g; bk[p] = K; } if (!any) break;
        }
        for (int p = 0; p < NP; p++) if (best[p]) for (size_t x = 0; x < L.size(); x++) { V[L[x]].g[p] = keep[p][x]; V[L[x]].K[p] = bk[p]; V[L[x]].pc = kv.first; }
    }
    // aninhamento: ou o laço de fora, ou os de dentro
    now += 1000; X[0].fc = now; X[0].cc = now; bool b = false; u64 um = seg(X[0], 0, T.size(), now, 0, 0, 0, nullptr, b) - now;
    if (getenv("LACOS")) {                 // onde está o ganho: laço, entradas, iterações, instruções, K e ganho por modelo
        struct A { u64 n = 0, it = 0, ins = 0, um = 0, g[NP] = {}; int K[NP] = {}; }; std::unordered_map<u64, A> m;
        for (auto& v : V) if (v.pc) { A& a = m[v.pc]; a.n++; a.it += v.it.size(); a.ins += v.b - v.a; a.um += v.um; for (int p = 0; p < NP; p++) { a.g[p] += v.g[p]; a.K[p] = v.K[p]; } }
        std::vector<std::pair<u64, A>> o(m.begin(), m.end()); std::sort(o.begin(), o.end(), [](auto& x, auto& y) { return x.second.g[10] > y.second.g[10]; });
        printf("\n%10s %6s %8s %8s %6s |", "laco", "vezes", "voltas", "ins/vez", "%tempo"); for (int p : {0, 2, 4, 6, 10}) printf(" %12s", PS[p].n); printf("  (ganho %%, K)\n");
        for (size_t k = 0; k < o.size() && k < 14; k++) { A& a = o[k].second; if (a.g[10] * 100 < um) break; printf("%10lx %6lu %8lu %8lu %6.1f |", (unsigned long)o[k].first, (unsigned long)a.n, (unsigned long)(a.it / a.n), (unsigned long)(a.ins / a.n), 100. * a.um / um);
            for (int p : {0, 2, 4, 6, 10}) printf(" %5.1f%% K%-4d", 100. * a.g[p] / um, a.K[p]); printf("\n"); }
    }
    for (int p = 0; p < NP; p++) { std::vector<u64> in(V.size(), 0); u64 tot = 0; for (int v = (int)V.size() - 1; v >= 0; v--) { u64 m = std::max(V[v].g[p], in[v]); if (V[v].par >= 0) in[V[v].par] += m; else tot += m; } printf(" %s=%.3f", PS[p].n, (double)um / (um - std::min(tot, um * 3 / 4))); }
}

struct Cfg { int kind, W, R, L, G; bool comp; };      // kind 0 = um núcleo, 1 = fino, 2 = blocos
static u64 run(const Cfg& g) {
    std::vector<Core> C; for (int i = 0; i < (g.kind ? 2 : 1); i++) C.emplace_back(g.W, g.R);
    static std::vector<u64> done, com; static std::vector<uint8_t> who; done.assign(T.size(), 0); com.assign(T.size(), 0); who.assign(T.size(), 0);
    std::unordered_map<u64, bool> seen; u64 redir = 0, gfc = 0, gcc = 0; int gfs = 0, gcs = 0, gw = g.G;   // fino: G = largura da busca somada
    u64 tstart = 0, tcom[2] = {0, 0}, end = 0;
    for (size_t n = 0; n < T.size(); n++) {
        I& i = T[n]; int c = 0; u64 f, start[2], best = ~0ULL; bool newt = false;
        auto ready = [&](int k, u64 lo) {
            u64 r = lo;
            for (int j = 0; j < 4; j++) {
                int p = j < 3 ? i.p[j] : i.pm; if (p < 0) continue; u64 t = done[p];
                if (g.kind == 2 && p / g.G != (int)(n / g.G)) {
                    if (g.comp && j < 3 && T[p].self) continue;                    // passo conhecido ou redução composta
                    t = who[p] == k && j < 3 && p / g.G != (int)(n / g.G) ? com[p] : com[p] + g.L;
                } else if (g.kind == 1 && who[p] != k) t += g.L;
                r = std::max(r, t);
            }
            return r;
        };
        if (g.kind == 2) {
            size_t t = n / g.G; c = t & 1; newt = n % g.G == 0;
            if (newt) { tstart = t ? std::max(tstart + g.L, tcom[c]) : 0; redir = tstart; }
            f = C[c].fetch(redir);
        } else if (g.kind == 1) {
            // busca única, em ordem; a vaga no ROB é a do núcleo escolhido
            u64 lo = std::max(gfc, redir); if (lo > gfc) { gfc = lo; gfs = 0; }
            for (int k = 0; k < 2; k++) { u64 fk = std::max(gfc, C[k].rob[C[k].n % g.R]); start[k] = unit(C[k], i.op).peek(ready(k, fk + FRONT)); if (start[k] < best) { best = start[k]; c = k; } }
            u64 fk = std::max(gfc, C[c].rob[C[c].n % g.R]); if (fk > gfc) { gfc = fk; gfs = 0; } f = gfc; if (++gfs == gw) { gfc++; gfs = 0; }
        } else f = C[0].fetch(redir);
        who[n] = c; Core& k = C[c]; bool dv = i.op == DIV || i.op == FDIV;
        u64 s = unit(k, i.op).take(ready(c, f + FRONT), dv ? 16 : 1), d = s + lat(i.op);
        if (i.op == LD || i.op == ST || i.op == SYS) {
            u64 l = i.addr >> 6; bool h = k.c.hit(l); bool& was = seen[l];
            if (!h && i.op == LD) d += was ? 16 : 60;
            was = true; if (i.op != LD && g.kind) C[!c].c.inv(l);
        }
        done[n] = d; if (i.miss) redir = std::max(redir, d + REDIR);
        if (g.kind == 1) { u64 t = std::max(d, gcc); if (t > gcc) { gcc = t; gcs = 0; } else if (gcs == gw) { gcc++; gcs = 0; } gcs++; com[n] = gcc; k.rob[k.n++ % g.R] = gcc; end = gcc; }
        else {
            com[n] = k.commit(d);
            if (g.kind == 2) { if (n % g.G == size_t(g.G - 1) || n + 1 == T.size()) { tcom[c] = std::max(com[n], tcom[!c]) + 1; end = tcom[c]; } } else end = com[n];
        }
    }
    return end;
}

int main(int ac, char** av) {
    u64 a = strtoull(av[1], 0, 16), b = strtoull(av[2], 0, 16); size_t cap = ac > 3 ? strtoull(av[3], 0, 0) : 400000; bool on = false; static char l[4096];
    while (fgets(l, sizeof l, stdin)) {
        char* p = strstr(l, "0x"); if (!p) continue; u64 pc = strtoull(p, &p, 16);
        if (pc == a) on = true; if (!on) continue; if (pc == b || T.size() >= cap) break;
        p = strstr(p, "(0x"); if (!p) continue; char* q; u32 w = strtoul(p + 1, &q, 16); I i; i.pc = pc; dec(i, w, (q - p - 3) / 2);
        p = q + 1; while (*p == ' ') p++;
        while (*p == 'c') { p = strchr(p, ' '); while (p && *p == ' ') p++; p = p ? strchr(p, ' ') : nullptr; if (!p) break; while (*p == ' ') p++; }   // pula CSRs (fflags)
        if (!p) p = q + strlen(q) - 1;
        if (*p == 'x' || *p == 'f') { i.d = atoi(p + 1) + (*p == 'f' ? 32 : 0); if (char* m = strstr(p, "0x")) i.val = strtoull(m, 0, 16); }
        if (char* m = strstr(p, "mem 0x")) i.addr = strtoull(m + 4, 0, 16);
        T.push_back(i);
    }
    // produtores e previsão de desvio (gshare de 16 K; desvio indireto: último destino; retorno sempre certo)
    int lw[64]; std::fill(lw, lw + 64, -1); std::unordered_map<u64, int> mw; std::vector<uint8_t> ct(1 << 14, 1); u32 hist = 0; std::unordered_map<u64, u64> tgt; u64 nm = 0;
    for (size_t n = 0; n < T.size(); n++) {
        I& i = T[n]; for (int j = 0; j < 3; j++) if (i.s[j] >= 0) i.p[j] = lw[i.s[j]];
        if (i.op == LD || i.op == SYS) for (int k = 0; k < i.sz; k++) { auto it = mw.find(i.addr + k); if (it != mw.end()) i.pm = std::max(i.pm, it->second); }
        if (i.op == ST || i.op == SYS) for (int k = 0; k < i.sz; k++) mw[i.addr + k] = n;
        if (i.d > 0) lw[(int)i.d] = n;
        if (i.op == BR && n + 1 < T.size()) {
            u64 nx = T[n + 1].pc; bool cond = i.s[1] >= 0 || (i.d < 0 && i.s[0] >= 0 && i.s[0] != 1 && nx - i.pc < 4096);
            bool tk = nx != i.pc + 2 && nx != i.pc + 4;
            if (cond || !tk) { auto& c = ct[(i.pc >> 1 ^ hist) & 16383]; i.miss = (c > 1) != tk; c = tk ? std::min(3, c + 1) : std::max(0, c - 1); hist = hist << 1 | tk; }
            else if (i.s[0] > 1) { i.miss = tgt[i.pc] != nx; tgt[i.pc] = nx; }
            nm += i.miss;
        }
    }
    u64 u = run({0, 2, 64, 0, 0, false}); auto r = [&](Cfg c) { return (double)u / run(c); };
    printf("n=%zu um=%lu erros=%lu", T.size(), (unsigned long)u, (unsigned long)nm);
    if (ac > 4) { lacos(); printf("\n"); return 0; }
    printf(" largo=%.3f", r({0, 4, 128, 0, 0, false}));
    for (int L : {2, 6, 12}) printf(" fino/%d=%.3f", L, r({1, 2, 64, L, 2, false}));
    for (int L : {2, 6, 12}) printf(" fino4/%d=%.3f", L, r({1, 2, 64, L, 4, false}));
    for (int cm = 0; cm < 2; cm++) for (int L : {6, 12, 24}) { double m = 0; int bg = 0; for (int G = 32; G <= 4096; G *= 2) { double x = r({2, 2, 64, L, G, (bool)cm}); if (x > m) { m = x; bg = G; } } printf(" %s/%d=%.3f G%s%d=%d", cm ? "comp" : "bloco", L, m, cm ? "c" : "", L, bg); }
    printf("\n");
}
