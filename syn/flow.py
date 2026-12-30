#!/usr/bin/env python3
"""Área e tempo da STU num SoC Supernova (Nangate45 aberto, 1,1 V, 25 C, canto típico).

  flow.py synth [--only m1,m2] [--clk 2.0] [-j 6]   sv2v + Yosys, um processo por módulo
  flow.py area                                      tabela de área do SoC (cluster com e sem STU)
  flow.py sta   [--only ...]                        OpenSTA: pior caminho registrador a registrador

O posicionamento da STU no OpenROAD está em syn/pnr.tcl. 'o:' prefixa módulos do
Supernova original; sem prefixo, os com os ganchos da STU. Cada módulo é achatado e
mapeado sozinho, com clock gating. Caches e BTB são macros (sram_area).
"""
import argparse, json, os, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor, as_completed
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); HOME = os.path.expanduser("~")
LIB  = os.environ.get("NANGATE45", HOME + "/eda/pdk/nangate45") + "/lib/NangateOpenCellLibrary_typical.lib"
SV2V = os.environ.get("SV2V", HOME + "/eda/sv2v/sv2v-Linux/sv2v")
STA  = os.environ.get("STA", HOME + "/eda/src/OpenSTA/build3/sta")
SN   = os.environ.get("SUPERNOVA", HOME + "/Supernova_Core") + "/rtl"
OUT  = ROOT + "/build/syn"
ap = argparse.ArgumentParser(); ap.add_argument("cmd"); ap.add_argument("--only"); ap.add_argument("--clk", type=float, default=2.0)
ap.add_argument("-j", type=int, default=6); a = ap.parse_args()

STU = "context_manager fork_controller live_in_table loop_detector memory_tracker read_set perf_counters profit_predictor store_buffer engine".split()
IQ  = {"iqi": dict(N=32, NP=3, IS_MEM=0), "iqm": dict(N=24, NP=1, IS_MEM=1), "iqf": dict(N=16, NP=1, IS_MEM=0)}
# módulo -> (arquivo, módulo, parâmetros, caixas-pretas)
CORE_BOX = ["supernova_" + m for m in "fetch lsu iq rename fpu csr".split()]
def plan():
    P = {"stu_" + m: ("v", "stu_" + m, {}, []) for m in STU}
    P["stu_engine"] = ("v", "stu_engine", {}, ["stu_" + m for m in STU if m not in ("engine", "store_buffer")])
    P["stu_top"] = ("v", "stu_top", {}, ["stu_engine", "stu_store_buffer"])
    for pre, d in (("", "v"), ("o:", "o")):
        P[pre + "core"] = (d, "supernova_core", {}, CORE_BOX)
        P[pre + "lsu"] = (d, "supernova_lsu", {}, []); P[pre + "rename"] = (d, "supernova_rename", {}, [])
    for m in "fetch fpu csr ptw".split(): P["o:" + m] = ("o", "supernova_" + m, {}, [])
    for k, v in IQ.items(): P["o:" + k] = ("o", "supernova_iq", v, [])
    for n in (2, 4, 8): P[f"ic{n}"] = ("v", "supernova_interconnect", dict(NC=n), [])
    return P
P = plan()

def frontend():
    global SRC
    mods = "common/supernova_pkg common/supernova_csr frontend/supernova_rvc_expander frontend/supernova_decoder frontend/supernova_fetch " \
           "cache/supernova_icache memory/supernova_tlb memory/supernova_pma memory/supernova_pmp memory/supernova_ptw backend/supernova_lsu " \
           "backend/supernova_div fpu/supernova_fpu backend/supernova_iq backend/supernova_rename core/supernova_core cluster/supernova_interconnect".split()
    stu = [ROOT + "/src/stu_pkg.sv"] + [f"{ROOT}/src/stu_{m}.sv" for m in STU + ["safety_filter", "validator", "top"]]
    SRC = {"v": [ROOT + "/src/stu_pkg.sv"] + [f"{ROOT}/build/supernova/rtl/{m}.sv" for m in mods[:-1]], "o": [f"{SN}/{m}.sv" for m in mods[:-1]]}
    for d, fs in (("v", stu + [f"{ROOT}/build/supernova/rtl/{m}.sv" for m in mods]), ("o", [f"{SN}/{m}.sv" for m in mods])):
        os.makedirs(f"{OUT}/{d}", exist_ok=True)
        for f in os.listdir(f"{OUT}/{d}"): os.remove(f"{OUT}/{d}/{f}")
        # 'return' dentro de laço vira latch no sv2v: reescrito sem mudar a função
        src = []
        for f in fs:
            x = open(f).read()
            x = re.sub(r"(function automatic logic (\w+)\([^;]*;\s*)(for \(.*?\) if \(.*?\)) return 1'b1;\s*return 1'b0;", r"\1\2 = 1'b0; \3 \2 = 1'b1;", x, flags=re.S)
            x = re.sub(r"= (\w+\(\w+\))\[(\d+)\];", r"= 1'(\1 >> \2);", x)      # seleção de bit em chamada de função
            x = re.sub(r"(\b(?!if|for)\w+\(\w+\))\[(\d+):0\]", lambda m: f"{int(m[2])+1}'({m[1]})", x)
            src.append(f"{OUT}/{d}.src/{os.path.basename(f)}"); os.makedirs(os.path.dirname(src[-1]), exist_ok=True); open(src[-1], "w").write(x)
        subprocess.run([SV2V, "-DSYNTHESIS", "-DSTU_TAPS=4", "-w", f"{OUT}/{d}"] + src, check=True, stderr=subprocess.DEVNULL)

def split_ff(src):
    """Um always por registrador: a mesma função, e o PROC do Yosys deixa de levar horas."""
    L = src.split("\n"); out = []; i = 0; lhs = re.compile(r"^\s*(?:[\w'\[\]:]+: )?(\w+)(\[.*\])? <= .*;$"); blk = re.compile(r"^\s*(\w+)(\[.*\])? = ")
    while i < len(L):
        if not re.match(r"\talways @\(posedge clk", L[i]): out.append(L[i]); i += 1; continue
        j = i + 1
        while re.match(r"\t\t|$", L[j]): j += 1
        b = L[i+1:j]; i0, i = i, j
        regs = list(dict.fromkeys(m.group(1) for x in b if (m := lhs.match(x))))
        loc = {n for x in b if (m := re.match(r"\s*reg (?:signed )?(?:\[.*?\] )?([\w, ]+?)(?: \[.*)?;$", x)) for n in m.group(1).split(", ")}
        odd = [x for x in b if ((m := blk.match(x)) and m.group(1) not in loc) or re.match(r"\s*(\{.*\} <=|\$)", x) or (re.match(r"\s*(?:[\w'\[\]:]+: )?\w+(\[.*\])? <= ", x) and not x.endswith(";"))]
        if odd or len(regs) < 2: print("   bloco inteiro:", L[i0].strip(), odd[:2], file=sys.stderr) if odd else None; out += L[i0:j]; continue
        # ramo do reset: até o 'else' no mesmo recuo do 'if (!rst_n)'
        rst = next((k for k, x in enumerate(b) if x.startswith("\t\telse")), 0) if "negedge" in L[i0] else 0
        for n, g in enumerate(regs):
            clr = any((m := lhs.match(x)) and m.group(1) == g for x in b[:rst])
            out.append(L[i0] if clr or not rst else "\talways @(posedge clk)")
            out += [re.sub(r"(sv2v_autoblock_\d+)", r"\1_%d" % n, re.sub(r"^(\s*(?:[\w'\[\]:]+: )?).*", r"\1;", x) if (m := lhs.match(x)) and m.group(1) != g else x) for x in b]
    return "\n".join(out)

ABC = "+strash;ifraig;scorr;strash;&get,-n;&dch,-f;&nf,{D};&put;buffer,-c,-N,16;topo;upsize,{D};dnsize,{D}"
# módulos grandes: sem a varredura SAT nem as escolhas estruturais, que levam horas
ABC_BIG = "+strash;balance;&get,-n;&nf,{D};&put;buffer,-c,-N,16;topo;upsize,{D};dnsize,{D}"
# lidos direto do SystemVerilog pelo slang: no leitor padrão o PROC_MUX destes leva horas
SLANG = {"core", "o:core", "o:fpu"}
BIG = {"stu_store_buffer", "o:fpu", "core", "o:core", "lsu", "o:lsu", "rename", "o:rename", "o:fetch"}
def fn(k): return k.replace(":", "_")
def synth_one(k):
    d, top, par, box = P[k]; n = fn(k); t0 = time.time(); base = f"{OUT}/{n}"
    kids, st = [], [top]                                  # fecho dos filhos
    while st:
        m = st.pop()
        if m in kids or not os.path.exists(f"{OUT}/{d}/{m}.v"): continue
        kids.append(m)
        if m in box: continue
        st += re.findall(r"^\s*((?:stu|supernova)_\w+)\s*(?:#\(|\w+\s*\()", open(f"{OUT}/{d}/{m}.v").read(), re.M)
    s = f"read_verilog -sv {ROOT}/syn/membb.v\n"
    for m in kids[1:]: s += f"read_verilog -sv {'-lib ' if m in box else ''}{OUT}/{d}/{m}.v\n"
    src = open(f"{OUT}/{d}/{top}.v").read()
    for p, v in par.items():
        src, c = re.subn(r"(parameter (?:signed )?\[[^]]*\] %s = )[^;,\n]+" % p, r"\g<1>%d" % v, src, count=1); assert c, (k, p)
    open(base + ".src.v", "w").write(split_ff(src) if k in BIG and d + top[:4] != "vstu_" else src)
    rd = f"read_verilog -sv {base}.src.v"
    if k in SLANG:
        s = f"read_verilog -sv {ROOT}/syn/membb.v\n"
        rd = f"read_slang -DSYNTHESIS -DSTU_TAPS=4 --unroll-limit 1000000 --allow-use-before-declare --top {top} " + " ".join("--blackboxed-module " + b for b in box) + " " + " ".join(SRC[d])
    s += f"""{rd}
hierarchy -check -top {top}
proc
flatten
opt_expr
opt_clean
memory_collect
techmap -map {ROOT}/syn/mem_bb.v
opt -full
synth -top {top} -booth{" -noshare" if k == "o:fpu" else ""} -noabc -run coarse:check
opt_dff
clockgate -liberty {LIB} -min_net_size 6 -dont_use CLKGATETST_*
dfflibmap -liberty {LIB}
abc -liberty {LIB} -D {int(a.clk*750)} -constr {ROOT}/syn/abc.constr -script {ABC_BIG if k in BIG else ABC}
opt_clean -purge
hilomap -hicell LOGIC1_X1 Z -locell LOGIC0_X1 Z
rename -wire
tee -q -o {base}.stat stat -liberty {LIB} -json
write_verilog -noattr -nohex -nodec {base}.net.v
"""
    open(base + ".ys", "w").write(s)
    r = subprocess.run(f"ulimit -v {14000000 if k == "o:fpu" else 9000000}; exec yosys -s {base}.ys", shell=True, stdout=open(base + ".log", "w"), stderr=subprocess.STDOUT)
    if r.returncode: return k, None, open(base + ".log").read()[-500:]
    st = json.loads(re.search(r"\{.*\}", open(base + ".stat").read(), re.S).group(0))["design"]
    ct = st["num_cells_by_type"]; net = open(base + ".net.v").read().replace("wire signed ", "wire ").replace("put signed ", "put ")
    mem = [tuple(int(x, 2) for x in re.findall(r"\.(?:SIZE|WIDTH|RP|WP)\(\d+'s?b([01]+)\)", m)) for m in re.findall(r"MEMBB #\((.*?)\n\s*\)", net, re.S)]
    # os leitores do OpenSTA e do OpenROAD não aceitam parâmetros em instância
    net = re.sub(r"^(  \S+) #\(\n.*?\n  \) ", r"\1 ", net, flags=re.S | re.M)
    open(base + ".net.v", "w").write(net)
    cnt = lambda p: sum(v for c, v in ct.items() if re.match(p, c))
    return k, dict(area=st["area"], cells=st["num_cells"], ff=cnt("S?DFF"), icg=cnt("CLKGATE"), latch=cnt("DL[HL]"), mem=mem, secs=round(time.time() - t0)), ""

def load(): return json.load(open(OUT + "/synth.json")) if os.path.exists(OUT + "/synth.json") else {}
if a.cmd == "synth":
    frontend(); res = load(); ks = a.only.split(",") if a.only else list(P)
    ks.sort(key=lambda k: ("core" not in k, "store" not in k, "lsu" not in k))
    with ThreadPoolExecutor(a.j) as ex:
        for f in as_completed([ex.submit(synth_one, k) for k in ks]):
            k, r, e = f.result()
            if r is None: print("***", k, e, flush=True); continue
            res = load(); res[k] = r; json.dump(res, open(OUT + "/synth.json", "w"), indent=1)
            print(f"{k:22}{r['area']:10.0f} um2 {r['cells']:8} cél. {r['ff']:6} FF {r['icg']:4} ICG {r['secs']:4} s  {r['mem'] or ''}{' LATCH!' if r['latch'] else ''}", flush=True)
if a.cmd == "sta":
    def one(k):
        n = fn(k); top = P[k][1]
        need = [n] + ([fn("stu_" + m) for m in STU] if k == "stu_top" else [])
        t = f"read_liberty {LIB}\n" + "".join(f"read_verilog {OUT}/{m}.net.v\n" for m in need) + f"""link_design {top}
create_clock -name clk -period {a.clk} [get_ports clk]
set_input_delay 0 -clock clk [all_inputs]
puts "R2R"
report_checks -path_delay max -from [all_registers -clock_pins] -to [all_registers -data_pins] -fields {{fanout net}} -digits 3
puts "OUT"
report_checks -path_delay max -from [all_registers -clock_pins] -to [all_outputs] -digits 3
puts "INP"
report_checks -path_delay max -from [all_inputs] -to [all_registers -data_pins] -digits 3
"""
        open(f"{OUT}/{n}.sta.tcl", "w").write(t)
        o = subprocess.run([STA, "-no_splash", "-exit", f"{OUT}/{n}.sta.tcl"], capture_output=True, text=True); o = o.stdout + o.stderr
        open(f"{OUT}/{n}.sta.rpt", "w").write(o)
        r = []
        for sec in ("R2R", "OUT", "INP"):
            b = o.split(sec + "\n")[-1]; m = re.search(r"([\d.]+)\s+data arrival time", b); r.append(float(m.group(1)) if m else None)
        return k, r, (re.findall(r"^Startpoint: (\S+)|^Endpoint: (\S+)", o.split("R2R\n")[-1], re.M)[:2])
    with ThreadPoolExecutor(a.j) as ex:
        for k, r, p in ex.map(one, a.only.split(",") if a.only else [k for k in load()]): print(f"{k:22} reg-reg {r[0]} ns  saída {r[1]}  entrada {r[2]}", p, flush=True)
if a.cmd == "area":
    R = load(); mm = lambda x: x / 1e6
    # SRAM: célula 6T de 0,37 um2, x2 por ser 1R1W, 50 % de eficiência. As leituras paralelas são vias do mesmo conjunto.
    sram = lambda k: sum(m[1] * m[2] * 0.37 * 2 / 0.5 for m in R[k]["mem"])
    logic = lambda ks: sum(R[k]["area"] for k in ks)
    base = ["o:core", "o:fetch", "o:lsu", "o:rename", "o:csr", "o:iqi", "o:iqm", "o:iqf", "o:fpu"]
    miss = [k for k in base if k not in R]
    if miss: print("AINDA SEM SÍNTESE (fora da soma):", miss)
    base = [k for k in base if k in R]
    c_log, c_ram = logic(base), sum(sram(k) for k in base)
    hooks = {k: R[k]["area"] - R["o:" + k]["area"] for k in ("core", "lsu", "rename")}; h = sum(hooks.values())
    stu = {k: v["area"] for k, v in R.items() if k.startswith("stu_")}; s = sum(stu.values())
    print("STU, um2:"); [print(f"  {k:24}{v:10.0f}  {100*v/s:5.1f} %") for k, v in sorted(stu.items(), key=lambda x: -x[1])]; print(f"  {'total':24}{s:10.0f}  ({sum(R[k]['ff'] for k in stu)} FF)")
    print("Supernova, um2 de lógica:"); [print(f"  {k[2:]:24}{R[k]['area']:10.0f}") for k in base]; print(f"  {'total':24}{c_log:10.0f}  + SRAM {c_ram:.0f} = {mm(c_log + c_ram):.3f} mm2")
    print("Ganchos por núcleo, um2:", {k: round(v) for k, v in hooks.items()}, f"total {h:.0f} ({100*h/(c_log+c_ram):.1f} % do núcleo)")
    print(f"{'núcleos':>8}{'cluster':>10}{'com STU':>10}{'STUs':>9}{'ganchos':>9}{'acréscimo':>11}{'só STU no total':>17}")
    for n in (2, 4, 8):
        b = n * (c_log + c_ram) + R[f"ic{n}"]["area"]; t = b + n / 2 * s + n * h
        print(f"{n:8}{mm(b):10.3f}{mm(t):10.3f}{mm(n/2*s):9.3f}{mm(n*h):9.3f}{100*(t/b-1):10.1f}%{100*n/2*s/t:16.1f}%")
