// "Placa" do Embench na simulação: a região medida vai de start_trigger a stop_trigger.
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
void initialise_board(void) {}
void start_trigger(void) { roi_begin(); }
void stop_trigger(void)  { roi_end(); }
