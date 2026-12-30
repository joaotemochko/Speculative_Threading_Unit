#!/usr/bin/env python3
"""limite.py [--lacos] pasta_de_elfs [prefixos]: estudo de limite do repasse entre dois núcleos.
Traço do Spike -> limite.cpp; compara com o ganho medido no RTL (cache do run_nax)."""
import concurrent.futures as cf, glob, json, math, os, re, subprocess, sys
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))); K = R + "/build/spike"
NM = os.path.expanduser("~/eda/riscv/bin/riscv64-unknown-elf-nm"); LA = "--lacos" in sys.argv; av = [a for a in sys.argv[1:] if a != "--lacos"]; d = av[0]; pre = av[1:]
GAN = {}                                  # ganho do RTL: saída do run_nax guardada em build/limite_rtl_<pasta>.txt
G = f"{R}/build/limite_rtl_{d}.txt"
if os.path.exists(G): GAN = dict(re.findall(r"^(\w+?_[\w-]+) +([\d.]+)", open(G).read(), re.M))
def one(e):
    s = {l.split()[2]: l.split()[0] for l in subprocess.run([NM, e], capture_output=True, text=True).stdout.splitlines() if len(l.split()) == 3}
    if "roi_begin" not in s: return e, "sem ROI", 0
    c = f"timeout 100 {K}/o/spike --isa=rv64gc -m0x80000000:0x4000000,0x10000000:0x1000 --disable-dtb --log-commits --log=/dev/stdout {e} 2>/dev/null </dev/null | {K}/limite {s['roi_begin']} {s['roi_end']} 400000{' l' if LA else ''}"
    o = subprocess.run(c, shell=True, capture_output=True, text=True).stdout
    f = f"{R}/build/nax/cache/{'' if d == 'elf' else d + '.'}{os.path.basename(e)}.40.json"
    return e, o, int(json.load(open(f))["roi_cycles"]) if os.path.exists(f) else 0
es = [e for e in sorted(glob.glob(f"{R}/build/nax/{d}/*.elf")) if not pre or os.path.basename(e).startswith(tuple(pre))]
rows = {}
with cf.ThreadPoolExecutor(12) as ex:
    for e, o, real in ex.map(one, es):
        m = dict(re.findall(r"(\S+)=([\d.]+)", o))
        if m: rows[os.path.basename(e)[:-4]] = (m, real)
        else: print(e, "sem traço", o[:80])
cols = [k for k in next(iter(rows.values()))[0] if k not in ("n", "um", "erros") and not k.startswith("G")]
print(f"{'':18}{'instr':>8}{'real/mod':>9}{'RTL':>8}" + "".join(f"{c:>10}" for c in cols) + ("" if LA else "   G(6)"))
for n, (m, real) in rows.items(): print(f"{n:18}{m['n']:>8}{real/int(m['um']):9.2f}{float(GAN.get(n, 'nan')):8.2f}" + "".join(f"{float(m[c]):10.2f}" for c in cols) + ("" if LA else f"{m['Gc6']:>7}"))
print(f"{'média geom.':35}{math.exp(sum(math.log(float(GAN.get(n, 1))) for n in rows)/len(rows)):8.3f}" + "".join(f"{math.exp(sum(math.log(float(m[c])) for m, _ in rows.values())/len(rows)):10.3f}" for c in cols))
