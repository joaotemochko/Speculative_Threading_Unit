// "Placa" do Embench na simulação: a região medida vai de start_trigger a stop_trigger.
#ifdef STU_LINUX
void roi_begin(void); void roi_end(void);      // tests/linux/roi.c
#else
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
#endif
void initialise_board(void) {}
void start_trigger(void) { roi_begin(); }
void stop_trigger(void)  { roi_end(); }
