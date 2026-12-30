// Região medida sob Linux: ciclos pelo rdtime (o CLINT conta um por ciclo).
#include <stdio.h>
extern char *__progname;
static unsigned long t0;
static unsigned long now(void) { unsigned long t; __asm__ volatile("fence; rdtime %0" : "=r"(t)); return t; }
void roi_begin(void) { t0 = now(); }
void roi_end(void)   { unsigned long t = now() - t0; printf("BENCH %s ciclos=%lu\n", __progname, t); fflush(stdout); }
