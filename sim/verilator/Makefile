# =============================================================================
# GCN Transformation block -- Verilator flow (waveform viewer: Surfer)
#
#   make help              this text (default target)
#   make check             show tool versions and paths
#   make compile           build variant V (rebuilds when a source changes)
#   make sim               compile if needed + run all tests          -> sim_v<V>.log
#   make regress           every variant in VARIANTS                  -> regress/v<n>.log
#   make lint              verilator --lint-only -Wall on every RTL file
#   make wave              open the waveform of variant V in Surfer
#   make clean             remove everything this flow produced
#
# Variables (make <target> VAR=value):
#   V=0..8                 Transformation variant               (default 0)
#                            0 Parallel      1 ParallelEn  2 FoldMux
#                            3 FoldSR        4 FoldCircSR  5 Fold32_8
#                            6 Fold32_4      7 Fold32_Overlap
#                            8 ParallelStream
#   VARIANTS="0 1 ..."     variants for make regress            (default 0 2 4 6 8)
#   SEED=<n>               seed of the random test              (default 1)
#   HALF_CLK=<ns>          half clock period, run time only     (default 0.5 -> 1 GHz)
#   NO_WAVE=1              do not dump a waveform
#   VERBOSE=1              print every result table
#   PLUSARGS="+a +b"       extra run-time plusargs
#   DEFINES="+define+X"    extra compile-time defines
#   JOBS=<n>               parallel C++ build jobs              (default 8)
#
# Shared sources: ../common/rtl.f (DUT), ../common/tb.f (testbench).
# Needs Verilator >= 5.026 (non-blocking array writes inside for loops).
# Waveforms are VCD (tb_transformation_v<V>.vcd).
# =============================================================================

.DEFAULT_GOAL := help

# -----------------------------------------------------------------------------
# Run selection
# -----------------------------------------------------------------------------
V         ?= 0
# VARIANTS  ?= 0 1 2 3 4 5 6 7 8    (v1 / v3 / v5 / v7 are not public)
VARIANTS  ?= 0 2 4 6 8
HALF_CLK  ?= 0.5
SEED      ?= 1
NO_WAVE   ?= 0
VERBOSE   ?= 0
PLUSARGS  ?=
DEFINES   ?=
JOBS      ?= 8

COMMON   = ../common
RTL_F    = $(COMMON)/rtl.f
TB_F     = $(COMMON)/tb.f
TB_TOP   = tb_transformation
PASS_STR = TEST PASSED

# -----------------------------------------------------------------------------
# Build
# -----------------------------------------------------------------------------
VERILATOR = verilator
SURFER    = surfer

# VCD tracing: --trace-vcd on newer Verilator, --trace on older ones
VL_TRACE = $(shell $(VERILATOR) --help 2>/dev/null | grep -q -- '--trace-vcd' && echo --trace-vcd || echo --trace)

# one build dir per variant (and per DEFINES combination)
CFG   = $(if $(DEFINES),_$(subst +,,$(subst +define+,_,$(DEFINES))))
BUILD = obj_dir/v$(1)$(CFG)
BIN   = $(call BUILD,$(1))/V$(TB_TOP)
WAVE  = $(TB_TOP)_v$(V).vcd

# every file named in the filelists (comments skipped), for rebuilds
SRCS = $(shell grep -hvE '^[[:space:]]*(//|\+|$$)' $(RTL_F) $(TB_F) 2>/dev/null)

# --trace-max-array: Verilator traces only unpacked arrays of up to 32
# elements by default, so data_in / scratch / feat_sr / weig_sr (96 elements)
# would be missing from the waveform.
VL_FLAGS = --timing --assert $(VL_TRACE) -j $(JOBS) \
           --timescale 1ns/1ps --top-module $(TB_TOP) +define+VCD \
           --trace-max-array 1024 \
           -Wno-fatal -Wno-lint -Wno-style \
           --binary $(DEFINES)

# Makefile is a prerequisite too, so changing a flag (e.g. --trace-max-array)
# rebuilds the simulator
obj_dir/v%$(CFG)/V$(TB_TOP): $(SRCS) $(RTL_F) $(TB_F) Makefile
	@mkdir -p $(@D)
	$(VERILATOR) $(VL_FLAGS) -GVARIANT=$* --Mdir $(@D) -f $(RTL_F) -f $(TB_F) \
	    > compile_v$*.log 2>&1 \
	    || (tail -30 compile_v$*.log; echo ">>> compile FAILED, see compile_v$*.log"; exit 1)
	@echo ">>> build OK: $@"

compile: $(call BIN,$(V))

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------
RUN_ARGS = +HALF_CLK=$(HALF_CLK) +SEED=$(SEED) \
           $(if $(filter 1,$(VERBOSE)),+VERBOSE) $(PLUSARGS)

sim: $(call BIN,$(V))
	$(call BIN,$(V)) $(RUN_ARGS) \
	    $(if $(filter 1,$(NO_WAVE)),+NO_WAVE,+WAVEFILE=$(WAVE)) > sim_v$(V).log 2>&1; cat sim_v$(V).log
	@grep -q "$(PASS_STR)" sim_v$(V).log \
	    && echo ">>> PASS (variant $(V)$(if $(filter 1,$(NO_WAVE)),,, waveform $(WAVE)))" \
	    || (echo ">>> FAIL, see sim_v$(V).log"; exit 1)

# one line per variant: pass/fail + cycles of the random test
regress:
	@mkdir -p regress; fail=0; \
	for v in $(VARIANTS); do \
	    $(MAKE) --no-print-directory compile V=$$v > regress/compile_v$$v.log 2>&1 \
	        || { echo "v$$v: COMPILE FAILED (regress/compile_v$$v.log)"; fail=1; continue; }; \
	    obj_dir/v$${v}$(CFG)/V$(TB_TOP) $(RUN_ARGS) +NO_WAVE > regress/v$$v.log 2>&1; \
	    cyc=$$(grep -m1 'test=random' regress/v$$v.log | grep -oE 'cycles=[0-9]+'); \
	    if grep -q "$(PASS_STR)" regress/v$$v.log; then echo "v$$v: PASS  ($$cyc)"; \
	    else echo "v$$v: FAIL  (regress/v$$v.log)"; fail=1; fi; \
	done; exit $$fail

# -----------------------------------------------------------------------------
# Lint: each RTL file on its own, -Wall
# -----------------------------------------------------------------------------
RTL_FILES = $(shell grep -hvE '^[[:space:]]*(//|\+|$$)' $(RTL_F) 2>/dev/null)

lint:
	@fail=0; for f in $(RTL_FILES); do \
	    out=$$($(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME $$f 2>&1 | grep '^%'); \
	    if [ -n "$$out" ]; then echo "$$(basename $$f): warnings"; echo "$$out"; fail=1; \
	    else echo "$$(basename $$f): clean"; fi; \
	done; exit $$fail

# -----------------------------------------------------------------------------
# Waveform
# -----------------------------------------------------------------------------
wave:
	@test -f $(WAVE) || (echo "$(WAVE) not found, run 'make sim V=$(V)' first"; exit 1)
	$(SURFER) $(WAVE) &

check:
	@echo "verilator : $$($(VERILATOR) --version 2>/dev/null || echo 'NOT FOUND on PATH')"
	@echo "surfer    : $$(command -v $(SURFER) || echo 'NOT FOUND on PATH')"
	@echo "TB        : $(TB_TOP) ($(TB_F)), variant $(V)"

clean:
	rm -rf obj_dir regress
	rm -f *.log *.vcd

help:
	@awk 'NR > 1 && /^# =====/ { exit } NR > 1 { sub(/^# ?/, ""); print }' Makefile

.PHONY: help check compile sim regress lint wave clean
