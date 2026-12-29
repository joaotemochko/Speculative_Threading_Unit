// Região medida = o main() inteiro do programa.
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
int bench_main(void);
int main(void) { roi_begin(); int r = bench_main(); roi_end(); return r; }
