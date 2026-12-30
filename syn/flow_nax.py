#!/usr/bin/env python3
"""Área e tempo da STU no NaxRiscv (Nangate45, mesmas regras de flow.py).

  flow_nax.py synth [--only m1,m2] [-j 6]    sv2v + Yosys por módulo e por variante
  flow_nax.py core  base|stu                 os dois harts do NaxRiscv (Verilog do SpinalHDL)
  flow_nax.py area                           tabela: STU por módulo, variantes H1/H2, acréscimo no par
  flow_nax.py sta   [--only ...]             pior caminho registrador a registrador
"""
import sys
argv = sys.argv[:]; sys.argv = [argv[0], "none"] + [x for x in argv[2:] if x.startswith("-j") or x.isdigit()]
_s = open(__file__.rsplit("/", 1)[0] + "/flow.py").read(); exec(_s[:_s.index("def load()")])
CMD = argv[1]; ARG = argv[2:]; ONLY = ARG[ARG.index("--only") + 1].split(",") if "--only" in ARG else None
OUT = ROOT + "/build/syn_nax"; os.makedirs(OUT + "/v.src", exist_ok=True); os.makedirs(OUT + "/v", exist_ok=True)
KIDS = "context_manager fork_controller live_in_table loop_detector memory_tracker perf_counters profit_predictor l1_buffer read_set".split()
P = {k: ("v", "stu_" + k, {}, []) for k in KIDS if k not in ("memory_tracker", "l1_buffer", "read_set")}
P["engine"] = ("v", "stu_engine", {}, ["stu_" + k for k in KIDS])
P["live_in_table_nopre"] = ("v", "stu_live_in_table", dict(PRE=0), [])
P["tap_decode"] = ("v", "stu_tap_decode", {}, [])
for d in (64, 32):
    for g in (1, 4, 8): P[f"tracker{d}_g{g}"] = ("v", "stu_memory_tracker", dict(DEPTH=d, SOFT=d * 5 // 8, HARD=d * 7 // 8, GRAN=g), [])
for d, g in ((128, 1), (128, 2), (64, 1), (64, 2), (64, 4), (32, 4)): P[f"tracker{d}_g{g}_nw"] = ("v", "stu_memory_tracker", dict(DEPTH=d, SOFT=d * 5 // 8, HARD=d * 7 // 8, GRAN=g, OWN_W=0), [])
P["profit_predictor32"] = ("v", "stu_profit_predictor", dict(DEPTH=32), [])
P["role_glue"] = ("v", "stu_role_glue", {}, [])
P["read_set_sram"] = ("v", "stu_read_set", {}, [])
for d in (32, 16):
    P[f"buffer{d}_sram"] = ("v", "stu_l1_buffer", dict(DEPTH=d, SOFT=d // 2, HARD=max(d - 10, d * 5 // 8)), [])
    P[f"buffer{d}_ff"] = P[f"buffer{d}_sram"]
BIG |= {k for k in P if k.startswith("buffer")}

def fe():
    src = []
    for f in [f"{ROOT}/src/stu_{m}.sv" for m in ["pkg"] + KIDS + ["safety_filter", "validator", "tap_decode", "engine"]] + [ROOT + "/syn/role_glue.sv"]:
        x = open(f).read(); src.append(f"{OUT}/v.src/{os.path.basename(f)}"); open(src[-1], "w").write(x)
    subprocess.run([SV2V, "-DSYNTHESIS", "-DSTU_TAPS=2", "-DSTU_PA=32", "-w", OUT + "/v"] + src, check=True)

def one(k):
    # a SRAM do buffer (16 Kb) fica abaixo do limiar de macro de mem_bb.v: escolhida pela variante
    lim = 1 if k.endswith("_sram") else 24000
    r = f"{OUT}/mem_bb.{k}.v"; open(r, "w").write(open(ROOT + "/syn/mem_bb.v").read().replace("< 24000", f"< {lim}"))
    global synth_one
    return synth_one(k)
_so = _s[_s.index("def synth_one"):_s.index("def load()")].replace("-map {ROOT}/syn/mem_bb.v", "-map {OUT}/mem_bb.{k}.v").replace("((?:stu|supernova)_\\w+)", "(stu_\\w+)")
exec(_so)
def load(): return json.load(open(OUT + "/synth.json")) if os.path.exists(OUT + "/synth.json") else {}
def save(k, r): x = load(); x[k] = r; json.dump(x, open(OUT + "/synth.json", "w"), indent=1)
sram = lambda r: sum(m[1] * m[2] * 0.37 * 2 / 0.5 for m in r["mem"])      # como em flow.py: 6T, 1R1W, 50 %

if CMD == "synth":
    fe(); ks = ONLY or list(P)
    with ThreadPoolExecutor(a.j) as ex:
        for f in as_completed([ex.submit(one, k) for k in ks]):
            k, r, e = f.result()
            if r is None: print("***", k, e, flush=True); continue
            save(k, r); print(f"{k:18}{r['area']:10.0f} um2 + SRAM {sram(r):7.0f} {r['ff']:6} FF {r['secs']:4} s{' LATCH!' if r['latch'] else ''}", flush=True)
if CMD == "core":
    w = ARG[0]; v = f"{ROOT}/build/tp/gen/{w}/Soc{w.capitalize()}.v"; res = {}
    def nax(top):
        b = f"{OUT}/nax_{w}_{top}"; t = time.time()
        open(b + ".mem.v", "w").write(open(ROOT + "/syn/mem_bb.v").read().replace("< 24000", "< 8000"))
        open(b + ".ys", "w").write(f"""read_verilog -sv {ROOT}/syn/membb.v
read_verilog -sv -DSYNTHESIS {v}
hierarchy -top {top}
proc
flatten
opt_expr
opt_clean
memory_collect
techmap -map {b}.mem.v
opt
synth -top {top} -booth -noabc -run coarse:check
opt_dff
clockgate -liberty {LIB} -min_net_size 6 -dont_use CLKGATETST_*
dfflibmap -liberty {LIB}
abc -liberty {LIB} -D 1500 -constr {ROOT}/syn/abc.constr -script {ABC_BIG}
opt_clean -purge
tee -q -o {b}.stat stat -liberty {LIB} -json
write_verilog -noattr -nohex -nodec {b}.net.v
""")
        r = subprocess.run(f"ulimit -v 9000000; exec yosys -s {b}.ys", shell=True, stdout=open(b + ".log", "w"), stderr=subprocess.STDOUT)
        if r.returncode: print("***", top, open(b + ".log").read()[-600:]); return
        st = json.loads(re.search(r"\{.*\}", open(b + ".stat").read(), re.S).group(0))["design"]; ct = st["num_cells_by_type"]
        net = open(b + ".net.v").read()
        mem = [tuple(int(x, 2) for x in re.findall(r"\.(?:SIZE|WIDTH|RP|WP)\(\d+'s?b([01]+)\)", m)) for m in re.findall(r"MEMBB #\((.*?)\n\s*\)", net, re.S)]
        r = dict(area=st["area"], cells=st["num_cells"], ff=sum(n for c, n in ct.items() if "DFF" in c), mem=mem, secs=round(time.time() - t))
        save(f"nax:{w}:{top}", r); print(top, w, round(r["area"]), "um2 + SRAM", round(sram(r)), r["ff"], "FF", r["secs"], "s", flush=True)
    for top in (["NaxRiscv", "NaxRiscv_1"] if len(ARG) < 2 else ARG[1:]): nax(top)
if CMD == "sta":
    for k in ONLY or [k for k in load() if ":" not in k and k != "engine"]:
        t = f"read_liberty {LIB}\nread_verilog {OUT}/{k}.net.v\nlink_design {P[k][1]}\ncreate_clock -name clk -period {a.clk} [get_ports clk]\nreport_checks -path_delay max -from [all_registers -clock_pins] -to [all_registers -data_pins] -digits 3\n"
        open(f"{OUT}/{k}.tcl", "w").write(t); o = subprocess.run([STA, "-no_splash", "-exit", f"{OUT}/{k}.tcl"], capture_output=True, text=True).stdout
        m = re.search(r"([\d.]+)\s+data arrival time", o); print(f"{k:18} reg-reg {m.group(1) if m else '?'} ns", re.findall(r"point: (\S+)", o)[:2], flush=True)
if CMD == "area":
    j = load(); A = lambda k: j[k]["area"] + sram(j[k]); tot = 0
    for k, n in [(m, 1) for m in "role_glue fork_controller perf_counters loop_detector engine context_manager live_in_table_nopre profit_predictor read_set_sram buffer32_sram".split()] + [("tap_decode", 4)]:
        tot += n * A(k); print(f"{k:20}{n * A(k):10.0f} um2")
    pair = {w: A(f"nax:{w}:NaxRiscv") + A(f"nax:{w}:NaxRiscv_1") for w in ("base", "stu")}; h = pair["stu"] - pair["base"]
    print(f"STU {tot:.0f} + ganchos {h:.0f} = {100 * (tot + h) / pair['base']:.2f} % do par de NaxRiscv ({pair['base']:.0f} um2, sem L2)")
