// Testes da STU em clusters de NH harts. Head = hart par; worker = hart ímpar em WFI.
//   PAR    todo hart par roda os mesmos laços em dados próprios; ímpares dormem
//   ONE    só o hart 0 trabalha; os outros dormem
//   BUSY   todos trabalham: não há worker, a STU não pode atrapalhar
//   ORDER  o hart 0 especula sobre dados que outros harts leem e escrevem ao mesmo tempo
#include <stdint.h>
#define NI __attribute__((noinline))
#define fence() __asm__ volatile("fence rw,rw" ::: "memory")
#define wfi() __asm__ volatile("wfi" ::: "memory")
typedef uint64_t u64; typedef uint32_t u32;
NI void roi_begin(void) { __asm__ volatile(""); }
NI void roi_end(void) { __asm__ volatile("nop"); }
volatile u64 arrived, finished, bad;
static void check(int ok, u64 code) { if (!ok) { __sync_bool_compare_and_swap(&bad, 0, code); } }
static void barrier(void) { __sync_fetch_and_add(&arrived, 1); while (arrived < NH) for (volatile int k = 0; k < 20; k++); fence(); }
static void sleep_forever(void) { for (;;) wfi(); }

#if !defined(T_ORDER) && !defined(T_RSV)
#ifndef LEN
#define LEN 2048
#endif
struct { u64 a[LEN], b[LEN]; u64 pad[8]; } D[NH] __attribute__((aligned(64)));
u64 R[NH][8] __attribute__((aligned(64)));
NI void init(u64 *a, u64 *b) { for (long i = 0; i < LEN; i++) { a[i] = i * 2654435761u + 7; b[i] = i ^ 0x55; } }
NI void vecmap(u64 *a, u64 *b) { for (long i = 0; i < LEN; i++) { u64 x = a[i]; x ^= x >> 7; x = x * 31 + b[i]; x ^= x >> 11; b[i] = x * 17 + (x >> 3); } }
NI u64 reduce(u64 *a) { u64 s = 0, m = 0; for (long i = 0; i < LEN; i++) { s += a[i]; m ^= a[i] >> 3; } return s ^ m; }
NI u64 collatz(long n) { u64 t = 0; for (long i = 1; i < n; i++) { u64 x = i; while (x != 1) { x = (x & 1) ? 3 * x + 1 : x >> 1; t++; } } return t; }
static void work(int h) {
  u64 *a = D[h].a, *b = D[h].b;
  init(a, b); barrier();
  roi_begin();
  vecmap(a, b); R[h][0] = reduce(b); vecmap(b, a); R[h][1] = reduce(a); R[h][2] = collatz(300);
  roi_end();
  __sync_fetch_and_add(&finished, 1);
}
int hmain(int h) {
#ifdef T_ONE
  int works = h == 0, n = 1;
#elif defined(T_BUSY)
  int works = 1, n = NH;
#else
  int works = !(h & 1), n = NH / 2;
#endif
  if (!works) { __sync_fetch_and_add(&arrived, 1); sleep_forever(); }
  work(h);
  if (h) sleep_forever();
  while (finished < n) for (volatile int k = 0; k < 20; k++);
  for (int i = 1; i < NH; i++) for (int k = 0; k < 3; k++) check(!R[i][k] || R[i][k] == R[0][k], 1);
  return (int)bad;
}
#else
#ifndef ROUNDS
#define ROUNDS 6
#endif
#define M 1024
u64 data[M] __attribute__((aligned(64)));          // hart 0 escreve: data[i] = rodada * 4096 + i
volatile u64 mirror[M] __attribute__((aligned(64)));  // hart 1 copia (dependência de dado)
volatile u64 flag __attribute__((aligned(64))), ack __attribute__((aligned(64))), stop;
u64 in[M] __attribute__((aligned(64)));            // hart 3 escreve, hart 0 lê
volatile u64 iflag __attribute__((aligned(64))), iack __attribute__((aligned(64)));
volatile u64 mono[M] __attribute__((aligned(64))); // hart 3 só incrementa
struct { u64 mine; volatile u64 cnt; } mix[M / 2] __attribute__((aligned(64)));  // mesma linha, donos diferentes
volatile u64 X __attribute__((aligned(64)));       // hart 0 escreve; hart 1 faz LR .. WFI .. SC
volatile u64 Y __attribute__((aligned(64))), mY __attribute__((aligned(64)));  // Y só cresce; hart 1 repassa em mY
volatile u64 ZZ[16] __attribute__((aligned(64)));
#define Z ZZ[8]
//       // escrita uma vez por laço, em geral por uma época do worker
volatile u64 seen_mp __attribute__((aligned(64))), seen_wrc, sc_ok, sc_fail;

NI void produce(u64 r) { for (long i = 0; i < M; i++) { u64 x = i; x = x * 3 - i * 2; data[i] = r * 4096 + x; } }
NI u64 consume(void) { u64 s = 0; for (long i = 0; i < M; i++) s += in[i]; return s; }
NI u64 watch(volatile u64 *m) {                    // mesma palavra lida em iterações seguidas nunca regride
  u64 err = 0;
  for (long i = 0; i < 3 * M; i++) { u64 a = m[i >> 4], b = m[i >> 4]; err += b < a; err += m[(i >> 4) + 1] < 1; }
  return err;
}
NI u64 corr(volatile u64 *m, u64 *out) { for (long i = 0; i < M; i++) out[i] = m[0]; u64 e = 0; for (long i = 1; i < M; i++) e += out[i] < out[i - 1]; return e; }
NI void mixed(u64 r) { for (long i = 0; i < M / 2; i++) mix[i].mine = mix[i].mine * 5 + r; }
u64 out[M];
NI void storex(void) { for (long i = 1; i <= M; i++) { X = 2 * i; data[i & 7] = data[i & 7]; } }
NI void storey(u64 b) { for (long i = 1; i <= M; i++) { Y = b + i; data[i & 7] = data[i & 7]; } }
NI void storez(u64 v, long t) {                    // sem desvio no corpo: é um laço só para a STU
  volatile u64 *z = ZZ;
  for (long i = 0; i < M; i++) { long h = i == t; out[i] = in[i] + i; z[h * 8] = v; }
}
static int hart0(void) {
  u64 ref[ROUNDS + 1], zp = 0; ref[0] = 0;
  roi_begin();
  for (u64 r = 1; r <= ROUNDS; r++) {
    produce(r); fence(); flag = r;                 // publica (MP)
    mixed(r); ref[r] = ref[r - 1] * 5 + r;
    while (iflag != r); fence();
    check(consume() == r * (u64)M * 3 + (u64)M * (M - 1) / 2, 2);
    fence(); iack = r;
    check(watch(mono) == 0, 3);
    check(corr(mono, out) == 0, 4);
    if (r > 1) check((X | 1) == 2 * M + 1, 5);     // SC atrasado não pode desfazer o último valor
    X = 0; fence(); storex(); fence();
    for (int k = 0; k < 40; k++) { u64 x = X; check(x == 2 * M || x == 2 * M + 1, 5); }
    storey(r * M); fence(); check(Y == r * M + M, 11);
    for (u64 k = 0; k < 3; k++) {                  // SC com reserva anterior à escrita tem de falhar
      u64 v = (r * 4 + k) * 2; check((Z | 1) == (zp | 1), 12); storez(v, 200 + 256 * k); fence();
      zp = v;
      for (int j = 0; j < 200; j++) check((Z | 1) == (v | 1), 12);
    }
    while (ack != r); fence();
  }
  roi_end();
  stop = 1; fence();
  while (finished < NH - 2) ;
  for (long i = 0; i < M / 2; i++) { check(mix[i].mine == ref[ROUNDS], 6); check(mix[i].cnt == (NH - 3) * 4ull, 7); }
  check(seen_mp == ROUNDS, 8);
  return (int)bad;
}
static void hart1(void) {                          // worker: acorda só com IPI
  __asm__ volatile("csrci mstatus, 8");            // WFI acorda sem desviar para o tratador
  for (;;) {
    u64 v, f; volatile u64 *p = (sc_ok + sc_fail) & 1 ? &X : &Z;
    __asm__ volatile("lr.d %0, (%1)" : "=r"(v) : "r"(p) : "memory");
    wfi();
    mY = Y;
    __asm__ volatile("sc.d %0, %2, (%1)" : "=&r"(f) : "r"(p), "r"(v | 1) : "memory");
    if (f) sc_fail++; else sc_ok++;
    for (int k = 0; k < 8; k++) mY = Y;
    for (long i = M - 1; i >= 0; i -= 9) mirror[i] = data[i];
  }
}
static void hart2(void) {
  u64 r = 1;
  while (!stop) {
    for (long i = M - 1; i >= 0; i -= 9) {         // WRC: quem viu a cópia vê o original
      u64 m = mirror[i], z; __asm__("xor %0, %1, %1" : "=r"(z) : "r"(m));
      u64 d = ((volatile u64 *)data)[i + z];
      check(d >= m, 9); seen_wrc += m != 0;
      for (int k = 0; k < 4; k++) { m = mY; __asm__("xor %0, %1, %1" : "=r"(z) : "r"(m)); check((&Y)[z] >= m, 13); }
    }
    if (flag == r) {
      fence();
      for (long i = 8; i < M; i++) check(data[i] == r * 4096 + i, 10);
      seen_mp++; fence(); ack = r++;
    }
  }
  __sync_fetch_and_add(&finished, 1); sleep_forever();
}
static void hart3(void) {
  u64 r = 1;
  while (!stop) {
    for (int k = 0; k < 24; k++) mono[k] = mono[k] + 1;
    if (r <= ROUNDS && iflag == r - 1 && iack == r - 1) { for (long i = 0; i < M; i++) in[i] = r * 3 + i; fence(); iflag = r++; }
  }
  __sync_fetch_and_add(&finished, 1); sleep_forever();
}
#ifdef T_RSV
// só LR .. WFI .. SC contra uma palavra que o head escreve uma vez por laço, em metade
// das vezes numa época do worker. Um SC aceito com valor velho desfaz a escrita.
int hmain(int h) {
  barrier();
  if (h == 1) {
    __asm__ volatile("csrci mstatus, 8");
    for (;;) {
      u64 v, f; __asm__ volatile("lr.d %0, (%1)" : "=r"(v) : "r"(&Z) : "memory"); wfi();
      __asm__ volatile("sc.d %0, %2, (%1)" : "=&r"(f) : "r"(&Z), "r"(v | 1) : "memory");
      if (f) sc_fail++; else sc_ok++;
    }
  }
  if (h == 2) for (u64 p = 0;;) { u64 z = Z | 1; check(z >= p, 13); p = z; }   // Z só cresce
  if (h) sleep_forever();
  for (u64 k = 1; k <= 64; k++) { storez(k * 2, 300 + 13 * (k & 31)); fence(); check((Z | 1) == (k * 2 | 1), 12); }
  return (int)bad;
}
#else
int hmain(int h) {
  if (h == 3) for (int k = 0; k < 256; k++) mono[k] = 1;
  barrier();
  if (h == 1) hart1();
  if (h == 2) hart2();
  if (h >= 3) for (int k = 0; k < 4; k++) for (long i = 0; i < M / 2; i++) __sync_fetch_and_add(&mix[i].cnt, 1);
  if (h == 3) hart3();
  if (h > 3) { __sync_fetch_and_add(&finished, 1); sleep_forever(); }
  return hart0();
}
#endif
#endif
