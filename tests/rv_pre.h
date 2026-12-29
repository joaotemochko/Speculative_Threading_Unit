// O resultado não pode depender do tempo: cada leitura de contador avança 10^6.
#ifndef __ASSEMBLER__
#include "encoding.h"
#undef read_csr
#define read_csr(r) fake_csr()
extern unsigned long fake_time;
static inline unsigned long fake_csr(void) { return fake_time += 1000000; }
#endif
