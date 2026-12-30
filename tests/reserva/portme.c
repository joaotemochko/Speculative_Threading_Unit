// Porta mínima do CoreMark para a simulação: região medida entre start_time e stop_time.
#include "coremark.h"
#include "core_portme.h"
#ifdef STU_LINUX
void roi_begin(void); void roi_end(void);      // tests/linux/roi.c
#else
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
#endif
volatile ee_s32 seed1_volatile = 0, seed2_volatile = 0, seed3_volatile = 0x66, seed4_volatile = ITERATIONS, seed5_volatile = 0;
ee_u32 default_num_contexts = 1;
void start_time(void) { roi_begin(); }
void stop_time(void)  { roi_end(); }
CORE_TICKS get_time(void) { return 1; }
secs_ret time_in_secs(CORE_TICKS t) { return (secs_ret)t; }
void portable_init(core_portable *p, int *argc, char *argv[]) { p->portable_id = 1; }
void portable_fini(core_portable *p) { p->portable_id = 0; }
int ee_printf(const char *f, ...) { return 0; }
