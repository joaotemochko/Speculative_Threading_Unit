# Load hazard predictor: inverted saturation checks make a stable hazard trap again every other time

**Commit:** `9f452d5` (current `main`) · **File:** `src/main/scala/naxriscv/lsu2/Lsu2Plugin.scala`, lines 1346–1359

## What happens

When a load completes, its hazard predictor entry is written back with an updated score. Both saturation conditions look inverted:

```scala
val hazardAdd = U(0, hazardPredictionScoreWidth bits)
when(niceHazard && LOAD_HAZARD_PRED_SCORE.andR){      // +1 only when the score is already at its maximum
  hazardAdd := 1
}
when(!niceHazard && !LOAD_HAZARD_PRED_SCORE.orR){     // -1 only when the score is already 0
  hazardAdd := hazardAdd.maxValue
}
...
hz.write.data.score := LOAD_HAZARD_PRED_SCORE + hazardAdd
```

A new entry starts at the maximum score (`score.setAll()`, 7 with the default 3 bits), and 0 means "not valid". So:

- **Correct prediction (`niceHazard`):** the score goes from 7 to 0. The entry is lost, the next instance of the same load runs ahead of the store again, takes a `STORE_TO_LOAD_HAZARD` reschedule, and the entry is created again at 7. A loop with a stable store-to-load dependency pays a pipeline flush about every second iteration.
- **Useless prediction (`!niceHazard`):** the score stays at 7. The load keeps waiting for a store that no longer conflicts, and the entry never decays.

This affects performance only. Architectural results are the same.

## Suggested fix

```diff
-                when(niceHazard && LOAD_HAZARD_PRED_SCORE.andR){
+                when(niceHazard && !LOAD_HAZARD_PRED_SCORE.andR){
                   hazardAdd := 1
                 }
-                when(!niceHazard && !LOAD_HAZARD_PRED_SCORE.orR){
+                when(!niceHazard && LOAD_HAZARD_PRED_SCORE.orR){
                   hazardAdd := hazardAdd.maxValue
                 }
```

## Measured effect

| Set | Programs | Speedup (geometric mean) |
|---|---:|---:|
| Embench (with `fence`) | 19 | 0.988x |
| CoreMark | 1 | 1.000x |
| TACLeBench | 45 | 1.010x |
| PolyBench/C `MINI` | 30 | 1.140x |
| `riscv-tests` benchmarks | 10 | 1.001x |

Largest changes:

| Program | Speedup |
|---|---:|
| PolyBench `syrk` | 2.35x |
| PolyBench `gemm` | 2.40x |
| own kernel `histogram` | 2.13x |
| PolyBench `trisolv` | 1.38x |
| PolyBench `trmm` | 1.37x |
| PolyBench `2mm` | 1.27x |
| PolyBench `lu` | 1.22x |
| TACLeBench `countnegative` | 1.18x |
| Embench `crc32` | 0.82x |

`crc32` gets slower. It calls `rand()`, which stores a seed and loads it back in the next call. I have not traced it in detail; my guess is that waiting for the store costs more there than an occasional flush. It is the main reason the Embench mean is slightly below 1.

Setup: `SocDemo` with 2 harts (hart 1 idle in `WFI`), RV64GC, L2 enabled, 40-cycle memory, Verilator, GCC 15.2 `-O2 -mstrict-align`. Speedup is cycles before / cycles after, over the benchmark's timed region. The sequence of committed PCs and the final memory are identical in both builds.

A minimal way to see it is any loop that increments a memory location whose address repeats, such as a histogram:

```c
for (int i = 0; i < n; i++) hist[data[i] & 15]++;
```
