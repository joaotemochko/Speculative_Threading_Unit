#!/usr/bin/env python3
"""Monta build/linux/<nome>.elf: firmware + kernel + árvore de dispositivos + initramfs com os benchmarks.

  build.py nome [--cpus 1|2] programas...     (cm_coremark, eb_*, tk_*, ts_*, pb_*)
Precisa do kernel já compilado (tests/linux/stu.config) e do toolchain riscv64-linux-musl.
"""
import argparse, glob, os, re, subprocess
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))); T = R + "/tests/linux"; B = R + "/build/linux"
ap = argparse.ArgumentParser(); ap.add_argument("nome"); ap.add_argument("prog", nargs="*"); ap.add_argument("--cpus", type=int, default=1)
ap.add_argument("--pin", type=int, default=1, help="máscara de CPUs dos programas medidos; 0 = o Linux escolhe")
ap.add_argument("--iter", type=int, default=5, help="iterações do CoreMark"); ap.add_argument("--mul", type=int, default=4, help="repetições do Embench: 1 ou 4, com fence")
a = ap.parse_intermixed_args(); K = B + "/src"; X = glob.glob(B + "/tc/*/bin/riscv64-linux-gcc")[0]; W = f"{B}/{a.nome}.d"; os.makedirs(W + "/b", exist_ok=True)
def sh(*c, **k): subprocess.run([str(x) for x in c], check=True, **k)
CF = "-O2 -static -march=rv64gc -mabi=lp64d -mstrict-align -w -fcommon -DSTU_LINUX -std=gnu17".split(); ROI = T + "/roi.c"
C = R + "/build/reserva/coremark"; E = R + "/build/tp/embench"; TB = R + "/build/reserva/tacle/bench"; P = R + "/build/polybench/src"
def build(p):
    g, n = p.split("_", 1); o = f"{W}/b/{p}"
    if g == "cm":
        # a porta barebones guarda ponteiros em 32 bits; no Linux a pilha fica acima de 4 GB
        h = open(f"{C}/barebones/core_portme.h").read(); h2 = re.sub(r"typedef ee_u32\s+ee_ptr_int;", "typedef unsigned long ee_ptr_int;", h); assert h != h2
        os.makedirs(W + "/cm", exist_ok=True); open(W + "/cm/core_portme.h", "w").write(h2)
        sh(X, *CF, f"-DITERATIONS={a.iter}", "-DPERFORMANCE_RUN=1", "-DHAS_FLOAT=0", "-DHAS_PRINTF=0", '-DFLAGS_STR=""', "-DMAIN_HAS_NOARGC=1", "-DMAIN_HAS_NORETURN=0",
           f"-I{W}/cm", f"-I{C}", *[f"{C}/core_{m}.c" for m in "list_join main matrix state util".split()], R + "/tests/reserva/portme.c", ROI, "-o", o)
    elif g == "eb":
        d = f"{R}/build/nax/src{a.mul}f/{n}"
        sh(X, *CF, "-DGLOBAL_SCALE_FACTOR=1", "-DWARMUP_HEAT=1", "-DHAVE_CONFIG_H", f"-I{E}/support", f"-I{R}/tests/embench", f"-I{d}", *glob.glob(d + "/*.c"),
           f"{E}/support/main.c", f"{E}/support/beebsc.c", R + "/tests/embench/board_nax.c", ROI, "-lm", "-o", o)
    elif g == "pb":
        s = glob.glob(f"{P}/**/{n}.c", recursive=True)[0]
        sh(X, *CF, "-DSMALL_DATASET", "-DPOLYBENCH_USE_C99_PROTO", "-Dmain=bench_main", "-c", f"-I{P}/utilities", f"-I{os.path.dirname(s)}", s, "-o", f"{W}/{p}.o")
        sh(X, *CF, f"-I{P}/utilities", f"{W}/{p}.o", f"{P}/utilities/polybench.c", R + "/tests/reserva/wrap.c", ROI, "-lm", "-o", o)
    else:
        d = f"{TB}/{'kernel' if g == 'tk' else 'sequential'}/{n}/"; objs = []
        for i, f in enumerate(sorted(glob.glob(d + "*.c"))): objs.append(f"{W}/{p}{i}.o"); sh(X, *CF, "-Dmain=bench_main", f"-I{d}", "-c", f, "-o", objs[-1])
        sh(X, *CF, *objs, R + "/tests/reserva/wrap.c", ROI, "-lm", "-o", o)
for f in glob.glob(W + "/b/*"): os.remove(f)          # só o que este script pôs ali
for p in a.prog: build(p)
sh(X, *CF, f"-DPIN={a.pin}", T + "/init.c", "-o", W + "/init")
sh(X.replace("gcc", "strip"), W + "/init", *glob.glob(W + "/b/*"))
with open(W + "/cpio.txt", "w") as f:
    f.write("dir /dev 755 0 0\nnod /dev/console 600 0 0 c 5 1\ndir /b 755 0 0\ndir /proc 755 0 0\n" + f"file /init {W}/init 755 0 0\n")
    for p in a.prog: f.write(f"file /b/{p} {W}/b/{p} 755 0 0\n")
sh(K + "/usr/gen_init_cpio", W + "/cpio.txt", stdout=open(W + "/initrd.cpio", "wb"))
end = 0x81100000 + os.path.getsize(W + "/initrd.cpio")
args = "console=hvc0 earlycon=sbi rdinit=/init lpj=1000000" + (" maxcpus=1" if a.cpus == 1 else "")
s = open(T + "/nax.dts").read().replace("BOOTARGS", args).replace("INITRD_END", hex(end)); open(W + "/nax.dts", "w").write(s)
sh(K + "/scripts/dtc/dtc", "-q", "-O", "dtb", "-o", W + "/nax.dtb", W + "/nax.dts")
sh(X, "-O2", "-nostdlib", "-static", "-fno-pie", "-no-pie", "-fno-stack-protector", "-mcmodel=medany", "-msmall-data-limit=0", "-march=rv64imac_zicsr_zifencei", "-mabi=lp64", "-Wl,--build-id=none", "-Wl,--no-warn-rwx-segments",
   f'-DKERNEL="{K}/arch/riscv/boot/Image"', f'-DDTB="{W}/nax.dtb"', f'-DINITRD="{W}/initrd.cpio"', "-T", T + "/fw.ld", T + "/fw.S", T + "/fw.c", "-o", f"{B}/{a.nome}.elf")
print(f"{B}/{a.nome}.elf", f"initrd {os.path.getsize(W + '/initrd.cpio') >> 10} KB")
