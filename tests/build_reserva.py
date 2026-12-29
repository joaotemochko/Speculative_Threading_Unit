#!/usr/bin/env python3
"""Conjunto reservado: medido uma vez, com o RTL já congelado, sem ajustar nada nele.

  cm_coremark  CoreMark (2000 bytes, 3 iterações)     github.com/eembc/coremark
  tk_* / ts_*  TACLeBench kernel / sequential          github.com/tacle/tacle-bench
Clone os dois em build/reserva. O statemate fica de fora por também estar no Embench.
"""
import glob, os, subprocess
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); S = R + "/build/reserva"; O = R + "/build/nax/elf_res"; os.makedirs(O, exist_ok=True)
CC = os.environ.get("RISCV", os.path.expanduser("~/eda/riscv")) + "/bin/riscv64-unknown-elf-gcc"
CF = "-march=rv64gc -mabi=lp64d -mcmodel=medany -mstrict-align -O2 -Wl,--no-warn-rwx-segments -nostartfiles -w -std=gnu17 -fcommon".split() + ["-T", R + "/tests/link_nax.ld", R + "/tests/crt_nax.S"]
C = S + "/coremark"
jobs = [("cm_coremark", ["-DITERATIONS=3", "-DPERFORMANCE_RUN=1", "-DHAS_FLOAT=0", "-DHAS_PRINTF=0", '-DFLAGS_STR=""', "-DMAIN_HAS_NOARGC=1", "-DMAIN_HAS_NORETURN=0", f"-I{C}", f"-I{C}/barebones"] +
         [f"{C}/core_{m}.c" for m in "list_join main matrix state util".split()] + [R + "/tests/reserva/portme.c"])]
for g, p in (("kernel", "tk_"), ("sequential", "ts_")):
    for d in sorted(glob.glob(f"{S}/tacle/bench/{g}/*/")):
        n = os.path.basename(d[:-1])
        if n != "statemate": jobs.append((p + n, ["-Dmain=bench_main", f"-I{d}"] + sorted(glob.glob(d + "*.c")) + ["-Umain"]))
def one(j):
    a, o = j[1], f"{O}/{j[0]}"
    if "-Umain" in a:            # o invólucro tem o main de verdade: compilado à parte
        subprocess.run([CC, *CF[:8], "-O2", "-c", R + "/tests/reserva/wrap.c", "-o", o + ".w.o"], check=True); a = [x for x in a if x != "-Umain"] + [o + ".w.o"]
    p = subprocess.run([CC, *CF, *a, "-lm", "-lc", "-lgcc", "-o", o + ".elf"], capture_output=True, text=True)
    return j[0], p.returncode, p.stderr[-400:]
with ThreadPoolExecutor(14) as ex: r = list(ex.map(one, jobs))
for n, c, e in r:
    if c: print("NÃO COMPILA", n, e)
print(f"{sum(not c for _, c, _ in r)}/{len(r)} ELFs em {O}")
