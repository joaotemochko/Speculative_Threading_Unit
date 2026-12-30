#!/usr/bin/env python3
"""run_nax.py [--sim DIR] [--lat N,..] [--cfg cfg,..] [prefixos]: roda os ELFs no NaxRiscv de
2 harts em paralelo; confere PCs, instruções e memória final contra o núcleo original e
mostra o speedup do trecho medido (média geométrica por grupo)."""
import argparse, concurrent.futures as cf, glob, json, math, os, subprocess, sys, time
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); B = f"{R}/build/nax"
CFG = {"stu": [], "off": ["--stu=0"], "nocomp": ["--compose=0"], "irq": ["--irq-every=3000"], "hart1": ["--main=1"], "hart1irq": ["--main=1", "--irq-every=3000"]}

def run(sim, elf, args, t=900):
    try: o = subprocess.run([sim, *args, elf], capture_output=True, text=True, timeout=t).stdout
    except subprocess.TimeoutExpired: return {"ret": "timeout"}
    for l in o.splitlines():
        if l.startswith("RESULT"): return dict(x.split("=", 1) for x in l.split()[1:])
    return {"ret": "sem RESULT: " + o[-200:]}

def cached_base(elf, lat):       # o núcleo original só muda se o ELF ou o simulador mudar
    s = f"{B}/base/VSocBase"; d = os.path.basename(os.path.dirname(elf)); f = f"{B}/cache/{'' if d == 'elf' else d + '.'}{os.path.basename(elf)}.{lat}.json"
    if os.path.exists(f) and os.path.getmtime(f) > max(os.path.getmtime(elf), os.path.getmtime(s)): return json.load(open(f))
    r = run(s, elf, [f"--lat={lat}"]); os.makedirs(f"{B}/cache", exist_ok=True)
    if r["ret"] == "0": json.dump(r, open(f, "w"))
    return r

def suite(names, sims, lats, cfgs, jobs=14, quiet=False, d="elf"):
    """-> {(sim, lat, cfg, nome): (base, resultado, ok)}"""
    elfs = [e for e in sorted(glob.glob(f"{B}/{d}/*.elf")) if not names or any(os.path.basename(e).startswith(n) for n in names)]
    out = {}
    with cf.ThreadPoolExecutor(jobs) as ex:
        base = {(e, l): ex.submit(cached_base, e, l) for e in elfs for l in lats}
        fut = {(s, l, c, e): ex.submit(run, f"{B}/{s}/VSocStu", e, [f"--lat={l}", *CFG[c]]) for s in sims for l in lats for c in cfgs for e in elfs}
        for (s, l, c, e), f in fut.items():
            b, r = base[e, l].result(), f.result()
            ok = b["ret"] == r["ret"] == "0" and b["ram_hash"] == r["ram_hash"] and ("irq" in c or all(b[k] == r[k] for k in ("instr", "pc_hash")))
            out[s, l, c, os.path.basename(e)[:-4]] = (b, r, ok)
    return out

def gmean(x): return math.exp(sum(map(math.log, x)) / len(x)) if x else float("nan")
def speed(b, r): return int(b["roi_cycles"]) / int(r["roi_cycles"])

if __name__ == "__main__":
    p = argparse.ArgumentParser(); p.add_argument("names", nargs="*"); p.add_argument("--sim", default="stu"); p.add_argument("--lat", default="40")
    p.add_argument("--cfg", default="stu"); p.add_argument("-v", action="store_true"); p.add_argument("--dir", default="elf"); a = p.parse_args(); t0 = time.time()
    res = suite(a.names, a.sim.split(","), [int(x) for x in a.lat.split(",")], a.cfg.split(","), d=a.dir); bad = 0
    cols = sorted({k[:3] for k in res}, key=lambda k: list(res).index(next(x for x in res if x[:3] == k))); names = sorted({k[3] for k in res})
    print(f"{'':16}" + "".join(f"{s+'/'+str(l)+'/'+c:>18}" for s, l, c in cols))
    for n in names:
        row = ""
        for k in cols:
            b, r, ok = res[(*k, n)]; bad += not ok
            row += f"{'FALHA '+str(r['ret'])[:9]:>18}" if not ok else f"{speed(b, r):18.3f}"
        if a.v and all(res[(*k, n)][2] for k in cols):
            r = res[(*cols[0], n)][1]; row += "  " + " ".join(f"{k}={r[k]}" for k in ("roi_cycles", "commits", "forks_l2", "cyc_par", "cyc_commit", "opaque_loops", "l0_loops", "unprofitable", "sq_int", "sq_sync", "sq_exc", "sq_exit", "sq_reg", "sq_mem"))
        print(f"{n:16}{row}")
    for g in ("k_", "rv_", "eb_", "cm_", "tk_", "ts_", "pb_", "bb_"):
        if any(n.startswith(g) for n in names):
            print(f"{'gmean '+g:16}" + "".join(f"{gmean([speed(*res[(*k, n)][:2]) for n in names if n.startswith(g) and res[(*k, n)][2]]):18.3f}" for k in cols))
    print(f"{len(res)} execuções, {bad} falhas, {time.time()-t0:.0f} s"); sys.exit(bad != 0)
