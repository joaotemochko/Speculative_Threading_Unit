#!/usr/bin/env python3
"""Compara o NaxRiscv original com o corrigido (placar do preditor de hazard, docs/naxriscv-issue.md),
sem STU, e a STU contra cada um dos dois.   nax_hazard.py [--stu DIR] [--jobs N]"""
import argparse, concurrent.futures as cf, glob, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); import run_nax as r
p = argparse.ArgumentParser(); p.add_argument("--stu", default="stu"); p.add_argument("--jobs", type=int, default=14); a = p.parse_args()
G = [("Embench (fence)", "elf_f", "eb_"), ("CoreMark", "elf_long", "cm_"), ("TACLeBench", "elf_res", "t"), ("PolyBench", "elf_pb", "pb_"), ("riscv-tests", "elf", "rv_"), ("kernels", "elf", "k_")]
def orig(e):
    f = f"{r.B}/cache_orig/{os.path.basename(os.path.dirname(e))}.{os.path.basename(e)}.json"; s = f"{r.B}/base_orig/VSocBase"
    if os.path.exists(f) and os.path.getmtime(f) > max(os.path.getmtime(e), os.path.getmtime(s)): return json.load(open(f))
    x = r.run(s, e, ["--lat=40"]); os.makedirs(os.path.dirname(f), exist_ok=True); json.dump(x, open(f, "w")) if x["ret"] == "0" else None; return x
out = {}
with cf.ThreadPoolExecutor(a.jobs) as ex:
    F = [(g, os.path.basename(e)[:-4], ex.submit(orig, e), ex.submit(r.cached_base, e, 40), ex.submit(r.run, f"{r.B}/{a.stu}/VSocStu", e, ["--lat=40"])) for g, d, x in G for e in sorted(glob.glob(f"{r.B}/{d}/{x}*.elf"))]
    for g, n, o, b, s in F:
        o, b, s = o.result(), b.result(), s.result()
        if not (o["ret"] == b["ret"] == s["ret"] == "0"): print(f"{n:22} sem resultado: {o['ret'][:12]} {b['ret'][:12]} {s['ret'][:12]}"); continue
        ok = o["pc_hash"] == b["pc_hash"] == s["pc_hash"] and o["ram_hash"] == b["ram_hash"] == s["ram_hash"]
        out.setdefault(g, []).append((n, r.speed(o, b), r.speed(b, s), r.speed(o, s), ok))
print(f"{'':22}{'correção':>10}{'STU/corr.':>11}{'STU/orig.':>11}")
for g, _, _ in G:
    for n, *v, ok in out.get(g, []): print(f"{n:22}{v[0]:10.3f}{v[1]:11.3f}{v[2]:11.3f}{'' if ok else '  HASH DIFERENTE'}")
for g, _, _ in G:
    x = out.get(g, [])
    if x: print(f"gmean {g:16}" + "".join(f"{r.gmean([v[i] for v in x]):{w}.3f}" for i, w in ((1, 10), (2, 11), (3, 11))) + f"  ({len(x)}, {sum(not v[4] for v in x)} hash diferente)")
