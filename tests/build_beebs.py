#!/usr/bin/env python3
"""BEEBS (github.com/mageec/beebs, clone em build/beebs/src): conjunto de medição final.

Fora os programas que já estão no Embench ou no TACLeBench. Cada repetição é separada por
um fence, como no Embench. O número de repetições sai só do núcleo SEM a STU: o bastante
para ~400 mil ciclos, entre 1 e 100. Nada na STU foi ajustado com estes programas.
"""
import glob, math, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); import run_nax as rn
R = rn.R; S = R + "/build/beebs/src"; O = rn.B + "/elf_bb"; T = R + "/build/beebs/cal"
CC = os.environ.get("RISCV", os.path.expanduser("~/eda/riscv")) + "/bin/riscv64-unknown-elf-gcc"
CF = "-march=rv64gc -mabi=lp64d -mcmodel=medany -mstrict-align -O2 -Wl,--no-warn-rwx-segments -nostartfiles -w -std=gnu17 -fcommon".split() + ["-T", R + "/tests/link_nax.ld", R + "/tests/crt_nax.S"]
seen = {os.path.basename(e)[3:-4].replace("_", "-") for d in ("elf_f", "elf_res", "elf_pb") for e in glob.glob(f"{rn.B}/{d}/*.elf")}
skip = seen | {"ctl", "trio", "sglib-arraysort",   # só fontes comuns, sem programa próprio
               "template", "statemate", "crc", "matmult", "bubblesort", "insertsort", "nettle-md5", "rijndael", "matmult-float"}   # mesmo programa com outro nome
W = R + "/build/beebs/main.c"; os.makedirs(O, exist_ok=True); os.makedirs(T, exist_ok=True)
open(W, "w").write('''#include "support.h"
extern int initialise_benchmark(void);
__attribute__((noinline)) void roi_begin(void) { __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) void roi_end(void)   { __asm__ volatile("nop" ::: "memory"); }
int main(void) { volatile int r = 0; initialise_benchmark(); roi_begin();
  for (int i = 0; i < REPS; i++) { __asm__ volatile("fence" ::: "memory"); initialise_benchmark(); r = benchmark(); }
  roi_end(); return !verify_benchmark(r); }
''')
DEF = {"ctl-stack": ["-DCTL_STACK"], "ctl-vector": ["-DCTL_VECTOR"], "sglib-arrayheapsort": ["-DHEAP_SORT"], "sglib-arrayquicksort": ["-DQUICK_SORT"],   # dos Makefile.am
       "trio-snprintf": ["-DTRIO_EXTENSION=0", "-DTRIO_DEPRECATED=0", "-DTRIO_SNPRINTF_ONLY"], "trio-sscanf": ["-DTRIO_SSCANF", "-DTRIO_EXTENSION=0", "-DTRIO_EMBED_STRING=1"]}
def cc(n, reps, d):
    s = sorted(glob.glob(f"{S}/src/{n}/*.c")); o = f"{d}/bb_{n}.elf"
    p = subprocess.run([CC, *CF, f"-DREPS={reps}", "-DCALIB_SCALE=0", *DEF.get(n, []), f"-I{S}/support", f"-I{S}/src/{n}", *s, W, "-lm", "-lc", "-lgcc", "-o", o], capture_output=True, text=True)
    return p.returncode, p.stderr[:200], o
def one(n):
    c, e, o = cc(n, 1, T)
    if c: return n, "não compila: " + e.replace("\n", " ")
    b = rn.run(f"{rn.B}/base/VSocBase", o, ["--lat=40", "--max-cycles=6000000"], t=100)
    if b["ret"] != "0": return n, "falha no núcleo sem a STU: ret=" + b["ret"][:60]
    k = max(1, min(100, math.ceil(400e3 / int(b["roi_cycles"])))); cc(n, k, O); return n, k
ns = [n for n in sorted(os.listdir(S + "/src")) if os.path.isdir(f"{S}/src/{n}") and n not in skip]
for f in glob.glob(O + "/*.elf"): os.remove(f)
with ThreadPoolExecutor(8) as ex: r = list(ex.map(one, ns))
for n, k in r:
    if isinstance(k, str): print("fora:", n, k)
print("repetições:", " ".join(f"{n}={k}" for n, k in r if not isinstance(k, str)))
