// kernels.c — um kernel por ELF (-DK_<nome>). A região medida fica entre
// roi_begin() e roi_end(); o resultado é gravado em 'out' e conferido pela RAM.
#include <stdint.h>
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
#define NI __attribute__((noinline))
volatile uint64_t out[8];
static uint64_t seed = 88172645463325252ull;
uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }

#if defined(K_vecmap)          // a[i] = f(b[i], c[i]): independente, com STORE
#define N 6000
int32_t a[N], b[N], c[N];
static NI void init(void) { for (int i = 0; i < N; i++) { b[i] = rnd(); c[i] = rnd(); } }
static NI void run(void) { for (int i = 0; i < N; i++) { int32_t x = b[i] * 13 + c[i]; x ^= x >> 7; a[i] = x * 31 + (x >> 3); } }

#elif defined(K_dot)           // redução inteira, só LOAD/compute
#define N 6000
int64_t b[N], c[N];
static NI void init(void) { for (int i = 0; i < N; i++) { b[i] = rnd(); c[i] = rnd(); } }
static NI void run(void) { int64_t s = 0; for (int i = 0; i < N; i++) s += (b[i] ^ (c[i] >> 5)) * c[i]; out[0] = s; }

#elif defined(K_reduce)        // cinco reduções no mesmo laço: addw, sub, xor, or, and
#define N 5000
uint64_t b[N];
static NI void init(void) { for (int i = 0; i < N; i++) b[i] = rnd(); }
static NI void run(void) { int32_t s = 5; uint64_t d = 7, x = 9, o = 0, a = ~0ull;
  for (int i = 0; i < N; i++) { uint64_t v = b[i]; s += (int32_t)v; d -= v >> 3; x ^= v; o |= v & (v >> 9) & 0xff00ff & -(uint64_t)(i == 4321); a &= v | ~0xf0ull | (i != 1234 ? 0xf0 : 0); }
  out[0] = s; out[1] = d; out[2] = x; out[3] = o; out[4] = a; }

#elif defined(K_hash)          // muito cálculo por elemento
#define N 1500
uint64_t a[N];
static NI void init(void) { for (int i = 0; i < N; i++) a[i] = rnd(); }
static NI void run(void) {
  for (int i = 0; i < N; i++) { uint64_t x = a[i];
    x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ull; x ^= x >> 33;
    x += x << 7; x ^= x >> 12; x *= 0x9E3779B97F4A7C15ull; x ^= x >> 29; x += x << 3; x ^= x >> 17; a[i] = x; } }

#elif defined(K_matmul)        // 40x40 inteiro
#define M 40
int64_t A[M][M], B[M][M], C[M][M];
static NI void init(void) { for (int i = 0; i < M; i++) for (int j = 0; j < M; j++) { A[i][j] = (int)rnd(); B[i][j] = (int)rnd(); } }
static NI void run(void) { for (int i = 0; i < M; i++) for (int j = 0; j < M; j++) { int64_t s = 0;
    for (int k = 0; k < M; k++) s += A[i][k] * B[k][j]; C[i][j] = s; } }

#elif defined(K_daxpy)         // FP com STORE
#define N 5000
double x[N], y[N];
static NI void init(void) { for (int i = 0; i < N; i++) { x[i] = (int)rnd() * 0.001; y[i] = (int)rnd() * 0.002; } }
static NI void run(void) { double a = 1.7; for (int i = 0; i < N; i++) y[i] = a * x[i] + y[i]; }

#elif defined(K_collatz)       // while interno de tamanho irregular
#define N 400
uint32_t a[N];
static NI void init(void) { for (int i = 0; i < N; i++) a[i] = (rnd() & 0xfff) + 1; }
static NI void run(void) { for (int i = 0; i < N; i++) { uint64_t n = a[i]; uint32_t c = 0;
    while (n != 1) { n = (n & 1) ? 3 * n + 1 : n >> 1; c++; } a[i] = c; } }

#elif defined(K_stencil)       // b[i] = média(a[i-1..i+1])
#define N 6000
int32_t a[N], b[N];
static NI void init(void) { for (int i = 0; i < N; i++) a[i] = rnd() & 0xffffff; }
static NI void run(void) { for (int t = 0; t < 2; t++) for (int i = 1; i < N - 1; i++) b[i] = (a[i - 1] + 2 * a[i] + a[i + 1]) >> 2; }

#elif defined(K_histogram)     // conflitos de memória reais e esporádicos
#define N 6000
uint16_t v[N]; uint32_t h[4096];
static NI void init(void) { for (int i = 0; i < N; i++) v[i] = rnd() & 4095; }
static NI void run(void) { for (int i = 0; i < N; i++) h[v[i]] += i; }

#elif defined(K_prefix)        // dependência em toda iteração (memória)
#define N 6000
int64_t a[N];
static NI void init(void) { for (int i = 0; i < N; i++) a[i] = rnd(); }
static NI void run(void) { for (int i = 1; i < N; i++) { a[i] = a[i] * 3 + *(volatile int64_t *)&a[i - 1]; } }

#elif defined(K_list)          // ponteiros: próximo nó é imprevisível
#define N 4000
struct nd { struct nd *n; int64_t v; }; struct nd p[N]; uint16_t ix[N];
static NI void init(void) { for (int i = 0; i < N; i++) ix[i] = i;
  for (int i = N - 1; i > 0; i--) { int j = rnd() % (i + 1); uint16_t t = ix[i]; ix[i] = ix[j]; ix[j] = t; }
  for (int i = 0; i < N; i++) { p[ix[i]].v = rnd(); p[ix[i]].n = i + 1 < N ? &p[ix[i + 1]] : 0; } }
static NI void run(void) { int64_t s = 0; for (struct nd *q = &p[ix[0]]; q; q = q->n) s += q->v ^ (s >> 3); out[0] = s; }

#elif defined(K_atomic)        // nível 0: sincronização
#define N 2000
int64_t cnt, a[N];
static NI void init(void) { for (int i = 0; i < N; i++) a[i] = rnd(); }
static NI void run(void) { for (int i = 0; i < N; i++) __atomic_fetch_add(&cnt, a[i], __ATOMIC_SEQ_CST); }

#elif defined(K_fpsum)         // redução FP: ordem importa, não pode ser dividida
#define N 5000
double x[N];
static NI void init(void) { for (int i = 0; i < N; i++) x[i] = (int)rnd() * 0.001; }
static NI void run(void) { double s = 0; for (int i = 0; i < N; i++) s += x[i]; *(volatile double *)&out[0] = s; }
#endif

int main(void) { init(); roi_begin(); run(); roi_end(); return 0; }
