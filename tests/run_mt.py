#!/usr/bin/env python3
"""Clusters de 4 e 8 harts com uma STU por par (tests/mt.c).

  run_mt.py [--core supernova] [--n 4,8] [--lat 10,40] [--only ONE,PAR,BUSY,ORDER,RSV] [-j 14]

ONE/PAR/BUSY: dados finais iguais com e sem STU, e o ganho por programa. ORDER e RSV: o
próprio programa confere a ordem de memória e as reservas LR/SC, com IPIs em instantes variados.
"""
import argparse, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser(); ap.add_argument("--core", default="supernova"); ap.add_argument("--n", default="4,8"); ap.add_argument("--lat", default="10")
ap.add_argument("--only", default="ONE,PAR,BUSY,ORDER,RSV"); ap.add_argument("--sfx", default=""); ap.add_argument("-j", type=int, default=max(2, (os.cpu_count() or 4) - 2)); a = ap.parse_args()
IRQ = [0, 411, 777, 1301, 1777, 2903, 5009]
def run(n, t, *o):
    p = subprocess.run([f"{R}/build/{a.core}/stu{n}{a.sfx}/Vstu_cluster", "--max-cycles=3000000", *o, f"{R}/build/elf/mt_{t}_{n}.elf"], capture_output=True, text=True)
    return dict(x.split("=") for x in p.stdout.split("RESULT ")[1].split()) if "RESULT " in p.stdout else {"ret": "crash", "err": p.stderr[-200:]}
bad = 0
with ThreadPoolExecutor(a.j) as ex:
    J = {}
    for n in map(int, a.n.split(",")):
        for t in a.only.split(","):
            for l in a.lat.split(","):
                if t in ("ORDER", "RSV"):
                    for q in IRQ:
                        for c in ((1, 0) if t == "ORDER" and n == 4 else (1,)): J[n, t, l, q, c] = ex.submit(run, n, t, "--rd-lat=" + l, f"--irq-every={q}", f"--compose={c}")
                else:
                    for s in (0, -1): J[n, t, l, s] = ex.submit(run, n, t, "--rd-lat=" + l, f"--stu={s}")
    for n in map(int, a.n.split(",")):
        for t in a.only.split(","):
            for l in a.lat.split(","):
                if t in ("ORDER", "RSV"):
                    rs = [(k, f.result()) for k, f in J.items() if k[:3] == (n, t, l)]
                    f = [(k, r["ret"], r.get("err", "")) for k, r in rs if r["ret"] != "0"]; bad += len(f)
                    s = lambda x: sum(int(r.get(x, 0)) for _, r in rs)
                    print(f"{n} harts lat {l:>3} {t:5}: {len(rs)-len(f)}/{len(rs)} ok; {s('commits')} commits, squash por memória {s('sq_mem')}, interrupção {s('sq_int')}", f or "", flush=True)
                    continue
                b, r = J[n, t, l, 0].result(), J[n, t, l, -1].result()
                ok = b["ret"] == r["ret"] == "0" and b["data_hash"] == r["data_hash"]; bad += not ok
                act = {"ONE": [0], "PAR": range(0, n, 2), "BUSY": range(n)}[t]
                cb, cr = [int(b.get(f"h{h}_cycles", 0)) for h in act], [int(r.get(f"h{h}_cycles", 1)) for h in act]
                print(f"{n} harts lat {l:>3} {t:5}: ganho médio {sum(cb)/sum(cr):.3f}x, até o último terminar {max(cb)/max(cr):.3f}x; ciclos {max(cb)} -> {max(cr)} (por hart sem STU {min(cb)}..{max(cb)}) {'ok' if ok else 'ERRO ' + str((b, r))[:600]}", flush=True)
sys.exit(bad != 0)
