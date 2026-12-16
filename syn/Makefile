# =============================================================================
# GCN Transformation block -- Design Compiler synthesis (ASAP7)
#
#   make help              this text (default target)
#   make syn               synthesize variant V at clock CLK     -> runs/v<V>_<CLK>/
#   make all               synthesize every variant in VARIANTS at CLK, then summary
#   make summary           comparison table of the runs in RUNS  -> summary.md
#   make clean             remove summary.md (runs/ is kept; delete a run by hand)
#
# Variables (make <target> VAR=value):
#   V=0|2|4|6              Transformation variant               (default 6)
#   CLK=<ps>               clock period in ps                   (default 1000)
#   VARIANTS="0 4 6"       variants for make all                (default 0 4 6)
#   RUNS="v0_850 v6_650"   runs for make summary                (default: every run)
#
# Each run has its own directory runs/v<V>_<CLK>/, so runs at different
# clocks do not overwrite each other:
#   dc.log                         dc_shell transcript
#   reports/*.rpt                  timing, area, power, violators, ...
#   <top>.syn.v / .sdf / .sdc      netlist, delays, constraints
#
# Tool setup (tcsh): edit ../sim/vcs/env_vcs.cshrc, then source it
# (puts dc_shell on PATH, sets the license and ASAP7_DB_DIR).
# =============================================================================

.DEFAULT_GOAL := help

V        ?= 6
CLK      ?= 1000
VARIANTS ?= 0 4 6
RUNS     ?= $(sort $(notdir $(wildcard runs/v*)))

DC_SHELL = dc_shell
RTL_DIR  = $(abspath ../hdl)
RUN_DIR  = runs/v$(V)_$(CLK)

syn:
	@mkdir -p $(RUN_DIR)
	cd $(RUN_DIR) && VARIANT=$(V) CLK_PERIOD=$(CLK) RTL_DIR=$(RTL_DIR) \
	    $(DC_SHELL) -f ../../dc_syn.tcl > dc.log 2>&1 \
	    || { tail -20 dc.log; echo ">>> dc_shell FAILED, see $(RUN_DIR)/dc.log"; exit 1; }
	@grep -E '^(Error|ERROR)' $(RUN_DIR)/dc.log && echo ">>> errors in $(RUN_DIR)/dc.log" || true
	@test -f $(RUN_DIR)/reports/timing.rpt \
	    && echo ">>> $(RUN_DIR) done: $(RUN_DIR)/reports/" \
	    || { echo ">>> no reports, see $(RUN_DIR)/dc.log"; exit 1; }

all:
	@for v in $(VARIANTS); do $(MAKE) --no-print-directory syn V=$$v CLK=$(CLK) || exit 1; done
	@$(MAKE) --no-print-directory summary RUNS="$(addsuffix _$(CLK),$(addprefix v,$(VARIANTS)))"

summary:
	@test -n "$(RUNS)" || { echo "no runs in runs/, run make syn first"; exit 1; }
	@python3 syn_summary.py $(addprefix runs/,$(RUNS)) | tee summary.md

clean:
	rm -f summary.md

help:
	@awk 'NR > 1 && /^# =====/ { exit } NR > 1 { sub(/^# ?/, ""); print }' Makefile

.PHONY: help syn all summary clean
