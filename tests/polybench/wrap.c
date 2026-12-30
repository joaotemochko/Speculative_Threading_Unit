// PolyBench na simulação: mede só o kernel e soma os vetores num hash,
// que o crt confere com a memória. Os vetores ficam fora de .bss para o crt não ter que lê-la toda.
#include <stddef.h>
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
void polybench_timer_start(void) { roi_begin(); }
void polybench_timer_stop(void)  { roi_end(); }
void polybench_timer_print(void) {}
extern char __bss_end[]; static char *top; volatile unsigned long pb_hash;
int posix_memalign(void **p, size_t al, size_t n) { if (!top) top = __bss_end; top = (char *)(((unsigned long)top + al - 1) & -al); *p = top; top += n; return 0; }
void free(void *p) {}
int fprintf(void *f, const char *s, ...) { return 0; }
void exit(int r) { for (;;); }
int bench_main(int, char **);
int main(void) {
  int r = bench_main(0, 0);
  unsigned long h = 7;
  for (unsigned long *p = (unsigned long *)(((unsigned long)__bss_end + 7) & -8UL); (char *)p + 8 <= top; p++) h = (h ^ *p) * 0x100000001b3UL;
  pb_hash = h; return r;
}
