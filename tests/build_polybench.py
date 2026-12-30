#!/usr/bin/env python3
"""PolyBench/C 4.2.1 (clone em build/polybench/src) -> build/nax/elf_pb. Conjunto da H4: laços com
dependência entre iterações, em ponto flutuante. A região medida é só o kernel (polybench_start/stop)."""
import argparse, glob, os, re, subprocess
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); P = R + "/build/polybench/src"
ap = argparse.ArgumentParser(); ap.add_argument("--size", default="MINI"); ap.add_argument("--out", default="elf_pb"); ap.add_argument("--opt", default="-O2"); a = ap.parse_args()
O = f"{R}/build/nax/{a.out}"; os.makedirs(O + "/obj", exist_ok=True)
CC = os.environ.get("RISCV", os.path.expanduser("~/eda/riscv")) + "/bin/riscv64-unknown-elf-gcc"
CF = "-march=rv64gc -mabi=lp64d -mcmodel=medany -mstrict-align -w -std=gnu17".split() + [a.opt]
def one(s):
    n = os.path.basename(s)[:-2]; o = f"{O}/obj/{n}"
    c = [[CC, *CF, f"-D{a.size}_DATASET", "-DPOLYBENCH_USE_C99_PROTO", "-Dmain=bench_main", "-DPOLYBENCH_TIME",
          f"-I{P}/utilities", f"-I{os.path.dirname(s)}", "-c", s, "-o", o + ".o"],
         [CC, *CF, "-DPOLYBENCH_TIME", *[f"-Dpolybench_timer_{x}=unused_{x}" for x in ("start", "stop", "print")], f"-I{P}/utilities", "-c", f"{P}/utilities/polybench.c", "-o", o + "_u.o"],
         [CC, *CF, "-Wl,--no-warn-rwx-segments", "-nostartfiles", "-T", R + "/tests/link_nax.ld", R + "/tests/crt_nax.S", o + ".o", o + "_u.o", R + "/tests/polybench/wrap.c", "-lm", "-lc", "-lgcc", "-o", f"{O}/pb_{n}.elf"]]
    for x in c:
        p = subprocess.run(x, capture_output=True, text=True)
        if p.returncode: return n, p.stderr[-160:]
    return n, None
src = sorted(l.strip() for l in open(P + "/utilities/benchmark_list")); src = [os.path.join(P, s) for s in src if s]
with ThreadPoolExecutor(12) as ex: r = list(ex.map(one, src))
for n, e in r:
    if e: print("NÃO COMPILA", n, e)
print(f"{sum(e is None for _, e in r)}/{len(r)} ELFs em {O}")
