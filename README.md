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

The two performance tables above were measured with commit `e352d53`. The current predictor passes the same correctness tests on both cores, but at latency 10 it gives 1.213x on Supernova and 1.243x on Nebula. It was tuned on NaxRiscv, and those numbers were left as they are.

**NaxRiscv** ([SpinalHDL/NaxRiscv](https://github.com/SpinalHDL/NaxRiscv), RV64GC, out of order, Linux-capable; Linux itself was not run). Two harts with coherent write-back L1D and a shared L2. The hooks are in `integration/naxriscv/`. The baseline is the same core without the STU. Both include a fix for an upstream bug in the load-hazard predictor, whose score wrapped from 7 to 0.

| Set (memory latency 40) | Programs | Gain | Worst program |
|---|---:|---:|---:|
| Embench, short runs | 19 | 1.148x | 0.990x |
| Embench, 4x the repetitions | 19 | 1.235x | 0.994x |
| Kernels in `tests/kernels.c` | 13 | 1.298x | 0.932x (`histogram`) |
| `riscv-tests` benchmarks | 10 | 1.156x | 0.997x |
| **Held out:** CoreMark | 1 | 0.999x | |
| **Held out:** TACLeBench kernel and sequential | 45 | 1.050x | 0.893x (`matrix1`, 7302 cycles) |

The held-out set was run once, after the RTL was frozen. Six more TACLeBench programs are not counted: four trap on the unmodified core too, and two exceed the simulation time limit.

What changed in the STU for this core:

- **Read-set per word:** one 16-bit mask per line. The store buffer already knows which bytes the worker wrote, so the tracker no longer keeps a write mask.
- **Store buffer data in SRAM** (`stu_l1_buffer.sv`).
- **Trip count prediction:** the iterations left are split between the two cores.
- **Predictor:** two-way table that keeps a profit balance per loop.
- **Pre-roll:** when the compiler keeps values from earlier iterations in registers, the worker first runs the last 1 to 3 iterations of the head as a draft, and the rebuilt registers are checked against the head at the join. `stencil` goes from 1.00x to 1.65x. No Embench program has this pattern in a hot loop.

STU plus hooks add **8.5 %** to the pair of cores after synthesis (Nangate45, L1 included, L2 not included, SRAM area from a model). There is no placement for this core yet.

| Command | What it does |
|---|---|
| `integration/naxriscv/build.sh fetch`, `gen base`, `gen stu` | Clone the tested commit, apply the hooks, generate Verilog |
| `make nax`, `make nax-test`, `make nax-bench`, `make nax-area` | Build, correctness, performance, area |
| `tests/isa_nax/run.sh` | `riscv-tests` ISA suite with and without the hooks |
| `tests/build_reserva.py`, `tests/run_nax.py --dir elf_res` | Held-out set |

Implementation choices for the open decisions: K is chosen per loop (about 1024 instructions per chunk), registers are copied back to the head core, and the LCT trains for 2 iterations.

Not done or different from the text above:

- A STU only borrows the neighbour in its own pair. Idle cores elsewhere in the cluster are not used.
- On NaxRiscv only stores from the head core are checked against the read-set, so clusters of more than two harts are not covered there.
- **L1 (Warm)** is implemented but off by default. The clusters have no shared cache to warm.
- **`min`/`max` reductions** are implemented in the STU but untested.
- **Overflow** ends the chunk early; the instructions already completed can still commit. If the store buffer cannot hold the writes at all, the chunk is squashed.
- Loads from mispredicted paths stay in the read-set. This is safe, but it can cause extra squashes.
- `minstret` on the head core does not count instructions committed by the speculative core.
- The prefetcher comparison and the trace-based coverage study are still to be done.

## License

See [LICENSE](LICENSE).