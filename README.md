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

**The main contribution beyond the coursework is a design-space exploration of the Transformation block.** I undertook this exploration on my own initiative; it was not required by the lab. Seven micro-architectures of the 96-element dot-product engine were implemented and verified, and compared through synthesis-based PPA and critical-path analysis (see [Design-space exploration](#design-space-exploration)). This repository holds four of those variants (v0, v2, v4, v6), a self-checking testbench, VCS / Verilator simulation flows and a Design Compiler synthesis flow.

**Note on this public version.** Three variants are left out: `Transformation_Block_v1_FoldMux.sv`, `Transformation_Block_v3_FoldCircSR.sv` and `Transformation_Block_v5_Fold32_4.sv`. They are described below with their results, so the exploration can still be followed step by step, and the testbench, filelists and synthesis script accept only the variants that are here (0, 2, 4, 6). The full sources are available on request.

## Transformation block interface

```
                          f_w_mem_data_in[96] (5-bit)
                                    │
                                    ▼
                        ┌───────────────────────┐
     start ────────────►│  Transformation Block │──► trans_done
                        │  (variant 0–6)        │
 comb_fw_mem_row_read ─►│  fw_mem [6][3]        │──► trans_fw_mem_row_val[3] (17-bit)
                        └───────────┬───────────┘
                                    │ trans_f_w_mem_addr_read / trans_f_w_mem_read_en
                                    ▼
                          feature / weight memory
```

- **Memory map:** weight columns at `0x000–0x0FF`, feature rows at `0x200–0x2FF`. Each read returns a full 96-element vector on the shared bus.
- **Weight-stationary:** each weight column is loaded once and reused for all 6 feature rows; results go into a 6×3 register file, `fw_mem`.
- **Result port:** `fw_mem` is read one row at a time through `comb_fw_mem_row_read` → `trans_fw_mem_row_val`. In the full GCN this port is driven by the Combination block.
- **Same ports for every variant:** all seven modules have the same parameter list and ports, so one testbench (or one GCN top level) can select any of them.
- **Bit width:** `DOT_PROD_WIDTH = clog2(96 × 31 × 31 + 1) = 17`.

## Directory layout

```
./
├── README.md
├── hdl/
│   ├── Transformation_Block_v0_Parallel.sv        v0  96 parallel multipliers (baseline)
│   ├── Transformation_Block_v1_FoldMux.sv         v1  fold 8, runtime-indexed operand MUX [not public]
│   ├── Transformation_Block_v2_FoldSR.sv          v2  fold 8, shift registers + weight backup
│   ├── Transformation_Block_v3_FoldCircSR.sv      v3  fold 8, circular weight shift register [not public]
│   ├── Transformation_Block_v4_Fold32_8.sv        v4  fold 32, 2-stage pipe (32→8 | 8→1+acc)
│   ├── Transformation_Block_v5_Fold32_4.sv        v5  fold 32, 2-stage pipe (32→4 | 4→1+acc) [not public]
│   └── Transformation_Block_v6_Fold32_Overlap.sv  v6  fold 32, overlapped dot products
├── hvl/
│   └── tb_transformation.sv                       self-checking testbench, stimulus generated in the TB
├── sim/
│   ├── common/                                    filelists shared by both simulators
│   │   ├── rtl.f                                  the RTL variants in this repository
│   │   └── tb.f                                   testbench
│   ├── vcs/                                       VCS + Verdi flow   (Makefile, env_vcs.cshrc)
│   └── verilator/                                 Verilator + Surfer (Makefile, env_verilator.sh)
└── syn/                                           Design Compiler synthesis (ASAP7)
    ├── Makefile                                   make syn V=<n> CLK=<ps> / make all / make summary
    ├── dc_syn.tcl                                 DC script, variant picked by $VARIANT
    ├── syn_summary.py                             timing / area / power / energy table across runs
    └── runs/                                      one directory per variant and clock
        ├── v0_1000/  v4_1000/  v6_1000/           1000 ps (lab constraint)
        └── v0_850/   v4_650/   v6_650/            tightest clock that meets timing
```

## Design-space exploration

Cycle counts in this section are measured by `tb_transformation`: rising clock edges from the first edge with `start = 1` until `trans_done`. (The cycle counts in the RTL file headers also count the 2 reset cycles, so they are 2 higher.)

| Ver. | Multipliers | Operand delivery | Pipeline | Transformation cycles |
|---|---:|---|---|---:|
| v0 | 96 | memory bus + weight scratch pad | none (1-shot) | **43** |
| v1 | 8 | runtime-indexed 96:1 MUX | 4 stages | 331 |
| v2 | 8 | shift registers + `weig_backup` | 4 stages | 331 |
| v3 | 8 | shift registers, circular weight ring | 4 stages | 331 |
| v4 | 32 | v3 + 32→8 \| 8→1 split | 2 stages | 133 |
| v5 | 32 | v3 + 32→4 \| 4→1 split | 2 stages | 133 |
| v6 | 32 | v4 + overlapped schedule | 2 stages | **61** |

### v0: fully parallel baseline

All 96 products and their sum are computed in one combinational cloud. DC maps it to a carry-save (Wallace-tree) `DP_OP`. Control is simple: each dot product takes 2 cycles (`READ_FEATURE` registers the dot product, then `INC_FEATURE_CNT` writes it to `fw_mem`).

**Issue:** the whole 96-product sum is one register-to-register path, `scratch_reg → dp_reg`. It is 905.76 ps at the 1 ns constraint (80 ps slack), and v0 cannot run much faster than **850 ps** (833.45 ps arrival, 2.95 ps slack).

### v1: Fold 8 with a runtime-indexed MUX

Only 8 multipliers are used per cycle (12 folds), followed by a pipelined adder tree: `S0 MUL | S1 8→4 | S2 4→2 | S3 2→1 | S4 ACC`. Each dot product takes 12 feed + 4 drain cycles. A `valid_sr` register tracks which pipeline stage holds valid data.

```systemverilog
idx = cnt_fold * FOLD_FACTOR + gi;               // runtime value
s0_prod[gi] = f_w_mem_data_in[idx] * scratch[idx];
```

**Problem:** because `idx` is only known at runtime, synthesis builds a **96-to-1 MUX in front of every multiplier input** (8 lanes × 2 operands). The multiplier area saved is spent on MUXes, the select lines have high fan-out, and the critical path moves to MUX → multiplier.

### v2: Shift registers remove the MUX

The full weight column is loaded into `weig_sr` and the full feature row into `feat_sr`. Each feed cycle shifts both forward by 8 positions, and the multipliers always read the heads: `s0_prod[gi] = feat_sr[gi] * weig_sr[gi]`. The indices are elaboration-time constants, so the multiplier inputs are direct wires, **with no MUX at all**.

**Bug found and fixed here.** After `INC_FEATURE_CNT` the FSM goes back to `READ_FEATURE`, not `READ_WEIGHT`. The first version shifted zeros into `weig_sr`, so after the first dot product the weight register was empty, and **every later feature row in a weight column evaluated to 0**. The fix adds `weig_backup`, an unshifted copy of the column that is reloaded into `weig_sr` in every `READ_FEATURE`. It costs 96 × 5 = **480 flip-flops**.

### v3: Circular weight shift register

The tail of `weig_sr` wraps around to its head instead of filling with zeros. After 96 / 8 = 12 shifts the ring is back in its original order, and it holds still while the pipeline drains. The next dot product therefore starts with the correct weights, **with no backup register and no reload logic**, which removes the 480 FFs. This requires `FOLD_FACTOR` to divide `FEATURE_COLS`.

**New critical path:** `cur_state_reg → FSM decode → weig_sr/feat_sr enables`. These enables fan out to 2 × 96 × 5 = 960 flip-flops through about 11 logic levels. Once the arithmetic path got shorter, **the control path became the bottleneck.**

### v4 / v5: Fold 32 with a rebalanced 2-stage pipeline

`FOLD_FACTOR` 8 → 32, `FOLD_STEPS` 12 → 3, pipeline depth 4 → 2. The adder tree is cut so the two stages have similar delay:

| Version | Stage 0 (registered) | Stage 1 (registered) |
|---|---|---|
| v4 | 32 MUL + groups of 4 → **8** partial sums | 8 → 1 + accumulate |
| v5 | 32 MUL + groups of 8 → **4** partial sums | 4 → 1 + accumulate |

The weight ring still works: 32 × 3 = 96, so it completes one full rotation in 3 shifts.

### v6: Overlapped fold-32

v4 needs 133 cycles because each dot product costs 1 read + 3 feed + 2 drain + 1 write = 7 cycles, and only 3 of them use the multipliers. v6 keeps v4's arithmetic and changes the schedule:

- **The next feature row is loaded during the last fold.** The last fold reads the shift-register heads, and the new row is written at the same clock edge, so there is no `READ_FEATURE` bubble.
- **At a column boundary**, the next weight column is loaded into the ring during the last fold instead (the ring would only rotate back to its start anyway). One feature-load cycle follows.
- **Draining overlaps the next dot product.** Each pipeline entry carries tags (`first`, `last`, row, column). The accumulator restarts on `first`, and `fw_mem` is written on `last`.
- **Moore-style control.** The state register *is* the current operation, so every datapath strobe is a decode of the state alone, and the memory address and read enable are registered. This keeps the 960-FF shift-register enables off the deep FSM-decode path that limited v3–v5.

Result: **3 cycles per dot product, 61 Transformation cycles** (vs. 133 for v4 and 43 for v0).

### Results

Synthesis: DC, ASAP7 RVT TT, Transformation block alone, 17-bit RTL, constraints of the lab DC script (`syn/`).

At the lab's 1 ns constraint, DC stops optimizing once timing is met: v4 and v6 report 723 ps and 814 ps with 264 ps and 173 ps of slack, built with slow ripple-carry adders. So each variant was re-synthesized at the **tightest clock that still meets timing**, and the variants are compared there:

| Metric | v0 Baseline | v4 Fold-32 | v6 Overlap |
|---|---:|---:|---:|
| Clock constraint | 850 ps | **650 ps** | **650 ps** |
| Critical-path arrival (slack) | 833.45 ps (2.95) | 621.28 ps (16.61) | 635.48 ps (1.29) |
| Critical path | `scratch_reg → dp_reg` | `s1_acc_reg → s1_acc_reg` | `s0_first_reg → fw_mem_reg` |
| Combinational area | 12,764 | 8,445 | **8,385** |
| Sequential area | **4,919** | 8,443 | 8,510 |
| Total cell area | 17,683 | **16,888** | 16,895 |
| Switching power | **0.189 mW** | 0.215 mW | 0.350 mW |
| Internal power | **0.925 mW** | 2.000 mW | 2.109 mW |
| Total power (at that clock) | **1.115 mW** | 2.216 mW | 2.460 mW |
| Transformation cycles | **43** | 133 | 61 |
| Transformation latency | **36.5 ns** | 86.5 ns | 39.6 ns |
| Energy per inference | **40.7 pJ** | 191.6 pJ | 97.5 pJ |

Energy = total power at that clock × Transformation latency, with DC's default switching activity. Power scales with the clock, so the energy per inference hardly depends on it (v0: 41.2 pJ at 1000 ps, 40.7 pJ at 850 ps). The earlier numbers on the 16-bit RTL (v0 895.55 ps, v4 611.41 ps at 1 ns) are superseded by this table.

Cycle counts from RTL simulation, counted from time 0 including 2 reset cycles:

| Version | Transformation | Total GCN | Latency estimate |
|---|---:|---:|---|
| v0 | **45** | **83** | ~70.6 ns at 850 ps meets 100 ns |
| v1 – v3 | 333 | 371 | not synthesized |
| v4 / v5 | 135 | 173 | ~112 ns at 650 ps (v4) misses 100 ns |
| **v6** | **63** | **101** | **~65.7 ns at 650 ps** meets 100 ns |

The GCN estimates assume Combination and Argmax also meet the Transformation block's clock (850 ps for v0, 650 ps for v4 / v6); those blocks are not in this repository and have not been synthesized at these clocks.

### Conclusions

1. **Folding shortens the critical path by about 24 %** (850 → 650 ps), raising the maximum frequency from about 1.2 GHz to about 1.5 GHz.
2. **With a stop-and-go schedule, cycles grow faster than frequency.** v4 needs 3.1× the cycles of v0 but runs only 1.3× faster, so its Transformation takes 86.5 ns vs. 36.5 ns, and the estimated GCN latency (~112 ns) misses the lab's 100 ns target, while v0 meets it.
3. **Area is nearly flat and energy rises.** Folding saves 34 % of the combinational area but adds 72 % sequential area for the shift registers (total −4.5 %). Energy per inference is 4.7× v0 for v4 and 2.4× for v6.
4. **Root cause: wide I/O feeding a narrow datapath.** The fixed interface delivers all 96 operands in one cycle, which already suits the fully parallel engine. A folded engine has to store and recirculate them, which adds storage, data movement and control fan-out.
5. **Optimizing the datapath exposes the next bottleneck.** After the MUX was removed and the adder tree pipelined, the critical path moved into FSM decode → high-fan-out shift-register enables (v3). With that fixed, v4 and v6 are now limited by stage 1 (8 → 1 sum + accumulate, plus the `fw_mem` write in v6), not by the multipliers.
6. **Scheduling matters as much as the datapath.** v6 meets the same 650 ps as v4 and, at the same area, cuts the Transformation latency from 86.5 ns to 39.6 ns and the energy from 191.6 pJ to 97.5 pJ. For the Transformation alone it still trails v0 slightly (39.6 vs. 36.5 ns). End to end, its faster clock also speeds up Combination and Argmax: ~65.7 ns vs. ~70.6 ns for v0, if those blocks meet 650 ps.
7. **Current choice:** v0 remains the reference implementation. It has the lowest energy (2.4× less than v6), the shortest Transformation latency, and meets the 100 ns target with margin. v6 is the better choice only if end-to-end latency matters more than energy and the rest of the GCN can be closed at 650 ps.

## Verification

`hvl/tb_transformation.sv` is one self-checking testbench for all variants. The `VARIANT` parameter (0, 2, 4 or 6 in this repository) selects which module is elaborated; the Makefiles set it per build. All stimulus is generated inside the testbench; there are no data files.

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
- All 18 results against a full-width golden model (`FM × WM`), read back through the `comb_fw_mem_row_read` / `trans_fw_mem_row_val` port; no hierarchical references.
- Every memory read goes to a valid weight column (`0x000–0x002`) or feature row (`0x200–0x205`).
- `trans_done` arrives within the timeout.

**Memory model:** the lab's memory model. While `trans_f_w_mem_read_en = 1` the bus follows the address in the same cycle; otherwise it holds its last value.

**Output:** one `RESULT variant=<v> test=<name> cycles=<n> PASS|FAIL` line per test, then `TEST PASSED` or `TEST FAILED`. `+VERBOSE` prints the HW-vs-golden table for every test (it is always printed on a failure).

| Test | v0 | v1 | v2 | v3 | v4 | v5 | v6 |
|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| zeros / ones / max | pass | pass | pass | pass | pass | pass | pass |
| onehot / ramp | pass | pass | pass | pass | pass | pass | pass |
| random (seed 1) | pass | pass | pass | pass | pass | pass | pass |

42 / 42 tests pass on all seven variants (24 / 24 on the four in this repository, Verilator 5.054), and every RTL file passes `verilator --lint-only -Wall` with no warnings.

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

make sim V=6                 # all directed tests on variant 6      -> sim_v6.log
make sim V=6 VERBOSE=1       # also print every HW-vs-golden table
make sim V=6 SEED=7          # random test with another seed (also works with regress)
make regress                 # every variant, one PASS/FAIL line each with its cycle count

make wave V=6                # Verdi (tb_transformation_v6.fsdb) / Surfer (tb_transformation_v6.vcd)
make sim V=6 NO_WAVE=1       # skip the waveform dump
make sim V=6 HALF_CLK=0.45   # 900 ps clock; run-time plusarg, no rebuild

make cov V=6                 # VCS: urg report (coverage is on by default, COV=1)
make sim V=6 COV=1 && make cov   # Verilator: build with --coverage, then merge + annotate

make lint                    # Verilator only: -Wall on every RTL file
make clean
```

Example `make regress` output:

```
v0: PASS  (cycles=43)
v2: PASS  (cycles=331)
v4: PASS  (cycles=133)
v6: PASS  (cycles=61)
```

- Each variant has its own build directory (`build/v<N>/` for VCS, `obj_dir/v<N>_*` for Verilator), so switching `V` does not force a recompile.
- `PLUSARGS="+a +b"` passes extra run-time plusargs; `DEFINES="+define+X"` adds compile-time defines.

### Synthesis

```bash
cd syn
source ../sim/vcs/env_vcs.cshrc     # dc_shell + license (tcsh)

make syn V=6 CLK=650         # one run -> runs/v6_650/ (dc.log, reports/*.rpt, <top>.syn.v)
make all CLK=1000            # v0, v4, v6 (VARIANTS="0 4 6") at 1000 ps, then their summary
make summary                 # every run in runs/ side by side -> summary.md
make summary RUNS="v0_850 v4_650 v6_650"   # the comparison in Results
```

- Each run goes to `runs/v<V>_<CLK>/`, so runs at different clocks do not overwrite each other.
- `summary.md` lists clock, critical path, area, power, and the Transformation latency and energy per inference of each run.
- Constraints are those of the lab DC script (ASAP7 RVT TT); power uses DC's default switching activity, the same for every run.

## Status

| Item | State |
|------|-------|
| Seven Transformation variants (v0-v6; v1, v3, v5 not in the public version), self-checking testbench, VCS / Verilator flows | done |
| DC synthesis flow, PPA comparison at the tightest clock (v0, v4, v6) | done |
| Combination and Argmax at 650 ps, end-to-end GCN latency | planned |
| Shorter stage 1 for v4 / v6, single-cycle v0 loop, realistic memory timing | planned |

Next steps in more detail:

- **Close Combination and Argmax at 650 ps** to confirm the v6 end-to-end estimate (~65.7 ns).
- **Shorten v4 / v6 stage 1:** the 8 → 1 sum + accumulate (and the `fw_mem` write in v6) is now the critical path; splitting it would let the folded designs run faster than 650 ps.
- **Single-cycle baseline loop:** v0 spends 2 cycles per dot product; writing `dp_comb` straight into `fw_mem` would bring it to about 25 Transformation cycles.
- **Realistic memory timing:** v0 multiplies the memory bus in the same cycle it is read, which assumes zero-latency memory. Constraining the input delay would make the v0-vs-folded comparison fairer.
