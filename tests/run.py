#!/usr/bin/env python3
"""Roda os ELFs no núcleo original (1 hart) e no cluster de 2 com STU, em paralelo.

Correção: ret=0 e pc_hash/ram_hash/instr iguais aos da referência.
Desempenho: ciclos da região medida (roi_begin..roi_end) com e sem STU.

  run.py [--set k|rv|all] [--core supernova|nebula] [--sim binário] [--lat 2,10,40]
         [--json arquivo] [--only a,b]

Modos: stu, nocomp (sem composição, cópia completa), off (STU desligada),
warm (L1 permitido) e irq (interrupções periódicas no núcleo emprestado).
"""
import argparse, glob, json, math, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser()
ap.add_argument("--set", default="k"); ap.add_argument("--sim"); ap.add_argument("--core", default="supernova")
ap.add_argument("--lat", default="10")
ap.add_argument("--json"); ap.add_argument("--only")
ap.add_argument("-j", type=int, default=max(2, (os.cpu_count() or 4) - 2))
a = ap.parse_args()
a.sim = a.sim or f"{R}/build/{a.core}/stu2/Vstu_cluster"
elfs = [e for e in sorted(glob.glob(R + "/build/elf/*.elf")) if "/mt_" not in e]   # os de cluster: run_mt.py
if a.set != "all": elfs = [e for e in elfs if os.path.basename(e).startswith("rv_" if a.set == "rv" else "fz_" if a.set == "fz" else "") and
                           (a.set != "k" or not os.path.basename(e).startswith(("rv_", "fz_")))]
if a.only: elfs = [e for e in elfs if os.path.basename(e)[:-4] in a.only.split(",")]

def run(sim, elf, *opts):
    p = subprocess.run([sim, *opts, elf], capture_output=True, text=True, timeout=600)
    for l in p.stdout.splitlines():
        if "RESULT " in l:
            d = dict(x.split("=") for x in l[l.index("RESULT ") + 7:].split())
            return {k: v if "hash" in k else int(v) for k, v in d.items()}
    return {"ret": -1, "err": p.stderr[-300:]}

base = f"{R}/build/{a.core}/base1/Vbase"
MODES = {"stu": [], "nocomp": ["--compose=0"], "off": ["--stu=0"], "warm": ["--warm=1"], "irq": ["--irq-every=1777"]}
jobs, lats = {}, a.lat.split(",")
with ThreadPoolExecutor(a.j) as ex:
    for e in elfs:
        for l in lats:
            o = ["--rd-lat=" + l]
            jobs[e, l, "base"] = ex.submit(run, base, e, *o)
            for m, x in MODES.items(): jobs[e, l, m] = ex.submit(run, a.sim, e, *x, *o)
bad, rows = 0, []
print(f"{'teste':13}{'lat':>4}{'1 núcleo':>9}{'STU':>8}{'ganho':>7}{'s/comp.':>8}{'especul.':>9}  forks commits  squash mem/reg/saída/exc/sinc/int  reg/fork  ok")
for e in elfs:
    n = os.path.basename(e)[:-4]
    for l in lats:
        b = jobs[e, l, "base"].result()
        ok = b["ret"] == 0
        for m in MODES:
            r = jobs[e, l, m].result()
            if r["ret"] != 0 or any(r.get(k) != b.get(k) for k in ("pc_hash", "ram_hash", "instr")):
                print("  DIVERGE", n, m, r, b); ok = False
        s, c = jobs[e, l, "stu"].result(), jobs[e, l, "nocomp"].result()
        bad += not ok
        if not ok: continue
        g, gc = b["roi_cycles"] / s["roi_cycles"], b["roi_cycles"] / c["roi_cycles"]
        rows.append(dict(name=n, lat=int(l), speedup=g, speedup_nocomp=gc, base=b, **{m: jobs[e, l, m].result() for m in MODES}))
        f = s["forks_l1"] + s["forks_l2"]
        print(f"{n:13}{l:>4}{b['roi_cycles']:9}{s['roi_cycles']:8}{g:7.2f}{gc:8.2f}{100*s['spec_instr']/b['instr']:8.0f}%  "
              f"{f:5} {s['commits']:5}   {s['sq_mem']}/{s['sq_reg']}/{s['sq_exit']}/{s['sq_exc']}/{s['sq_sync']}/{s['sq_int']}  {s['regs_sent']/max(f,1):5.1f}   ok")
for l in lats:
    q = [r for r in rows if r["lat"] == int(l)]
    if q: print(f"latência {l}: média geométrica STU {math.prod(r['speedup'] for r in q) ** (1/len(q)):.3f}x, sem composição {math.prod(r['speedup_nocomp'] for r in q) ** (1/len(q)):.3f}x")
print(f"correção: {len(elfs)*len(lats)-bad}/{len(elfs)*len(lats)} casos, {len(MODES)} modos cada")
if a.json: json.dump(rows, open(a.json, "w"), indent=1)
sys.exit(bad != 0)
