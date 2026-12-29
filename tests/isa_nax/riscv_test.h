// Ambiente -p do riscv-tests; só muda o fim: escreve o código na saída do simulador.
#include "p/riscv_test.h"
#undef RVTEST_PASS
#undef RVTEST_FAIL
#define RVTEST_PASS fence; li t0, 0x10000000; sw zero, 0(t0); j .;
#define RVTEST_FAIL fence; li t0, 0x10000000; ori TESTNUM, TESTNUM, 1; sw TESTNUM, 0(t0); j .;
