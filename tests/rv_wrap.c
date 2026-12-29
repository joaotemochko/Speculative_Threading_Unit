// rv_wrap.c — roda os benchmarks do riscv-tests sem syscalls: sem impressão e
// sem ler contadores (o resultado não pode depender do tempo de execução).
#undef main
unsigned long fake_time;
#include <stdint.h>
#include <stddef.h>
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
void setStats(int e) { (void)e; }
int printf(const char *f, ...) { (void)f; return 0; }
void printstr(const char *s) { (void)s; }
extern char __stack_top[];
#ifdef MM
void thread_entry(int, int);
volatile int mm_ret;
static void *jb[5];
void exit(int c) { mm_ret = c; __builtin_longjmp(jb, 1); }
int bench_main(int a, char **b) { if (!__builtin_setjmp(jb)) thread_entry(0, 1); return mm_ret; }
#endif
int bench_main(int, char **);
int main(void) { roi_begin(); int r = bench_main(0, 0); roi_end(); return r; }
