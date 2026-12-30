#!/usr/bin/env python3
"""Gera programas C com laços aleatórios (reduções, dependências a distância
aleatória, aliasing, acessos desalinhados, FP, saídas antecipadas, laços
aninhados, chamadas) e compara STU x Nebula original: PCs e RAM idênticos.

  fuzz.py [-n 60] [--seed 1] [--sim binário]
"""
import argparse, os, random, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser()
ap.add_argument("-n", type=int, default=60); ap.add_argument("--seed", type=int, default=1)
ap.add_argument("--window", type=float, default=0, help="fração de laços de janela deslizante"); ap.add_argument("--sim"); ap.add_argument("--core", default="supernova"); ap.add_argument("-j", type=int, default=max(2, (os.cpu_count() or 4) - 2))
a = ap.parse_args()
NAX = a.core == "nax"
a.sim = a.sim or (f"{R}/build/nax/stu/VSocStu" if NAX else f"{R}/build/{a.core}/stu2/Vstu_cluster")
BASE = f"{R}/build/nax/base/VSocBase" if NAX else f"{R}/build/{a.core}/base1/Vbase"
CC = os.environ.get("RISCV", os.path.expanduser("~/eda/riscv")) + "/bin/riscv64-unknown-elf-gcc"
D = f"{R}/build/fuzz/{a.core}"; os.makedirs(D, exist_ok=True)

def loop(r, k):
    n = r.choice([3, 20, 60, 150, 400, 900])
    T = r.choice(["int8_t", "int16_t", "int32_t", "int64_t", "uint32_t"])
    b = []
    for _ in range(r.randint(1, 5)):
        d = r.choice([0, 0, 0, 1, 2, 7, 64, 200])
        s, t = r.choice("ABC"), r.choice("ABC")
        b.append(r.choice([
            f"{s}[i+{d}] = {t}[i]*{r.randint(3,99)} + i;",
            f"{s}[i] = {t}[i+{d}] ^ (x >> {r.randint(1,9)});",
            f"x += {t}[i+{d}];",
            f"y ^= {t}[i] + x;" if r.random() < .3 else f"y += (uint64_t){t}[i] * {r.randint(3,99)};",
            f"w -= (int32_t){t}[i];",
            f"{s}[({t}[i] & 255)] += {r.randint(1,9)};",
            f"if ({t}[i] & {1 << r.randint(0,5)}) {{ x += 3; {s}[i] = w; }}",
            f"F[i] = F[i] * 1.0625 + (double){t}[i];" if r.random() < .7 else "f = f * 0.5 + F[i];",
            f"{{ uint32_t u; memcpy(&u, (char *)A + i * 4 + {r.randint(1,3)}, 4); y += u; }}",
            f"*(uint32_t __attribute__((aligned(1))) *)((char *)B + i * 8 + {r.randint(1,7)}) = (uint32_t)x + i;",
            f"y += h({t}[i], i);",
            f"for (int j = 0; j < (int)({t}[i] & 7); j++) {{ x += j * y; C[j] += i; }}",
            f"if (x == {r.randint(0,3)} * 1000003u) break;",
            f"y = y * 31 + {t}[(y >> 7) & 511];",
            f"{s}[i] = y / ((x & 15) + 1);",
        ]))
    if r.random() < .06: b.append(r.choice(["__sync_fetch_and_add(&A[5], 1);", "__sync_synchronize();"]))
    st = r.choice([1, 1, 1, 2, 3])
    head = f"for (long i = 0; i < {n}; i += {st})" if r.random() < .7 else f"for (long i = {n} - 1; i >= 0; i -= {st})"
    s = f"  {head} {{\n    " + "\n    ".join(b) + "\n  }\n"
    if r.random() < .4: s = f"  for (int o = 0; o < {r.randint(2,6)}; o++) {{\n{s}    x += o; }}\n"
    return f"NI void L{k}(void) {{ {T} *A = (void *)mA, *B = (void *)(mA + {r.choice([0, 8, 4096, 12000])}), *C = (void *)mC;\n" \
           f"  uint64_t x = gx, y = gy; int32_t w = gw; double f = gf;\n{s}  gx = x; gy = y; gw = w; gf = f; }}\n"

def window(r, k):
    """janela deslizante: valores de iterações anteriores guardados em registrador (pré-rolagem)"""
    n, w = r.choice([20, 150, 400, 900, 2000]), r.randint(1, 3)
    T = r.choice(["int16_t", "int32_t", "int64_t", "uint32_t"]); s, t = r.choice("ABC"), r.choice("ABCDD")
    d = r.choice([0, 1, 1, 2]); p = [f"p{j}" for j in range(w)]
    b = [f"{T} c = {t}[i+{d}];" if r.random() < .8 else f"{T} c = {t}[i+{d}] + p0;"]
    e = " + ".join(f"{q}*{r.randint(2, 9)}" for q in p)
    b.append(r.choice([f"{s}[i] = {e} + c;", f"x += {e} ^ c;", f"{s}[i+1] = c - ({e});", f"if ((c + p0) & {1 << r.randint(0, 4)}) y += {e};"]))
    b.append(r.choice(["", "x += c;", f"y ^= {s}[i];", "w -= (int32_t)p0;", "gw = (int32_t)p0;"]))
    if r.random() < .15: b.append(f"if (c == {r.randint(0, 99)}) p0 = 7; else p0 = p0;")
    b += [f"{p[j]} = {p[j+1]};" for j in range(w - 1)] + [f"{p[-1]} = c;"]
    return f"NI void L{k}(void) {{ {T} *A = (void *)mA, *B = (void *)(mA + {r.choice([0, 8, 4096, 12000])}), *C = (void *)mC, *D = (void *)(mC + 16000);\n" \
           f"  uint64_t x = gx, y = gy; int32_t w = gw; {T} " + ", ".join(f"{q} = {t}[{j}]" for j, q in enumerate(p)) + \
           f";\n  for (long i = {w}; i < {n}; i++) {{\n    " + "\n    ".join(b) + "\n  }\n  gx = x + p0; gy = y; gw = w; }\n"

def one(i):
    seed = a.seed * 100000 + i; r = random.Random(seed); n = r.randint(3, 7)
    src = "#include <stdint.h>\n#include <string.h>\n#define NI __attribute__((noinline))\n" \
          "char mA[40000] __attribute__((aligned(64))), mC[40000] __attribute__((aligned(64))); double F[4096];\n" \
          "uint64_t gx = 1, gy = 2; int32_t gw = 3; double gf = 1.5;\n" \
          "static NI uint64_t h(uint64_t a, long i) { a ^= a >> 13; if (a & 4) a += i; return a * 0x9E3779B97F4A7C15ull; }\n"
    src += "".join((window if r.random() < a.window else loop)(r, k) for k in range(n))
    src += "int main(void) { uint64_t s = 1234567; for (int i = 0; i < 5000; i++) { s = s * 6364136223846793005ull + 1; uint64_t m = s ^ (s >> 29); ((uint64_t *)mA)[i] = m; ((uint64_t *)mC)[i] = m * 31; }\n" \
           "  for (int i = 0; i < 1200; i++) F[i] = i * 0.25;\n" + "".join(f"  L{k}();\n" for k in range(n)) + "  return 0; }\n"
    c, e = f"{D}/fz_{seed}.c", f"{D}/fz_{seed}.elf"
    open(c, "w").write(src)
    p = subprocess.run([CC, "-march=rv64gc", "-mabi=lp64d", "-mcmodel=medany", r.choice(["-O1", "-O2", "-O2", "-O3"]), "-fno-strict-aliasing", "-w",
                        "-Wl,--no-warn-rwx-segments", "-nostartfiles", *(["-mstrict-align", "-T", R + "/tests/link_nax.ld", R + "/tests/crt_nax.S"] if NAX else ["-T", R + "/tests/link.ld", R + "/tests/crt.S"]), c, "-lc", "-lgcc", "-o", e],
                       capture_output=True, text=True)
    if p.returncode: return seed, "COMPILA", p.stderr[:300], 0, 0
    lat, wl = r.choice(["1", "10", "10", "35"]), r.choice(["1", "2", "9"])
    def go(sim, *o):
        q = subprocess.run([sim, *(["--lat=" + lat] if NAX else ["--rd-lat=" + lat, "--wr-lat=" + wl]), "--max-cycles=3000000", *o, e], capture_output=True, text=True)
        rolls.append(q.stdout.count("PARTIU")); return dict(x.split("=") for x in q.stdout.split("RESULT ")[1].split()) if "RESULT " in q.stdout else {"ret": "crash"}
    b = go(BASE)
    res, com = "ok", 0
    sq = 0
    for o in ([], ["--compose=0"], *([["--main=1"]] if NAX else [["--warm=1"]]), [f"--irq-every={r.randint(700, 5000)}"]):
        s = go(a.sim, *o, *(["+stuev"] if NAX and a.window else []))
        if any(s.get(k) != b.get(k) for k in ("ret", "ram_hash") + (() if NAX and o and "irq" in o[0] else ("pc_hash", "instr"))): res = f"DIVERGE lat={lat} wl={wl} {o} b={b} s={s}"
        com += int(s.get("commits", 0)); sq += sum(int(v) for k, v in s.items() if k.startswith("sq_"))
    if b.get("ret") != "0": res = "BASE " + str(b)
    if res == "ok": os.remove(c); os.remove(e)
    return seed, res, "", com, sq

rolls = []
with ThreadPoolExecutor(a.j) as ex: out = list(ex.map(one, range(a.n)))
bad = [o for o in out if o[1] != "ok"]
for o in bad[:8]: print(o[0], o[1], o[2])
print(f"fuzz: {len(out) - len(bad)}/{len(out)} ok, {sum(o[3] for o in out)} commits, {sum(o[4] for o in out)} squashes" + (f", {sum(rolls)} pré-rolagens" if a.window else ""))
sys.exit(bool(bad))
