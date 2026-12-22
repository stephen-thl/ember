# =============================================================================
# GCN Transformation block -- Design Compiler synthesis (ASAP7)
#
#   make help              this text (default target)
#   make syn               synthesize variant V at clock CLK     -> runs/v<V>_<CLK>[_cg]/
#   make all               synthesize every variant in VARIANTS at CLK, then summary
#   make tight             synthesize every variant in VARIANTS at its own clock
#                          from CLK_TIGHT (below), then summary
#   make summary           comparison table of the runs in RUNS  -> summary.md
#   make clean             remove summary.md (runs/ is kept; delete a run by hand)
#
# Variables (make <target> VAR=value):
#   V=0..8                 Transformation variant               (default 0)
#                            0 Parallel      1 ParallelEn  2 FoldMux
#                            3 FoldSR        4 FoldCircSR  5 Fold32_8
#                            6 Fold32_4      7 Fold32_Overlap
#                            8 ParallelStream
#   CLK=<ps>               clock period in ps                   (default 1000)
#   CG=1                   clock gating: compile_ultra -gate_clock, run dir
#                          gets a _cg suffix                    (default 0)
#   VARIANTS="0 1 ..."     variants for make all / tight        (default 0 2 4 6 8)
#   RUNS="v0_850 v8_950"   runs for make summary                (default: every run)
#   CLK_TIGHT="0:850 ..."  per-variant clock for make tight, <variant>:<ps>
#
# make tight does not stop on a timing violation: check the Slack row of
# summary.md, then lower a clock that met timing or raise one that did not,
# e.g. make tight CLK_TIGHT="2:930 8:930" VARIANTS="2 8".
#
# Each run has its own directory runs/v<V>_<CLK>[_cg]/, so runs at different
# clocks or with / without clock gating do not overwrite each other:
#   dc.log                         dc_shell transcript
#   reports/*.rpt                  timing, area, power, violators, clock gating, ...
#   <top>.syn.v / .sdf / .sdc      netlist, delays, constraints
#
# Tool setup (tcsh): edit ../sim/vcs/env_vcs.cshrc, then source it
# (puts dc_shell on PATH, sets the license and ASAP7_DB_DIR).
# =============================================================================

.DEFAULT_GOAL := help

V        ?= 0
CLK      ?= 1000
CG       ?= 0
# VARIANTS ?= 0 1 2 3 4 5 6 7 8    (v1 / v3 / v5 / v7 are not public)
VARIANTS ?= 0 2 4 6 8
RUNS     ?= $(sort $(notdir $(wildcard runs/v*)))

# Clock per variant (ps) for make tight: the tightest clock each variant
# met (slack below ~17 ps, no setup or hold violations), see runs/.
#   v0 / v1  850   adder tree into dp_reg
#   v2       950   96:1 operand MUX select
#   v3 / v4  480 / 470   fold 8 with shift registers
#   v5 / v6  650 / 600   fold 32, two pipeline cuts
#   v7       600   fold 32, overlapped (on v6's cut)
#   v8       950   adder tree + 18-way write fan-out into fw_mem
# CLK_TIGHT ?= 0:850 1:850 2:950 3:480 4:470 5:650 6:600 7:600 8:950
CLK_TIGHT ?= 0:850 2:950 4:470 6:600 8:950
tight_clk = $(patsubst $(1):%,%,$(filter $(1):%,$(CLK_TIGHT)))

DC_SHELL = dc_shell
RTL_DIR  = $(abspath ../hdl)
CG_SFX   = $(if $(filter 1,$(CG)),_cg)
RUN_DIR  = runs/v$(V)_$(CLK)$(CG_SFX)

syn:
	@mkdir -p $(RUN_DIR)
	cd $(RUN_DIR) && VARIANT=$(V) CLK_PERIOD=$(CLK) CLOCK_GATING=$(CG) RTL_DIR=$(RTL_DIR) \
	    $(DC_SHELL) -f ../../dc_syn.tcl > dc.log 2>&1 \
	    || { tail -20 dc.log; echo ">>> dc_shell FAILED, see $(RUN_DIR)/dc.log"; exit 1; }
	@grep -E '^(Error|ERROR)' $(RUN_DIR)/dc.log && echo ">>> errors in $(RUN_DIR)/dc.log" || true
	@test -f $(RUN_DIR)/reports/timing.rpt \
	    && echo ">>> $(RUN_DIR) done: $(RUN_DIR)/reports/" \
	    || { echo ">>> no reports, see $(RUN_DIR)/dc.log"; exit 1; }

all:
	@for v in $(VARIANTS); do $(MAKE) --no-print-directory syn V=$$v CLK=$(CLK) CG=$(CG) || exit 1; done
	@$(MAKE) --no-print-directory summary RUNS="$(addsuffix _$(CLK)$(CG_SFX),$(addprefix v,$(VARIANTS)))"

tight:
	@for v in $(VARIANTS); do \
	    c=$$(echo "$(CLK_TIGHT)" | tr ' ' '\n' | sed -n "s/^$$v://p"); \
	    test -n "$$c" || { echo ">>> no clock for v$$v in CLK_TIGHT"; exit 1; }; \
	    $(MAKE) --no-print-directory syn V=$$v CLK=$$c CG=$(CG) || exit 1; \
	done
	@$(MAKE) --no-print-directory summary RUNS="$(foreach v,$(VARIANTS),v$(v)_$(call tight_clk,$(v))$(CG_SFX))"

summary:
	@test -n "$(RUNS)" || { echo "no runs in runs/, run make syn first"; exit 1; }
	@python3 syn_summary.py $(addprefix runs/,$(RUNS)) | tee summary.md

clean:
	rm -f summary.md

help:
	@awk 'NR > 1 && /^# =====/ { exit } NR > 1 { sub(/^# ?/, ""); print }' Makefile

.PHONY: help syn all tight summary clean
