# Design-space exploration of Transformation block

**SystemVerilog RTL · Synopsys VCS / Design Compiler · Verilator · ASAP7 7 nm PDK**

## Overview

This repository contains the **Transformation block** of a hardware accelerator for one GCN layer followed by node classification on a 6-node graph:

```
Output (6×3) = Adjacency (6×6) × Feature (6×96) × Weight (96×3)  →  argmax per row
```

| Stage | Block | Operation |
|---|---|---|
| 1 | **Transformation** (this repo) | `FM × WM`: 18 dot products, each 96 elements long (5-bit × 5-bit operands) |
| 2 | Combination | `ADJ × (FM × WM)`: streamed from a 6-edge COO edge list |
| 3 | Argmax | index of the largest of the 3 class scores for each node |

The base design was built for the **VLSI design course's** GCN lab (behavioral RTL → synthesis → APR → DRC/LVS). The lab fixes the module interface (a 96-element × 5-bit memory read bus, one read per cycle) and the memory map (weight columns at 0x000, feature rows at 0x200). The ultimate goal is **minimum power with total GCN latency under 100 ns**.

**The main contribution beyond the coursework is a design-space exploration of the Transformation block.** I undertook this exploration on my own initiative; it was not required by the lab. Nine micro-architectures of the 96-element dot-product engine were implemented and verified, and compared through synthesis-based PPA and critical-path analysis (see [Design-space exploration](#design-space-exploration)). This repository holds those nine variants, a self-checking testbench, VCS / Verilator simulation flows and a Design Compiler synthesis flow.

## Transformation block interface

```
                           data_in[96] (5-bit)
                                    │
                                    ▼
                        ┌───────────────────────┐
     start ────────────►│  Transformation Block │──► done
                        │  (variant 0–8)        │
   row_sel ────────────►│  fw_mem [6][3]        │──► row_val[3] (17-bit)
                        └───────────┬───────────┘
                                    │ addr / read_en
                                    ▼
                          feature / weight memory
```

| Port | Dir | Width | Meaning |
|---|---|---|---|
| `clk`, `reset` | in | 1 | clock, asynchronous active-high reset |
| `start` | in | 1 | start the transformation (sampled in the idle state) |
| `addr` | out | 13 | memory read address (weight column or feature row) |
| `read_en` | out | 1 | memory read enable |
| `data_in` | in | 96 × 5 | memory read data: one weight column or feature row |
| `row_sel` | in | 3 | `fw_mem` row to read |
| `row_val` | out | 3 × 17 | the 3 results of row `row_sel` |
| `done` | out | 1 | all 18 results are in `fw_mem`; stays high until reset |

- **Memory map:** weight columns at `0x000–0x0FF`, feature rows at `0x200–0x2FF`. Each read returns a full 96-element vector on the shared bus.
- **Weight-stationary:** each weight column is loaded once and reused for all 6 feature rows; results go into a 6×3 register file, `fw_mem`.
- **Result port:** `fw_mem` is read one row at a time through `row_sel` → `row_val`. In the full GCN this port is driven by the Combination block.
- **Same ports for every variant:** all nine modules have the same parameter list and ports, so one testbench (or one GCN top level) can select any of them.
- **Bit width:** `DOT_PROD_WIDTH = clog2(96 × 31 × 31 + 1) = 17`.

## Directory layout

```
./
├── README.md
├── hdl/
│   ├── Transformation_Block_v0_Parallel.sv        v0  96 parallel multipliers (baseline)
│   ├── Transformation_Block_v1_ParallelEn.sv      v1  v0 + load enable on dp_reg (clock-gating study) [not public]
│   ├── Transformation_Block_v2_FoldMux.sv         v2  fold 8, runtime-indexed operand MUX
│   ├── Transformation_Block_v3_FoldSR.sv          v3  fold 8, shift registers + weight backup [not public]
│   ├── Transformation_Block_v4_FoldCircSR.sv      v4  fold 8, circular weight shift register
│   ├── Transformation_Block_v5_Fold32_8.sv        v5  fold 32, 2-stage pipe (32→8 | 8→1+acc) [not public]
│   ├── Transformation_Block_v6_Fold32_4.sv        v6  fold 32, 2-stage pipe (32→4 | 4→1+acc)
│   ├── Transformation_Block_v7_Fold32_Overlap.sv  v7  fold 32 (v6's cut), overlapped dot products [not public]
│   └── Transformation_Block_v8_ParallelStream.sv  v8  back to v0's datapath, 1 cycle per dot product
├── hvl/
│   └── tb_transformation.sv                       self-checking testbench, stimulus generated in the TB
├── sim/
│   ├── common/                                    filelists shared by both simulators
│   │   ├── rtl.f                                  the nine RTL variants
│   │   └── tb.f                                   testbench
│   ├── vcs/                                       VCS + Verdi flow   (Makefile, env_vcs.cshrc)
│   └── verilator/                                 Verilator + Surfer (Makefile, env_verilator.sh)
└── syn/                                           Design Compiler synthesis (ASAP7)
    ├── Makefile                                   make syn V=<n> CLK=<ps> [CG=1] / make all / make summary
    ├── dc_syn.tcl                                 DC script, variant picked by $VARIANT
    ├── syn_summary.py                             timing / area / power / energy table across runs
    ├── summary.md                                 make summary of the runs in Results
    └── runs/                                      one directory per run: v<N>_<CLK>[_cg]/
        └── v0_850/ v1_850/ v1_850_cg/ v2_950/     tightest clock each variant meets,
            v3_480/ v4_470/ v5_650/ v6_600/        _cg = with clock gating
            v7_600/ v7_600_cg/ v8_950/ v8_950_cg/  (reports only, see .gitignore)
```

## Design-space exploration

The variants are numbered in the order of the exploration: **v0** is the fully parallel baseline, **v1** adds a load enable and leads to clock gating, **v2–v7** fold the dot product onto fewer multipliers step by step, and **v8** goes back to the parallel datapath once the folded designs turn out not to beat it.

Cycle counts in this section are measured by `tb_transformation`: rising clock edges from the first edge with `start = 1` until `done`. (The cycle counts in the RTL file headers also count the 2 reset cycles, so they are 2 higher.)

| Ver. | Multipliers | Operand delivery | Pipeline | Transformation cycles |
|---|---:|---|---|---:|
| v0 | 96 | memory bus + weight scratch pad | none (1-shot) | 43 |
| v1 | 96 | v0 + load enable on `dp_reg` | none (1-shot) | 43 |
| v2 | 8 | runtime-indexed 96:1 MUX | 4 stages | 331 |
| v3 | 8 | shift registers + `weig_backup` | 4 stages | 331 |
| v4 | 8 | shift registers, circular weight ring | 4 stages | 331 |
| v5 | 32 | v4 + 32→8 \| 8→1 split | 2 stages | 133 |
| v6 | 32 | v4 + 32→4 \| 4→1 split | 2 stages | 133 |
| v7 | 32 | v6 + overlapped schedule | 2 stages | 61 |
| v8 | 96 | v0, result written straight into `fw_mem` | none (1-shot) | **23** |

### v0: fully parallel baseline

All 96 products and their sum are computed in one combinational cloud. DC maps it to a carry-save (Wallace-tree) `DP_OP`. Control is simple: each dot product takes 2 cycles (`READ_FEATURE` registers the dot product in `dp_reg`, then `INC_FEATURE_CNT` writes it to `fw_mem`). `dp_reg` has no load enable and loads every cycle; that is correct because it is only read in `INC_FEATURE_CNT`, one cycle after the wanted product was loaded.

**Issue:** the whole 96-product sum is one combinational path from the operands (the `data_in` bus and `scratch_reg`) to `dp_reg`, so v0 cannot run faster than about **850 ps** (835.98 ps arrival, 0.25 ps slack).

### v1: load enable on `dp_reg`, and clock gating

Because `dp_reg` has no enable, v0 also loads it in cycles whose product is never used: when the bus carries a weight column, or the held feature row in `INC_FEATURE_CNT`. v1 adds `fsm_accum_en`, so `dp_reg` loads only in `READ_FEATURE`. This is the only difference from v0, and it covers just 17 flip-flops, so on its own it changes little.

It points to a bigger lever, though: **a register with a load enable can be clock gated.** Most flip-flops in this block hold still most of the time. The scratch pad (480 FFs) is loaded only 3 times, and each `fw_mem` entry (306 FFs in total) is written once. Without clock gating, DC turns every enable into a feedback MUX, and those flip-flops still see every clock edge. With `CG=1` (`compile_ultra -gate_clock`), DC replaces the enables with clock-gating cells. v1 is therefore synthesized both ways.

Not every enable can be removed the way v0 removes `dp_reg`'s: the scratch pad, `fw_mem` and the counters must hold their values for many cycles, so their enables are part of the function. `dp_reg` is the exception because it is read exactly once, one cycle after it is loaded.

All at 850 ps:

| Metric | v0 | v1, `CG=0` | v1, `CG=1` |
|---|---:|---:|---:|
| Clock-gated registers | – | – | 811 of 811 |
| Combinational area | 12,740 | 12,764 | **10,998** |
| Sequential area | 4,919 | 4,919 | 5,011 |
| Total cell area | 17,659 | 17,683 | **16,009** |
| Total power | 1.120 mW | 1.116 mW | **0.323 mW** |
| Energy per inference | 40.9 pJ | 40.8 pJ | **11.8 pJ** |

- **The enable alone changes almost nothing:** v0 and v1 differ by 24 in area and 0.4 % in power.
- **Clock gating cuts power by 71 %** at the same clock: the gated flip-flops no longer see every clock edge.
- **It also makes the design smaller.** Without clock gating, every flip-flop that can hold its value needs a 2:1 feedback MUX (`D = en ? new : Q`): here all 811 of them (scratch pad, `fw_mem`, `dp_reg`, counters, and the state register, whose "stay" condition DC also recognizes). With clock gating those MUXes are gone; instead one clock-gating cell (ICG) turns off the clock of every flip-flop that shares an enable, and DC needs only 22 of them for all 811 flip-flops. Combinational area drops by 1,767 (the MUXes), sequential area grows by 92 (the ICGs contain a latch): 9.5 % less area in total. Timing is unchanged (836.21 ps, met).
- **Why one MUX per flip-flop but one ICG per enable:** a feedback MUX sits on the *data* path and chooses between that flip-flop's own new value and its own `Q` (`scratch[k] ← en ? data_in[k] : scratch[k]`), so every bit needs its own; only the select wire `en` is shared. An ICG sits on the *clock* path, and all flip-flops with the same enable receive the same clock, so gating it once covers all of them. The 22 ICGs roughly match the distinct enable conditions (scratch pad, each `fw_mem` entry, `dp_reg`, counters), split further where one would drive too many flip-flops. DC only does this with `-gate_clock` because gating the clock is harder than gating data: the ICG adds clock skew that clock-tree synthesis has to balance, and the enable must not glitch while the clock is high, which is what the latch inside the ICG ensures.
- **Caveat:** the power comes from DC's default switching activity, which does not know that the scratch pad is loaded only 3 times or that each `fw_mem` entry is written once. Switching activity from simulation (SAIF) would confirm the size of the saving.
- **Hold fix:** without the enable MUX, `data_in` is wired straight to the scratch-pad flip-flops. With the lab's input delay (0.1 ps, effectively 0) that failed hold by 5.5 ps on all 480 of them. `dc_syn.tcl` therefore sets a 30 ps minimum input delay for every run (data comes from the memory's output register, clk-to-Q ≈ 35 ps); it affects only hold checks.
- The same experiment on the folded v7 and on v8 is in [Results](#results): clock gating saves 64 % and 68 % there.

### v2: Fold 8 with a runtime-indexed MUX

Only 8 multipliers are used per cycle (12 folds), followed by a pipelined adder tree: `S0 MUL | S1 8→4 | S2 4→2 | S3 2→1 | S4 ACC`. Each dot product takes 12 feed + 4 drain cycles. A `valid_sr` register tracks which pipeline stage holds valid data.

```systemverilog
idx = cnt_fold * FOLD_FACTOR + gi;               // runtime value
s0_prod[gi] = data_in[idx] * scratch[idx];
```

**Problem:** because `idx` is only known at runtime, synthesis builds a **96-to-1 MUX in front of every multiplier input** (8 lanes × 2 operands). The select lines have high fan-out, and the critical path moves to MUX → multiplier. Synthesis shows it clearly: the three worst paths all start at the fold counter `cnt_fold_reg` (the MUX select), and on the worst one the first ~548 ps of 926.52 ps (about 60 %) are select buffering and MUX logic before the multiply-add even starts. v2 closes only at **950 ps**, slower than v0 with 8 instead of 96 multipliers. It is still the smallest design (10,688 area, −40 % vs. v1).

### v3: Shift registers remove the MUX

The full weight column is loaded into `weig_sr` and the full feature row into `feat_sr`. Each feed cycle shifts both forward by 8 positions, and the multipliers always read the heads: `s0_prod[gi] = feat_sr[gi] * weig_sr[gi]`. The indices are elaboration-time constants, so the multiplier inputs are direct wires, **with no MUX at all**.

**Bug found and fixed here.** After `INC_FEATURE_CNT` the FSM goes back to `READ_FEATURE`, not `READ_WEIGHT`. The first version shifted zeros into `weig_sr`, so after the first dot product the weight register was empty, and **every later feature row in a weight column evaluated to 0**. The fix adds `weig_backup`, an unshifted copy of the column that is reloaded into `weig_sr` in every `READ_FEATURE`. It costs 96 × 5 = **480 flip-flops**.

### v4: Circular weight shift register

The tail of `weig_sr` wraps around to its head instead of filling with zeros. After 96 / 8 = 12 shifts the ring is back in its original order, and it holds still while the pipeline drains. The next dot product therefore starts with the correct weights, **with no backup register and no reload logic**, which removes the 480 FFs. This requires `FOLD_FACTOR` to divide `FEATURE_COLS`.

**New critical path:** `cur_state_reg → FSM decode → weig_sr/feat_sr enables`. These enables fan out to 2 × 96 × 5 = 960 flip-flops through about 11 logic levels. Once the arithmetic path got shorter, **the control path became the bottleneck.** Synthesis confirms it, and shows that the datapath is almost as long, so the two take turns as DC is pushed harder:

| Clock | Control path (`cur_state → feat_sr / weig_sr`) | Datapath (`weig_sr → s1_sum`, accumulator) | Critical |
|---|---:|---:|---|
| 1000 ps | 508.13 ps | 474.04 ps | control |
| 520 ps | 417.10 ps | 458.83 ps | datapath |
| **470 ps** | **447.98 ps** | **451.62 ps** | datapath, only 3.6 ps longer |

The 1000 ps and 520 ps runs were exploratory and are not kept in `syn/runs/`. Removing the backup saves 2,911 sequential area vs. v3 (8,382 vs. 11,294).

### v5 / v6: Fold 32 with a rebalanced 2-stage pipeline

`FOLD_FACTOR` 8 → 32, `FOLD_STEPS` 12 → 3, pipeline depth 4 → 2. The adder tree is cut so the two stages have similar delay:

| Version | Stage 0 (registered) | Stage 1 (registered) |
|---|---|---|
| v5 | 32 MUL + groups of 4 → **8** partial sums | 8 → 1 + accumulate |
| v6 | 32 MUL + groups of 8 → **4** partial sums | 4 → 1 + accumulate |

The weight ring still works: 32 × 3 = 96, so it completes one full rotation in 3 shifts.

In synthesis the two cuts end up limited by different stages (worst path into each stage's registers):

| Version (clock) | Stage 0 (`→ s0_sum`) | Stage 1 (`→ s1_acc`) | Critical |
|---|---:|---:|---|
| v5 (650 ps) | 553.89 ps | **621.28 ps** | stage 1: 8 → 1 sum + accumulate |
| v6 (600 ps) | **573.73 ps** | 538.90 ps | stage 0: 32 multipliers + 32 → 4 |

Moving more of the adder tree into stage 0 (v6) adds ~20 ps there but removes ~82 ps from stage 1, so the longest stage drops from 621 to 574 ps: v6 is the better-balanced cut and closes at 600 ps instead of 650 ps. v7 uses this cut.

### v7: Overlapped fold-32

v5 / v6 need 133 cycles because each dot product costs 1 read + 3 feed + 2 drain + 1 write = 7 cycles, and only 3 of them use the multipliers. v7 keeps v6's arithmetic (32 → 4 | 4 → 1 + accumulate) and changes the schedule:

- **The next feature row is loaded during the last fold.** The last fold reads the shift-register heads, and the new row is written at the same clock edge, so there is no `READ_FEATURE` bubble.
- **At a column boundary**, the next weight column is loaded into the ring during the last fold instead (the ring would only rotate back to its start anyway). One feature-load cycle follows.
- **Draining overlaps the next dot product.** Each pipeline entry carries tags (`first`, `last`, row, column). The accumulator restarts on `first`, and `fw_mem` is written on `last`.
- **Moore-style control.** The state register *is* the current operation, so every datapath strobe is a decode of the state alone, and the memory address and read enable are registered. This keeps the 960-FF shift-register enables off the deep FSM-decode path that limited v4–v6.

Result: **3 cycles per dot product, 61 Transformation cycles** (vs. 133 for v5 / v6 and 43 for v0).

**Which pipeline cut?** v7 was first built on v5's cut (32 → 8 | 8 → 1), because the early 16-bit results pointed at stage 0 as the slow stage. That version closed at 650 ps, and its critical path ran through stage 1: the accumulate plus the `fw_mem` write, with the control path as long. After v5 / v6 showed that v6's cut balances better, v7 was rebuilt on it (only the stage-0 grouping changes):

| Worst path into … | `s0_sum` (stage 0) | `s1_acc` (stage 1) | `fw_mem` | control (`op → feat_sr`) | Clock |
|---|---:|---:|---:|---:|---:|
| v7 on v5's cut | 567.55 ps | **633.69 ps** | **633.91 ps** | 633.43 ps | 650 ps |
| **v7 on v6's cut** | **583.16 ps** | 559.40 ps | 568.35 ps | 572.93 ps | **600 ps** |

Stage 1 and the `fw_mem` write lose 65–75 ps, stage 0 gains 16 ps, and all four paths now lie within 25 ps of each other. v7 closes at 600 ps instead of 650 ps: −7.6 % latency (39.6 → 36.6 ns), −2.4 % area (four fewer stage-0 registers) and −5 % energy (−9 % with clock gating). The first version is not kept in `hdl/`.

Even so, v7 only **matches** v0 / v1 on latency (36.6 vs. 36.5 ns), at 2.3× their energy, which leads to v8.

### v8: back to the parallel datapath, one cycle per dot product

Even the best folded design, v7, only matches v0 / v1 on latency (36.6 vs. 36.5 ns) and uses 2.3× the energy (2.8× with clock gating on both; see [Results](#results)): with this interface, folding does not pay off. So the last step goes back to the parallel datapath and applies v7's lesson to it, removing idle cycles from the schedule. v0 and v1 spend 2 cycles per dot product, and the second one only moves `dp_reg` into `fw_mem`. v8 writes `dp_comb` straight into `fw_mem` in the cycle the feature row is on the bus, and advances the weight counter in the same cycle as the last row of a column. `dp_reg` and both counter-increment states are gone; the FSM is `IDLE → READ_WEIGHT → READ_FEATURE × 6 → … → DONE`.

Result: **23 Transformation cycles** (v0: 43). The block needs 3 weight reads + 18 feature reads = 21 bus reads, and the interface allows one read per cycle, so no variant can get much below this: **v8 is at the bus bound.**

**Risks, confirmed by synthesis:**
- **Longer critical path.** The adder-tree path now ends in `fw_mem` instead of `dp_reg`: 934.60 ps vs. 836.47 ps for v1 (+98 ps), so v8 closes at **950 ps** instead of 850 ps.
- **High fan-out.** Each `dp_comb` bit now drives the write logic of all 18 `fw_mem` entries instead of one `dp_reg` flip-flop. In an exploratory run at 1 ns (`make syn V=8 CLK=1000`, not kept in `syn/runs/`), the critical path ended in a minimum-size inverter driving 13 loads (46 ps on its own), and the logic after the adder tree took ~126 ps vs. ~37 ps in v1.
- **Write-enable decode.** The `fw_mem` write enable is a decode of both counters (in parallel with the data path).
- **Zero-latency memory.** Like v0 / v1, v8 uses the memory data in the same cycle as the address.

**Net result:** the clock is 12 % slower, but the cycle count is 47 % lower, so the Transformation takes **21.9 ns vs. 36.5 ns** (−40 %) and **22.5 pJ vs. 40.8 pJ** (−45 %), at 1 % less area. With clock gating (`CG=1`), v8 drops to **7.1 pJ** (−68 %) and 15,876 area.

### Results

Synthesis: DC, ASAP7 RVT TT, Transformation block alone, 17-bit RTL, constraints of the lab DC script (`syn/`), reports in `syn/runs/`.

At the lab's 1 ns constraint, DC stops optimizing once timing is met: in exploratory 1 ns runs (`make all CLK=1000`, not kept in `syn/runs/`), v5 and the first version of v7 reported 723 ps and 814 ps with 264 ps and 173 ps of slack, built with slow ripple-carry adders. So each variant was re-synthesized at the **tightest clock that still meets timing** (slack ≤ 17 ps, no setup or hold violations), and the variants are compared there (`make summary RUNS="…"`, `syn/summary.md`):

| Metric | v0 | v1 | v1 CG | v2 | v3 | v4 | v5 | v6 | v7 | v7 CG | v8 | **v8 CG** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Clock (ps) | 850 | 850 | 850 | 950 | 480 | 470 | 650 | 600 | 600 | 600 | 950 | 950 |
| Critical-path arrival (ps) | 835.98 | 836.47 | 836.21 | 926.52 | 457.73 | 451.54 | 621.28 | 573.72 | 583.16 | 580.63 | 934.60 | 933.33 |
| Slack (ps) | 0.25 | 0.21 | 0.02 | 10.28 | 9.97 | 5.32 | 16.61 | 12.43 | 6.31 | 6.05 | 2.21 | 0.01 |
| Combinational area | 12,740 | 12,764 | 10,998 | **5,217** | 7,317 | 5,654 | 8,445 | 8,228 | 8,239 | 5,456 | 12,681 | 10,982 |
| Sequential area | 4,919 | 4,919 | 5,011 | 5,471 | 11,294 | 8,382 | 8,443 | 8,176 | 8,243 | 8,346 | **4,810** | 4,894 |
| Total cell area | 17,659 | 17,683 | 16,009 | **10,688** | 18,611 | 14,036 | 16,888 | 16,404 | 16,482 | 13,802 | 17,490 | 15,876 |
| Total power (mW, at that clock) | 1.120 | 1.116 | 0.323 | 0.954 | 3.742 | 2.903 | 2.213 | 2.281 | 2.524 | 0.906 | 1.030 | 0.325 |
| Transformation cycles | 43 | 43 | 43 | 331 | 331 | 331 | 133 | 133 | 61 | 61 | **23** | **23** |
| Transformation latency (ns) | 36.5 | 36.5 | 36.5 | 314.4 | 158.9 | 155.6 | 86.5 | 79.8 | 36.6 | 36.6 | **21.9** | **21.9** |
| Energy per inference (pJ) | 40.9 | 40.8 | 11.8 | 299.9 | 594.5 | 451.7 | 191.3 | 182.0 | 92.4 | 33.1 | 22.5 | **7.1** |

Critical paths at the tightest clock:

| Variant | Critical path | Limited by |
|---|---|---|
| v0 / v1 | `data_in → dp_reg` | 96-product adder tree |
| v2 | `cnt_fold_reg → s1_tree_reg` | 96:1 operand MUX select |
| v3 | `s4_acc_reg → s4_acc_reg` | accumulator |
| v4 | `weig_sr_reg → s1_sum_reg` | adder tree; FSM decode → shift-register enables only 3.6 ps shorter |
| v5 | `s1_acc_reg → s1_acc_reg` | stage 1: 8 → 1 + accumulate |
| v6 | `weig_sr_reg → s0_sum_reg` | stage 0: 32 multipliers + 32 → 4 |
| v7 | `weig_sr_reg → s0_sum_reg` | stage 0, with stage 1, the `fw_mem` write and the control path within 25 ps |
| v8 | `data_in → fw_mem` | adder tree + 18-way write fan-out |

Energy = total power at that clock × Transformation latency, with DC's default switching activity. Power scales with the clock, so the energy per inference hardly depends on it (v1: 41.2 pJ in an exploratory 1000 ps run, 40.8 pJ at 850 ps). All runs use the lab constraints plus a 30 ps minimum input delay, which only affects hold (see [v1](#v1-load-enable-on-dp_reg-and-clock-gating)). The critical paths of v0, v1 and v8 start at the `data_in` input port: the same multiply-add path as from `scratch_reg`. The earlier numbers on the 16-bit RTL (895.55 ps for the parallel design, 611.41 ps for v5 at 1 ns) are superseded by this table.

Cycle counts from RTL simulation, counted from time 0 including 2 reset cycles:

| Version | Transformation | Total GCN | Latency estimate |
|---|---:|---:|---|
| v0 / v1 | 45 | 83 | ~70.6 ns at 850 ps meets 100 ns |
| v2 | 333 | 371 | ~352 ns at 950 ps misses 100 ns |
| v3 / v4 | 333 | 371 | ~178 / ~174 ns at 480 / 470 ps misses 100 ns |
| v5 / v6 | 135 | 173 | ~112 / ~104 ns at 650 / 600 ps misses 100 ns |
| v7 | 63 | 101 | ~60.6 ns at 600 ps meets 100 ns |
| **v8** | **25** | **63** | **~59.9 ns at 950 ps** meets 100 ns |

The GCN estimates assume Combination and Argmax also meet the Transformation block's clock; those blocks are not in this repository and have not been synthesized at these clocks. v8 needs them at 950 ps, v7 at 600 ps.

### Conclusions

1. **Folding shortens the clock period, but not enough.** It goes from 850 ps (v0 / v1) to 600–650 ps (fold 32) and 470–480 ps (fold 8 with shift registers). But fold 8 needs 7.7× the cycles for a 1.8× faster clock, and fold 32 needs 3.1× the cycles for a 1.3–1.4× faster clock, so every stop-and-go folded design is slower than v0, and v2–v6 miss the 100 ns GCN target. Only v7, with the overlapped schedule, catches up with v0 / v1.
2. **Folding saves logic but not area, and costs energy.** v2 is the smallest design (−40 % vs. v1), but the shift-register versions spend the saved multiplier area on flip-flops (v3 is the largest), and the folded designs use 2.3× (v7) to 14.6× (v3) the energy of v1.
3. **Root cause: wide I/O feeding a narrow datapath.** The fixed interface delivers all 96 operands in one cycle, which already suits the fully parallel engine. A folded engine has to store and recirculate them, which adds storage, data movement and control fan-out.
4. **Optimizing the datapath exposes the next bottleneck.** The runtime MUX limits v2 through its select lines; after it is removed, v4 is limited by FSM decode → shift-register enables; with registered, state-decoded control (v7) the limit moves back to the arithmetic, and once the pipeline cut is rebalanced, stage 0, stage 1, the `fw_mem` write and the control path are all within 25 ps of each other.
5. **Scheduling matters as much as the datapath.** v7 meets the same 600 ps as v6 and, at about the same area, cuts the Transformation latency by 54 % (79.8 → 36.6 ns) and the energy by 49 % (182.0 → 92.4 pJ). v8 applies the same idea to the parallel design: removing the idle second cycle costs 12 % in clock period (high fan-out into `fw_mem`) but cuts the latency by 40 % and the energy by 45 %.
6. **Clock gating is the largest single power saving, and it favors the parallel designs.** The `dp_reg` enable alone (v0 → v1) changes almost nothing, but it shows that the block's registers are idle most of the time. With `CG=1`, power drops by 71 % (v1), 68 % (v8) and 64 % (v7) at the same clock, with 9–16 % less area because a few clock-gating cells replace one enable MUX per flip-flop (v7, with 1,356 gated flip-flops, saves the most). v7 saves the least power because its shift registers move on every feed cycle, so less of the time is idle: with clock gating on both, v7 uses 2.8× the energy of v1 (2.3× without). This rests on DC's default switching activity and should be confirmed with simulation activity (SAIF).
7. **Current choice: v8 with clock gating.** It has the shortest Transformation latency (21.9 ns) and the lowest energy (7.1 pJ: 5.7× less than v1, and 1.7× and 4.7× less than v1 and v7 with clock gating); only v2, v4 and v7 with clock gating are smaller (15,876 area vs. 10,688, 14,036 and 13,802), and they are 1.7–14× slower. End to end the estimate is close: ~59.9 ns for v8 vs. ~60.6 ns for v7, but v8 needs Combination and Argmax at 950 ps, v7 at 600 ps, which is much harder, and v7 uses 4.7× the energy.

## Verification

`hvl/tb_transformation.sv` is one self-checking testbench for all nine variants. The `VARIANT` parameter (0–8) selects which module is elaborated; the Makefiles set it per build. All stimulus is generated inside the testbench; there are no data files.

**Tests** (reset before each one):

| Test | Stimulus | What it catches |
|---|---|---|
| `zeros` | every operand 0 | results not cleared / X propagation |
| `ones` | every operand 1 | every result = 96: missing or extra folds |
| `max` | every operand 31 | every result = 92256: full 17-bit width, no overflow |
| `onehot` | feature row r has a single 1 at k = 16r+5; weight[k][c] = (k+c) % 32 | every result is different: swapped row / column / element index |
| `ramp` | feature[r][k] = (r+k) % 32; weight[k][c] = (3k+7c+1) % 32 | general data, all positions weighted differently |
| `random` | every operand random in 0–31, from a hash of (row, column, `+SEED`) | general data; the same seed gives the same data on VCS and Verilator |

**Checks**
- All 18 results against a full-width golden model (`FM × WM`), read back through the `row_sel` / `row_val` port; no hierarchical references.
- Every memory read goes to a valid weight column (`0x000–0x002`) or feature row (`0x200–0x205`).
- `done` arrives within the timeout.

**Memory model:** the lab's memory model. While `read_en = 1` the bus follows the address in the same cycle; otherwise it holds its last value.

**Output:** one `RESULT variant=<v> test=<name> cycles=<n> PASS|FAIL` line per test, then `TEST PASSED` or `TEST FAILED`. `+VERBOSE` prints the HW-vs-golden table for every test (it is always printed on a failure).

| Test | v0 | v1 | v2 | v3 | v4 | v5 | v6 | v7 | v8 |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| zeros / ones / max | pass | pass | pass | pass | pass | pass | pass | pass | pass |
| onehot / ramp | pass | pass | pass | pass | pass | pass | pass | pass | pass |
| random (seed 1) | pass | pass | pass | pass | pass | pass | pass | pass | pass |

54 / 54 tests pass (Verilator 5.032), and every RTL file passes `verilator --lint-only -Wall` with no warnings.

## Running

Two flows with the same targets: `sim/vcs` (VCS + Verdi) and `sim/verilator` (Verilator + Surfer). Both read their sources from `sim/common/rtl.f` and `sim/common/tb.f`.
Everything below was last run on Verilator 5.054.

```bash
# VCS (tcsh): edit the paths and license server in env_vcs.cshrc first
cd sim/vcs
source env_vcs.cshrc

# Verilator (bash / zsh): only if verilator is not already on PATH
cd sim/verilator
source env_verilator.sh
```

```bash
make help                    # targets and variables
make check                   # tool paths / versions

make sim V=8                 # all tests on variant 8               -> sim_v8.log
make sim V=8 VERBOSE=1       # also print every HW-vs-golden table
make sim V=8 SEED=7          # random test with another seed (also works with regress)
make regress                 # every variant, one PASS/FAIL line each with its cycle count

make wave V=8                # Verdi (tb_transformation_v8.fsdb) / Surfer (tb_transformation_v8.vcd)
make sim V=8 NO_WAVE=1       # skip the waveform dump
make sim V=8 HALF_CLK=0.45   # 900 ps clock; run-time plusarg, no rebuild

make lint                    # Verilator only: -Wall on every RTL file
make clean
```

Example `make regress` output:

```
v0: PASS  (cycles=43)
v1: PASS  (cycles=43)
v2: PASS  (cycles=331)
v3: PASS  (cycles=331)
v4: PASS  (cycles=331)
v5: PASS  (cycles=133)
v6: PASS  (cycles=133)
v7: PASS  (cycles=61)
v8: PASS  (cycles=23)
```

- Each variant has its own build directory (`build/v<N>/` for VCS, `obj_dir/v<N>_*` for Verilator), so switching `V` does not force a recompile.
- `PLUSARGS="+a +b"` passes extra run-time plusargs; `DEFINES="+define+X"` adds compile-time defines.

### Synthesis

```bash
cd syn
source ../sim/vcs/env_vcs.cshrc     # dc_shell + license (tcsh)

make tight                                   # all nine at their tightest clock (CLK_TIGHT), then the summary
make tight VARIANTS="1 7 8" CG=1             # v1, v7, v8 with clock gating -> runs/v1_850_cg/, v7_600_cg/, v8_950_cg/
make all CLK=1000                            # all nine variants at 1000 ps, then their summary
make syn V=7 CLK=600                         # one run -> runs/v7_600/ (dc.log, reports/*.rpt, <top>.syn.v)
make summary                                 # every run in runs/ side by side -> summary.md
make summary RUNS="v0_850 v1_850 v1_850_cg"  # the clock-gating comparison in v1
```

- Each run goes to `runs/v<V>_<CLK>/` (`_cg` added with `CG=1`), so runs at different clocks or with / without clock gating do not overwrite each other.
- `summary.md` lists clock, critical path, setup / hold violations, area, power, clock-gated registers (`CG=1` runs), and the Transformation latency and energy per inference of each run.
- `make tight` reproduces the Results table: `CLK_TIGHT` in `syn/Makefile` holds each variant's tightest clock.
- Constraints are those of the lab DC script (ASAP7 RVT TT); power uses DC's default switching activity, the same for every run.

## Status

| Item | State |
|------|-------|
| Nine Transformation variants (v0–v8), self-checking testbench, VCS / Verilator flows | done |
| DC synthesis flow with a clock-gating option (`CG=1`) | done |
| All nine variants at their tightest clock; v1, v7 and v8 with clock gating | done |
| Switching activity from simulation (SAIF) for the power numbers | planned |
| Realistic memory timing | planned |

Next steps in more detail:

- **Switching activity from simulation (SAIF):** all power numbers use DC's default toggle rates, which cannot tell which cycles a register really holds. That matters most for the clock-gating saving (−63 to −71 %), the headline result.
- **Realistic memory timing:** v0, v1 and v8 use the memory bus in the same cycle it is read, which assumes zero-latency memory. A realistic input delay would make the parallel-vs-folded comparison fairer, and would hit v8 hardest, since its critical path already starts at the bus with clock gating.
