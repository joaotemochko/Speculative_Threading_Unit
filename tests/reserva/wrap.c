// Região medida = o main() inteiro do programa.
#ifdef STU_LINUX
void roi_begin(void); void roi_end(void);      // tests/linux/roi.c
#else
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
#endif
int bench_main(void);
int main(void) { roi_begin(); int r = bench_main(); roi_end(); return r; }
