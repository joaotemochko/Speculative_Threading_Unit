# STU: Speculative Threading Unit

The **STU** is a hardware unit, written in SystemVerilog, that speeds up single-threaded programs by running future chunks of a loop on other out-of-order (OoO) RISC-V cores. Its central idea is **commit by composition**: hardware learns how each register evolves across a loop, and joins the results of two cores by *combining* register values instead of only *comparing* them.

It targets the parallelism that lies **beyond the reach of a single core's reorder buffer (ROB)**, and it speculates only when it expects a net gain in cycles.

The STU is not a core. It sits beside a cluster of OoO cores and decides when to fork, what state to send, and whether the result can be kept. Programs need no source changes and no recompilation.

> **Status: work in progress.** This document defines the target architecture. The RTL in `src/` implements it on Supernova and Nebula, in clusters of 2 to 8 cores, and on a pair of third-party NaxRiscv cores, with the gaps listed in the Status section. See [Status](#status).

## Why it exists

An OoO core already extracts the parallelism that fits in its ROB. Sending a few independent instructions to another core would cost more than executing them locally. The STU therefore ignores short-range parallelism and targets:

- loops whose iterations, taken together, exceed the ROB;
- code beyond branches that are hard to predict;
- loops stalled by long cache misses.

**Goal:** single-thread performance. Energy is measured, not assumed.

## Where the STU sits

| Approach | Unmodified binary | Uses other cores | Loop accumulators (`sum += x`) |
| :--- | :---: | :---: | :--- |
| Wider OoO core | Yes | No | Serialized by the dependence |
| Compiler-based TLS | No | Yes | Handled by a compiler transformation |
| Hardware TLS with value prediction | Yes | Yes | Depend on predicting the value |
| **STU** | **Yes** | **Yes** | **Detected and merged in hardware** |

Physically, the STU sits at the **retirement stage** of the cores. It observes only retired instructions, so it never learns from a mispredicted path.

## Core mechanism: commit by composition

### 1. Classify

While a loop runs, the **Live-in Class Table (LCT)** observes retired instructions and gives each register a class:

| Class | Pattern in the loop | Sent at fork | Action at commit |
| :--- | :--- | :--- | :--- |
| **Invariant** | Read, never written | Once per loop entry | None |
| **Stride** | Changes by a constant per iteration | Start value and stride; later values computed locally | Compare with the head core's value |
| **Local** | Written before it is read in every iteration | Nothing | Take the speculative core's value |
| **Reduction** | Only used as `r = r op x`, always with the same `op` | Nothing; starts at the identity of `op` | **Merge: `r = r_head op r_spec`** |
| **Opaque** | Anything else | Best guess, in L1 only | Never committed; the loop may use L0 or L1, not L2 |

### 2. Fork with little state

Floating-point registers use the same classes, except Reduction. A plain fork copies the full register file. Here only invariant and stride registers are sent, and only on the first fork of a loop entry.

### 3. Compose

For `sum += a[i]`, the head core ends chunk *i* with the true partial sum. The speculative core started from 0 and holds only the sum of chunk *i+1*. The STU adds both. The dependence between the chunks disappears without predicting any value.

### Rules that keep it exact

- Supported operations are integer add, `and`, `or`, `xor`, `min` and `max`. Subtraction of `x` is treated as adding its negative. 32-bit forms (`ADDW`) are merged with the same 32-bit operation.
- **Floating-point reductions are not merged.** Rounding makes the result depend on the order, so it could differ from sequential execution.
- Classes are learned from observed iterations, so they can be wrong. Both cores keep checking each retired instruction against the class table. Any deviation, such as reading an accumulator inside the loop, squashes the chunk.

## Execution model

Two roles exist during speculation:

- **Head core:** runs the oldest chunk. It is never speculative, and its results are always correct.
- **Speculative core:** runs the next chunk. Its results stay hidden until validated.

The unit of work is a **chunk** of K consecutive loop iterations. Chunks spread the fork cost over more useful work.

```
Head core:         [ chunk i   ]--- validate ---> continues after chunk i+1
Speculative core:       [ chunk i+1 ]-- waits --> commit or squash
                     ^
                     fork: send live-in registers by class
```

The first version uses one speculative core. More cores are a later extension.

### Lifecycle

1. **Detect.** A backward branch that retires repeatedly identifies a loop. Detection uses retired branches, so a mispredicted branch cannot start a fork.
2. **Decide.** The profit predictor chooses one of the three modes below.
3. **Fork.** The STU sends the live-in registers their classes require. Stride registers are advanced by K iterations, and reductions start at their identity value.
4. **Execute.** The head core runs chunk *i* and stops at the chunk boundary. The speculative core runs chunk *i+1*, with its stores held in a private buffer.
5. **Validate.** All the commit conditions below are checked.
6. **Commit or squash.** On commit, buffered stores become visible in program order and registers are composed by class. On squash, everything is discarded and the head core runs the chunk itself.
7. **Learn.** The measured gain or loss updates the predictor.

## Three adaptive modes

| Mode | When | Action |
| :--- | :--- | :--- |
| **L0: Bypass** | Expected gain is not positive, or the loop contains `FENCE`, `AMO` or `SYSTEM` | Normal execution on one core |
| **L1: Warm** | Commits are unlikely, but the loop misses often in the cache | Run ahead only to bring data into the shared cache; results are always discarded |
| **L2: Speculate** | Commits are likely and the chunk is long enough | Run ahead and keep the results if validation succeeds |

L1 replaces the former "Conservative Parallelism" level, which split 4-instruction blocks between cores. An OoO core already does that work internally.

## Profit predictor

The former History Predictor Table asked "will this fail?". The profit predictor asks **"will this pay off?"**:

```
E[gain] = P_commit       * (T_chunk - C_commit)
        + (1 - P_commit) * (G_warm  - C_squash)
        - C_fork
```

| Term | Meaning |
| :--- | :--- |
| `P_commit` | Estimated probability that the chunk commits |
| `T_chunk` | Cycles the head core would need to run the chunk |
| `G_warm` | Cycles saved by data that a squashed chunk already fetched |
| `C_fork`, `C_commit`, `C_squash` | Measured cost of each event |

The hardware does not need to evaluate this formula directly. A saturating counter per loop can accumulate measured gains and losses.

Rules:

- Entries are tagged and indexed by the PC saved at fork time.
- Reset puts every entry in a probing state, so new loops get a chance.
- Rejected loops are probed again periodically, so one bad phase does not block a loop forever.

## Correctness

**The program must behave exactly as if it had run on one core.** A chunk commits only if all of these hold:

1. The head core reached the chunk boundary without leaving the loop.
2. Every stride register matches the head core's final value, and no register deviated from its class on either core.
3. No older store touched data that the speculative core had already read.
4. All head-core stores from chunk *i* are visible in memory.
5. The speculative core finished its chunk without an exception.

Supporting rules:

- **Stores** stay in the speculative store buffer and forward to the same core's younger loads. Nothing reaches the shared memory before commit.
- **Loads** enter the read-set when they execute. Entries from a mispredicted path are removed when the core flushes.
- **Conflict checks** use physical addresses at the point where head-core stores become visible. They compare bytes, so accesses of different sizes are handled.
- **Other agents** count too: coherence invalidations from other harts or DMA are checked against the read-set.
- **Overflow** of the read-set or store buffer never loses information. The speculative core stalls or the chunk is squashed.
- **Exceptions** and uncached accesses are never handled speculatively. The chunk is squashed and the head core re-executes it.

## Modules

| Module | Function | State |
| :--- | :--- | :--- |
| `stu_pkg` | Shared types and parameters | Implemented |
| `stu_safety_filter` | Marks loops that must not be speculated | Implemented |
| `stu_loop_detector` | Finds loops and chunk boundaries from retired branches | Implemented |
| `stu_profit_predictor` | Chooses L0, L1 or L2 for each loop | Implemented |
| `stu_fork_controller` | Runs the fork lifecycle | Implemented |
| `stu_live_in_table` | Learns and checks the class of each register (LCT) | Implemented |
| `stu_context_manager` | Sends live-ins at fork and composes registers at commit | Implemented |
| `stu_store_buffer` | Holds and forwards speculative stores | Implemented |
| `stu_memory_tracker` | Keeps the read-set and detects conflicts | Implemented |
| `stu_validator` | Decides commit or squash | Implemented |
| `stu_perf_counters` | Records the events needed to measure gain | Implemented |
| `stu_top` | Top level | Implemented |

## What the core must provide

The target core is **Supernova** (OoO). It must expose:

- retired instructions, with PC, opcode, register numbers, branch direction and result;
- read and write access to architectural registers at a chunk boundary;
- load addresses at execution, with ROB identifiers and flush events;
- store addresses and byte masks when stores become visible;
- control to start at a given PC, stop at a chunk boundary, and discard speculative state;
- exception reporting without taking the trap.

**Nebula** (in-order) can serve as a simpler platform for testing the protocol, but it is not the performance target.

## Evaluation

The first question to answer is coverage: **what share of loop execution time becomes eligible only because of composition?** An instruction trace can answer it before the RTL is complete.

Minimum counters: registers sent per fork, forks, commits, squashes by cause, fork cycles, commit cycles, useful speculative cycles, discarded instructions, and cache misses avoided.

Every result should be compared with:

1. one OoO core without the STU;
2. the STU with composition disabled (full register copy and value prediction), to isolate the value of the core mechanism;
3. one OoO core with a strong hardware prefetcher, to isolate the value of L1.

## Known limits

- Floating-point accumulators and pointer chasing (`p = p->next`) are opaque, so those loops never use L2.
- `min` and `max` reductions are recognized only when the binary uses the Zbb instructions. Without them, compilers emit a branch that reads the accumulator, which makes it opaque.
- Reductions kept in memory, such as histograms, are not composed.
- Short loops with few iterations may never repay the fork.
- Speculative cache fills can leak information through timing. This is not addressed yet.

## Open decisions

- **Chunk size:** fixed K, or chosen per loop.
- **Handover on commit:** copy registers back to the head core, or swap the roles of the two cores. Swapping avoids a copy but complicates hart identity.
- **Training length:** how many iterations the LCT observes before trusting a class.

## Relation to prior work

The STU belongs to the field of **thread-level speculation (TLS)**, studied since the 1990s in projects such as Multiscalar, Hydra and STAMPede, and more recently in LoopFrog (MICRO 2025), which runs loop iterations in parallel inside a single OoO core.

The STU builds on ideas that already exist:

- **Hardware TLS on unmodified binaries across cores:** Porter, Choi and Tullsen, "Mapping Out a Path from Hardware Transactional Memory to Speculative Multithreading" (PACT 2009). This is the closest work found. It predicts live-in registers with an increment predictor, squashes on a wrong prediction, and does not discuss reductions.
- **Deciding by estimated profit:** "Dynamic Performance Tuning for Speculative Threads" (ISCA 2009).
- **Mixing speculation with cache warming:** "Combining Thread Level Speculation, Helper Threads and Runahead Execution" (ICS 2009).
- **Speculative reductions through a compiler:** "Exploiting Speculative Thread-Level Parallelism in Data Compression Applications" (LCPC 2006), among others.

**Proposed contribution:** learning register classes entirely in hardware, from unmodified binaries, and using the same table to shrink the fork and to merge reductions at commit. An initial search found no equivalent mechanism. A systematic review of papers and patents is still needed before claiming novelty.

## Status

The RTL runs with two cores: **Supernova** (out of order, commit of 4) and **Nebula** (in order, 2). Neither repository is modified: the RTL is copied to `build/` and patched with `integration/<core>/<core>_stu_hooks.patch`. `integration/stu_cluster.sv` builds clusters of 2, 4 or 8 cores, with one STU per pair of neighbours.

| Command | What it does |
|---|---|
| `make test CORE=supernova` | Correctness: architectural PC sequence and final memory identical to the original single core, `riscv-tests` ISA suite, random programs |
| `make bench CORE=supernova` | Performance with and without the STU |
| `make mt-elfs`, `make sims N=4`, `tests/run_mt.py` | 4 and 8 cores: gain per pair, memory ordering and LR/SC across harts |
| `syn/flow.py synth`, `area`, `sta` and `syn/pnr.tcl` | Area and timing (Yosys, OpenSTA, OpenROAD, Nangate45) |

**Performance.** Geometric mean over 23 programs, against one core of the same type:

| Core | Memory latency | With STU | Without composition |
|---|---:|---:|---:|
| Supernova | 10 | 1.255x | 1.183x |
| Supernova | 40 | 1.175x | 1.137x |
| Nebula | 10 | 1.271x | 1.188x |

**Clusters (Supernova, latency 10).** Gain of each head core when its neighbour is idle: 1.79x with one STU active, 1.65x with two on 4 cores, 1.37x with four on 8 cores. The shared bus serves one transfer at a time and is the limit: the same 8-core test gives 1.69x at latency 1 and 1.04x at latency 25. With every core busy the STU never engages and costs no cycles.

**Area and timing (Nangate45, typical corner).** One STU is 0.464 mm² after synthesis and 0.575 mm² after placement and clock tree. That is 6.4 % of a Supernova cluster; with the core hooks the cluster grows 11.5 %. The worst register-to-register path is 2.8 ns after global routing (about 355 MHz). SRAM area is a model, not a compiled macro. There is no power grid or detailed routing yet.

The two performance tables above were measured with commit `e352d53`. The RTL has changed a lot since then and was not run on these two cores again: they are not ready yet, and NaxRiscv is the core used for development and measurement.

**NaxRiscv** ([SpinalHDL/NaxRiscv](https://github.com/SpinalHDL/NaxRiscv), RV64GC, out of order). Two harts with coherent write-back L1D and a shared L2. The hooks are in `integration/naxriscv/`. The baseline is the same core without the STU. Both include a fix for an upstream bug in the load-hazard predictor, described below.

| Set (bare metal, memory latency 40) | Programs | Commit `f5bc3f5` | Now | Worst program now |
|---|---:|---:|---:|---:|
| Embench, short runs | 19 | 1.049x | **1.097x** | 0.905x (`tarfind`) |
| Embench, 4x the repetitions | 19 | 1.055x | **1.092x** | 0.906x (`tarfind`) |
| CoreMark, 15 iterations | 1 | 0.996x | **1.044x** | |
| TACLeBench kernel and sequential | 45 | 1.050x | **1.085x** | 0.948x (`cjpeg_wrbmp`) |
| PolyBench/C, `MINI` | 30 | 1.163x | **1.267x** | 0.983x (`trisolv`) |
| BEEBS, programs not in the sets above | 46 | not run | **1.019x** | 0.992x (`sglib-hashtable`) |
| `riscv-tests` benchmarks | 10 | 1.156x | 1.120x | 0.977x (`towers`) |
| Kernels in `tests/kernels.c` | 13 | 1.298x | 1.293x | 0.952x (`prefix`) |

How to read this table:

- **Embench has a `fence` in its repetition loop.** Embench repeats the same work many times, and the STU used to run different repetitions in parallel. That gave 1.148x and 1.235x, but it measured the benchmark harness, not the programs. The earlier README reported those numbers.
- **No set is unseen any more.** BEEBS was the last one. Measured once with the RTL frozen it gave **1.010x**, and that is the fairest estimate for programs the design has never met. It then exposed a defect with floating-point registers, whose fix raised it to 1.013x; the second look of the predictor took it to 1.019x. All other sets guided tuning. An ideal scheduler with the same rules reaches 1.114x on BEEBS: most of those programs have loops that are too short to split.
- **Six TACLeBench programs are not counted.** `anagram`, `audiobeam`, `rijndael_dec` and `rijndael_enc` also fail on the core without the STU. `ammunition` and `mpeg2` do not finish within the simulation limit.
- **`riscv-tests` went down** because new loops now have to prove themselves for longer. That removed the losses in short programs (`matrix1` went from 0.893x to 1.00x) and costs some gain in loops that run only once.
- **`tarfind` loses 9 %.** Stopping and restarting the head around an epoch makes NaxRiscv's hazard predictor learn waits that the program does not need. Three filters were tried; each one lost more elsewhere.

**Linux.** Linux 6.6.70 boots and runs with the STU on, with one or two CPUs online. When Linux leaves CPU 1 idle, the STU borrows it and gives it back when an interrupt arrives. While borrowed, the worker takes the privilege level, page table and FP state of the head core. Static `musl` programs, cycles of the timed region:

| Program | 1 CPU | 2 CPUs |
|---|---:|---:|
| coremark | 1.045x | 1.041x |
| depthconv | 1.488x | 1.489x |
| edn | 1.646x | 1.456x |
| huffbench | 0.967x | 0.988x |
| matmult-int | 1.597x | 1.569x |
| nettle-aes | 1.383x | 1.331x |
| qrduino | 1.247x | 1.208x |
| tarfind | 0.870x | 0.999x |
| wikisort | 1.019x | 1.005x |
| gemver | 1.137x | 1.152x |
| mvt | 1.067x | 1.097x |
| trmm | 1.054x | 1.086x |
| **Geometric mean** | **1.186x** | **1.186x** |

The table above was measured before the dynamic roles, with the programs on CPU 0. With two CPUs online, before and after them:

| Program | CPU 1, fixed roles | CPU 1, now | Linux chooses, fixed roles | Linux chooses, now |
|---|---:|---:|---:|---:|
| coremark | 1.000x | 1.062x | 1.064x | 1.060x |
| depthconv | 1.000x | 1.615x | 1.877x | 1.878x |
| edn | 0.959x | 1.402x | 1.574x | 1.580x |
| matmult-int | 1.000x | 1.327x | 1.345x | 1.333x |
| nettle-aes | 1.027x | 1.525x | 1.364x | 1.334x |
| qrduino | 1.000x | 1.225x | 1.249x | 1.235x |
| wikisort | 0.989x | 0.982x | 1.002x | 1.005x |
| gemver | 1.018x | 1.127x | 1.138x | 1.161x |
| **Geometric mean** | **0.999x** | **1.266x** | **1.301x** | **1.298x** |

- **Either CPU is accelerated now.** With fixed roles, a program on CPU 1 gained nothing. In the "Linux chooses" image the fixed roles already gained, which suggests that Linux kept the programs on CPU 0 in that run, so the two versions tie there.
- Each value comes from one run. Differences below about 12 % are noise: the unmodified core alone varies 8 % in `huffbench` and 12 % in `edn` from one image to another.
- With both cores busy running one program each (`coremark` and `depthconv`), `depthconv` took 11 % longer with the STU in two images and the same time in the CPU 1 image. `coremark` stayed within 3 %.
- Run the Linux images with `--hang=4000000`. The default limit of the simulator stops the run when CPU 0 sleeps.

**Upstream bug.** NaxRiscv's load-hazard predictor has both saturation checks inverted, so a stable store-to-load dependency flushes the pipeline about every second iteration. Report and fix: [docs/naxriscv-issue.md](docs/naxriscv-issue.md). It has not been sent yet. `tests/nax_hazard.py` measures the core before and after the fix, and the STU against both:

| Set | Programs | Core: fixed / original | STU / fixed core | STU + fix / original core |
|---|---:|---:|---:|---:|
| Embench (with `fence`) | 19 | 0.988x | 1.097x | 1.084x |
| CoreMark | 1 | 1.000x | 1.044x | 1.044x |
| TACLeBench | 45 | 1.010x | 1.085x | 1.096x |
| PolyBench/C `MINI` | 30 | 1.140x | 1.267x | 1.444x |
| `riscv-tests` benchmarks | 10 | 1.001x | 1.120x | 1.121x |
| Kernels in `tests/kernels.c` | 13 | 1.068x | 1.293x | 1.381x |

**Dependencies are bridged before they are squashed.**

| Dependence between the chunks | What the STU does |
|---|---|
| WAR, WAW in memory | Never squashes. The store buffer renames the data, and the stores drain in program order. |
| WAR, WAW in registers | Never squashes. Each core has its own registers and the join picks the last writer. |
| RAW in registers | Accumulators and constant steps are composed. True recurrences are not speculated. |
| RAW in memory | The first conflicts squash. The STU then learns how far behind the head the worker must run, and holds it there, so the load finds the value already written. `md5` went from 1.00x to 1.55x and `isqrt` from 1.00x to 1.26x. |

**Why single instructions are not sent to the other core.** A trace study (`tests/limite/`) schedules every instruction ideally on two cores. NaxRiscv fetches 2 instructions per cycle and has 2 ALUs, so the front end is the limit, not the ALUs:

| Ideal model, Embench and `riscv-tests` | 2 cycles between cores | 6 cycles | 12 cycles |
|---|---:|---:|---:|
| Send single instructions (ADD, MUL, ...) to the idle core | 1.03x | 1.02x | 1.01x |
| Same, with both front ends fused into one 4-wide core | 1.44x | 1.38x | 1.29x |

The second row needs a new core (shared fetch, rename and load/store queues). Whole iterations bring their own fetch, so independent ADDs and MULs reach the idle core inside a chunk.

What changed in the STU for this core:

- **Read-set:** 128 lines with one bit per byte, in SRAM (`stu_read_set.sv`), 4 ways. A full set counts every later head store to it as a conflict, so nothing is lost.
- **Distance control:** a loop with memory RAW gets a learned distance between the two cores instead of being given up.
- **Shared lines:** when both cores write the same cache lines, the head core drains the worker's stores after the commit. This avoids moving the line back and forth.
- **Saved FP registers:** `fs0` to `fs11`, saved and restored by a called function, no longer block a loop. The join compares their full value.
- **Store buffer data in SRAM** (`stu_l1_buffer.sv`).
- **Trip count prediction:** the iterations left are split between the two cores.
- **Predictor:** two-way table that keeps a profit balance per loop. A loop too short to pay for one epoch gives way to the loop around it.
- **Loop exit:** leaving the loop body by any branch ends the chunk, not only by the last branch.
- **Dynamic roles:** either hart can be the head. When the current head sleeps in `WFI` and the other hart is busy, the STU changes sides after 32 cycles. Before a former head is borrowed, its TLB and instruction cache are flushed once.
- **Second look:** before giving up a loop whose chunks do commit, the predictor measures its serial speed once more. The first sample is often taken with cold caches or right after start-up.
- **Pre-roll** (off by default, `PRE=1`): the worker runs the last 1 to 3 iterations of the head as a draft to rebuild registers carried between iterations. It takes `stencil` from 1.00x to about 1.6x, but no real program gains. In PolyBench it never starts: at `-O2` and `-O3`, only 8 of 182 loop entries with such registers can be rebuilt this way, because the others are true recurrences.

STU plus hooks add **9.9 %** to the pair of cores after synthesis (Nangate45, L1 included, L2 not included, SRAM area from a model). It was 8.8 % before the larger read-set and the distance control, and 9.7 % before the dynamic roles. The critical path of the core stays at 3.48 ns; the worst register-to-register path inside the STU blocks is 3.30 ns, not counting SRAM access. Paths that cross the role multiplexers between a core and the STU are not covered by this analysis. There is no placement for this core yet.

| Command | What it does |
|---|---|
| `integration/naxriscv/build.sh fetch`, `gen base`, `gen stu` | Clone the tested commit, apply the hooks, generate Verilog |
| `make nax`, `make nax-test`, `make nax-bench`, `make nax-area` | Build, correctness, performance, area |
| `tests/isa_nax/run.sh` | `riscv-tests` ISA suite with and without the hooks |
| `tests/build_nax.py --fence --out elf_f` | Embench with the `fence` |
| `tests/build_reserva.py`, `tests/build_polybench.py`, `tests/build_beebs.py` | CoreMark, TACLeBench, PolyBench and BEEBS |
| `tests/limite/limite.py [--lacos] <set>` | Ideal limits from Spike traces, per instruction or per loop |
| `tests/run_nax.py --dir <elf_f, elf_res, elf_pb, elf_bb>` | Performance of one set |
| `tests/run_nax.py --cfg hart1` | Same programs with `main` on hart 1, to test the dynamic roles |
| `tests/linux/build.py <name> [--cpus 1 or 2] [--pin MASK] <programs>` | Linux image: firmware, kernel, device tree and benchmarks. `--pin` is a CPU mask (2 = CPU 1); 0 lets Linux choose |

Implementation choices for the open decisions: K is chosen per loop (about 1024 instructions per chunk), registers are copied back to the head core, and the LCT trains for 2 iterations.

Not done or different from the text above:

- A STU only borrows the neighbour in its own pair. Idle cores elsewhere in the cluster are not used.
- The roles follow the load, not the chunk: they change when the other hart is the busy one, not at every commit. Changing at every chunk was modelled with the real resources (`par35real` and `roda35real` in `tests/limite/`): +0.6 % on Embench and `riscv-tests`, -0.7 % on TACLeBench, -1 % on BEEBS, +2.9 % on PolyBench. It was not built.
- On NaxRiscv only stores from the head core are checked against the read-set, so clusters of more than two harts are not covered there.
- **L1 (Warm)** is implemented but off by default. The clusters have no shared cache to warm.
- **`min`/`max` reductions** are implemented in the STU but untested.
- **Overflow** ends the chunk early; the instructions already completed can still commit. If the store buffer cannot hold the writes at all, the chunk is squashed.
- Loads from mispredicted paths stay in the read-set. This is safe, but it can cause extra squashes.
- `minstret` on the head core does not count instructions committed by the speculative core.
- The prefetcher comparison and the share of time that only composition makes eligible are still to be measured.

## License

See [LICENSE](LICENSE).