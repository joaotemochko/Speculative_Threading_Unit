#!/usr/bin/env python3
"""Compila os programas de teste do NaxRiscv em build/nax/elf.

  k_*  : kernels deste repositório          rv_* : benchmarks do riscv-tests
  eb_* : Embench-IoT (--embench pasta)
O Embench repete o mesmo trabalho LOCAL_SCALE_FACTOR vezes para durar segundos; na
simulação o fator é reduzido (SCALE) para algumas centenas de milhares de instruções.
"""
import argparse, glob, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser()
ap.add_argument("--embench", default=R + "/build/tp/embench")
ap.add_argument("--rvtests", default=os.path.expanduser("~/Nebula_Core/build/riscv-tests"))
ap.add_argument("--mul", type=int, default=1, help="multiplica as repetições do Embench")
ap.add_argument("--out", default="elf")
ap.add_argument("--fence", action="store_true", help="fence a cada repetição do Embench: a STU não pode paralelizar o laço de repetição do próprio benchmark")
a = ap.parse_args()
CC = os.environ.get("RISCV", os.path.expanduser("~/eda/riscv")) + "/bin/riscv64-unknown-elf-gcc"
O = R + "/build/nax/" + a.out; os.makedirs(O, exist_ok=True); W = f"{R}/build/nax/src{a.mul}{'f' * a.fence}"; os.makedirs(W, exist_ok=True)
# -mstrict-align: o NaxRiscv gera exceção em acesso desalinhado
CF = "-march=rv64gc -mabi=lp64d -mcmodel=medany -mstrict-align -O2 -Wl,--no-warn-rwx-segments -nostartfiles".split()
L = ["-T", R + "/tests/link_nax.ld", R + "/tests/crt_nax.S"]
K = "vecmap dot reduce hash matmul daxpy collatz stencil histogram prefix list atomic fpsum".split()
RV = "median qsort rsort towers vvadd multiply mm dhrystone spmv memcpy".split()
SCALE = {"aha-mont64": 30, "crc32": 12, "depthconv": 60, "edn": 4, "huffbench": 1, "matmult-int": 3, "md5sum": 4, "nettle-aes": 5,
         "nettle-sha256": 40, "nsichneu": 60, "picojpeg": 1, "qrduino": 1, "sglib-combined": 3, "slre": 8, "statemate": 200,
         "tarfind": 4, "ud": 150, "wikisort": 1, "xgboost": 1}
jobs = [(f"k_{k}", CF + ["-fno-tree-loop-distribute-patterns", f"-DK_{k}"] + L + [R + "/tests/kernels.c", "-lgcc"]) for k in K]
B = a.rvtests
for k in RV:
    src = [f for f in glob.glob(f"{B}/benchmarks/{k}/*.c") if not f.endswith("pmp.c")]
    jobs.append((f"rv_{k}", CF + "-fno-tree-loop-distribute-patterns -std=gnu99 -fpermissive -DPREALLOCATE=1 -ffast-math -fno-common -fno-builtin-printf -Dmain=bench_main -include".split() +
                 [R + "/tests/rv_pre.h"] + (["-DMM"] if k == "mm" else []) + [f"-I{B}/env", f"-I{B}/benchmarks/common", f"-I{B}/benchmarks/{k}"] +
                 L + src + [R + "/tests/rv_wrap.c", "-lm", "-lc", "-lgcc"]))
E = a.embench; nf = {}
for k, n in SCALE.items():
    d = f"{W}/{k}"; os.makedirs(d, exist_ok=True)
    for f in glob.glob(f"{E}/src/{k}/*"):
        t = open(f).read()
        t = re.sub(r"(#define LOCAL_SCALE_FACTOR) \d+", rf"\1 {n * a.mul}", t)
        if a.fence:
            t, m = re.subn(r"(for \(unsigned int gsf_cnt = 0; gsf_cnt < gsf; gsf_cnt\+\+\)\s*\{)", r'\1 __asm__ volatile("fence" ::: "memory");', t); nf[k] = nf.get(k, 0) + m
        if k == "xgboost": t = t.replace("i < SAMPLES_IN_FILE", "i < 8").replace("return r >= SAMPLES_IN_FILE", "return r >= 6")   # 8 amostras das 128
        open(f"{d}/{os.path.basename(f)}", "w").write(t)
    jobs.append((f"eb_{k}", CF + ["-DGLOBAL_SCALE_FACTOR=1", "-DWARMUP_HEAT=1", "-DHAVE_CONFIG_H", "-std=gnu17", "-w", f"-I{E}/support", f"-I{R}/tests/embench", f"-I{d}"] + L +
                 glob.glob(d + "/*.c") + [f"{E}/support/main.c", f"{E}/support/beebsc.c", R + "/tests/embench/board_nax.c", "-lm", "-lc", "-lgcc"]))
if a.fence and [k for k in SCALE if nf.get(k) != 1]: sys.exit(f"fence não inserido uma vez em cada programa: {nf}")
def one(j):
    p = subprocess.run([CC, *j[1], "-o", f"{O}/{j[0]}.elf"], capture_output=True, text=True)
    return j[0], p.returncode, p.stderr[-600:]
bad = 0
with ThreadPoolExecutor(14) as ex:
    for n, r, e in ex.map(one, jobs):
        if r: bad += 1; print("FALHOU", n, e)
print(f"{len(jobs) - bad}/{len(jobs)} ELFs em {O}"); sys.exit(bad != 0)
