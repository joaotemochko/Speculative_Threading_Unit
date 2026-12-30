// fw.c — SBI mínimo: base, TIME, IPI, RFENCE, HSM, SRST e o putchar antigo.
typedef unsigned long u64; typedef volatile unsigned int vu32; typedef volatile u64 vu64;
#define CSRR(r) ({ u64 v; __asm__ volatile("csrr %0, " #r : "=r"(v)); v; })
#define CSRW(r, v) __asm__ volatile("csrw " #r ", %0" :: "r"((u64)(v)))
#define CSRS(r, v) __asm__ volatile("csrs " #r ", %0" :: "r"((u64)(v)))
#define CSRC(r, v) __asm__ volatile("csrc " #r ", %0" :: "r"((u64)(v)))
#define CLINT 0x10010000UL
#define MSIP(h) (*(vu32 *)(CLINT + 4 * (h)))
#define MTIMECMP(h) (*(vu64 *)(CLINT + 0x4000 + 8 * (h)))
#define MTIME (*(vu64 *)(CLINT + 0xBFF8))
#define EXIT (*(vu32 *)0x10000000UL)
#define TX   (*(vu32 *)0x10000010UL)
enum { R_SOFT = 1, R_FENCEI = 2, R_VMA = 4, R_START = 8 };
static volatile int req[2]; static vu64 start_pc, start_arg; static volatile int state[2] = {0, 1};   // HSM: 0 rodando, 1 parado
extern char dtb_start[], kernel_start[];
void enter_s(u64 hart, u64 arg, u64 pc) __attribute__((noreturn));
static void putc_(char c) { TX = (unsigned char)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void hex(u64 v) { for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[v >> i & 15]); }
static void s_csrs(void) {
  CSRW(medeleg, 0xb1ff & ~(1u << 9 | 1 << 2 | 1 << 4 | 1 << 6)); CSRW(mideleg, 0x222); CSRW(mcounteren, 7); CSRW(mie, 8);
}
static void serve(int h) {
  MSIP(h) = 0; __asm__ volatile("fence");
  int r = __atomic_exchange_n(&req[h], 0, __ATOMIC_SEQ_CST);
  if (r & R_FENCEI) __asm__ volatile("fence.i");
  if (r & R_VMA) __asm__ volatile("sfence.vma");
  if (r & R_SOFT) CSRS(mip, 2);
}
void fw_main(int h) {
  if (h) {
    CSRW(mie, 8);                                     // só o IPI acorda
    while (!(__atomic_load_n(&req[h], __ATOMIC_SEQ_CST) & R_START)) __asm__ volatile("wfi");
    MSIP(h) = 0; __atomic_exchange_n(&req[h], 0, __ATOMIC_SEQ_CST); __asm__ volatile("fence.i"); state[h] = 0;
    s_csrs(); enter_s(h, start_arg, start_pc);
  }
  MTIMECMP(0) = -1; MTIMECMP(1) = -1; puts_("fw: SBI minimo\n"); s_csrs(); enter_s(0, (u64)dtb_start, (u64)kernel_start);
}
static void send(int me, u64 mask, u64 base, int what, int wait) {
  if (base == -1UL) { mask = 3; base = 0; }
  mask <<= base; mask &= 3;
  for (int t = 0; t < 2; t++) if (mask >> t & 1) {
    if (t == me) { __atomic_fetch_or(&req[t], what, __ATOMIC_SEQ_CST); serve(t); continue; }
    if (state[t]) continue;
    __atomic_fetch_or(&req[t], what, __ATOMIC_SEQ_CST); __asm__ volatile("fence"); MSIP(t) = 1;
    if (wait) while (__atomic_load_n(&req[t], __ATOMIC_SEQ_CST) & what) if (req[me]) serve(me);
  }
}
// Acesso byte a byte com a tradução e o privilégio de quem fez o acesso (MPRV).
static u64 rd8(u64 a)  { u64 v; __asm__ volatile("csrs mstatus, %2; lbu %0, 0(%1); csrc mstatus, %2" : "=&r"(v) : "r"(a), "r"(1UL << 17)); return v; }
static void wr8(u64 a, u64 v) { __asm__ volatile("csrs mstatus, %2; sb %1, 0(%0); csrc mstatus, %2" :: "r"(a), "r"(v), "r"(1UL << 17)); }
static u64 rdx(u64 a, int n) { u64 v = 0; for (int k = 0; k < n; k++) v |= rd8(a + k) << (8 * k); return v; }
// Load/store inteiro desalinhado: o NaxRiscv gera exceção, o firmware completa (como o OpenSBI).
static int misaligned(u64 *x) {
  u64 pc = CSRR(mepc), a = CSRR(mtval); unsigned i;
  CSRS(mstatus, 1 << 19); i = rdx(pc, 2); if ((i & 3) == 3) i |= rdx(pc + 2, 2) << 16; CSRC(mstatus, 1 << 19);
  int len = (i & 3) == 3 ? 4 : 2, n, sx = 1, st, r;
  if (len == 4) {
    int f = i >> 12 & 7; st = (i & 0x7f) == 0x23; if (!st && (i & 0x7f) != 3) return 0;
    n = 1 << (f & 3); sx = !(f & 4); r = st ? i >> 20 & 31 : i >> 7 & 31;
  } else {
    int q = i & 3, f = i >> 13; if ((f & 3) < 2 || q == 1) return 0;       // c.lw/ld/sw/sd e as de sp
    st = f >> 2; n = (f & 3) == 2 ? 4 : 8; r = q == 0 ? 8 + (i >> 2 & 7) : st ? i >> 2 & 31 : i >> 7 & 31;
  }
  x[0] = 0;
  if (st) for (int k = 0; k < n; k++) wr8(a + k, x[r] >> (8 * k) & 255);
  else { u64 v = rdx(a, n); if (sx && n < 8) v = (long)(v << (64 - 8 * n)) >> (64 - 8 * n); if (r) x[r] = v; }
  CSRW(mepc, pc + len); return 1;
}
void fw_trap(u64 *x) {
  u64 cause = CSRR(mcause), h = CSRR(mhartid);
  if (cause == (1UL << 63 | 7)) { CSRC(mie, 0x80); CSRS(mip, 0x20); return; }
  if (cause == (1UL << 63 | 3)) { serve(h); return; }
  if (cause == 2) {
    unsigned i = CSRR(mtval);
    if (!i) { CSRS(mstatus, 1 << 19); i = rdx(CSRR(mepc), 4); CSRC(mstatus, 1 << 19); }
    if ((i & 0xfffff07f) == 0xc0102073) { if (i >> 7 & 31) x[i >> 7 & 31] = MTIME; CSRW(mepc, CSRR(mepc) + 4); return; }   // rdtime
    // de verdade ilegal: entrega ao S, como faria a delegação
    u64 m = CSRR(mstatus), pp = m >> 11 & 3;
    CSRW(scause, 2); CSRW(stval, i); CSRW(sepc, CSRR(mepc)); CSRW(mepc, CSRR(stvec) & ~3UL);
    m = (m & ~0x1922UL) | 0x800 | (pp & 1) << 8 | (m >> 1 & 1) << 5; CSRW(mstatus, m); return;
  }
  if ((cause == 4 || cause == 6) && misaligned(x)) return;
  if (cause != 9) { puts_("\nfw: trap "); hex(cause); puts_(" mepc "); hex(CSRR(mepc)); puts_(" mtval "); hex(CSRR(mtval)); puts_("\n"); EXIT = 0xEE; for (;;); }
  CSRW(mepc, CSRR(mepc) + 4);
  u64 e = x[17], f = x[16], a0 = x[10], a1 = x[11], a2 = x[12]; long err = 0, val = 0;
  switch (e) {
  case 1: putc_(a0); x[10] = 0; return;
  case 2: x[10] = -1; return;
  case 0x10:
    if (f == 0) val = 0x2 << 24; else if (f == 1) val = 0x535455; else if (f == 2) val = 1;
    else if (f == 3) val = a0 == 0x54494D45 || a0 == 0x735049 || a0 == 0x52464E43 || a0 == 0x48534D || a0 == 0x53525354 || a0 == 1;
    break;
  case 0x54494D45: MTIMECMP(h) = a0; CSRC(mip, 0x20); CSRS(mie, 0x80); break;
  case 0x735049: send(h, a0, a1, R_SOFT, 0); break;
  case 0x52464E43: send(h, a0, a1, f == 0 ? R_FENCEI : R_VMA, 1); break;
  case 0x48534D:
    if (f == 0) {
      if (a0 > 1) err = -3; else if (!state[a0]) err = -6;
      else { start_pc = a1; start_arg = a2; __atomic_fetch_or(&req[a0], R_START, __ATOMIC_SEQ_CST); __asm__ volatile("fence"); MSIP(a0) = 1; }
    } else if (f == 2) { if (a0 > 1) err = -3; else val = state[a0]; } else err = -2;
    break;
  case 0x53525354: __asm__ volatile("fence"); EXIT = 0; for (;;);
  default: err = -2;
  }
  x[10] = err; x[11] = val;
}
