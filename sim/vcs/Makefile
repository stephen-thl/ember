# =============================================================================
# GCN Transformation block -- VCS flow (waveform viewer: Verdi)
#
#   make help              this text (default target)
#   make check             show tool paths
#   make compile           build simv for variant V (rebuilds when a source changes)
#   make sim               compile if needed + run all tests          -> sim_v<V>.log
#   make regress           every variant in VARIANTS                  -> regress/v<n>.log
#   make wave              open tb_transformation_v<V>.fsdb in Verdi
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
#
# Shared sources: ../common/rtl.f (DUT), ../common/tb.f (testbench).
# Tool setup (tcsh): edit env_vcs.cshrc for your installation, then source it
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

COMMON   = ../common
RTL_F    = $(COMMON)/rtl.f
TB_F     = $(COMMON)/tb.f
TB_TOP   = tb_transformation
PASS_STR = TEST PASSED

# -----------------------------------------------------------------------------
# Build (one simv per variant: build/v<V>/)
# -----------------------------------------------------------------------------
VCS   = $(VCS_HOME)/bin/vcs
VERDI = $(VERDI_HOME)/bin/verdi

BUILD   = build/v$(1)
BIN     = $(call BUILD,$(1))/simv

# every file named in the filelists (comments skipped), for rebuilds
SRCS = $(shell grep -hvE '^[[:space:]]*(//|\+|$$)' $(RTL_F) $(TB_F) 2>/dev/null)

VCS_FLAGS = -full64 -sverilog -timescale=1ns/1ps \
            -debug_access+all -kdb -lca +vcs+lic+wait \
            +define+FSDB $(DEFINES) -top $(TB_TOP)

# simv is rebuilt when DEFINES change
STAMP = $(call BUILD,$(V))/.cfg$(subst +define+,_,$(DEFINES))

$(STAMP):
	@mkdir -p $(@D)
	@rm -f $(@D)/.cfg*
	@touch $@

build/v%/simv: $(SRCS) $(RTL_F) $(TB_F) $(STAMP) Makefile
	@mkdir -p $(@D)
	$(VCS) $(VCS_FLAGS) -pvalue+$(TB_TOP).VARIANT=$* \
	    -Mdir=$(@D)/csrc -o $@ -f $(RTL_F) -f $(TB_F) -l compile_v$*.log

compile: $(call BIN,$(V))

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------
WAVE     = $(TB_TOP)_v$(V).fsdb
RUN_ARGS = +HALF_CLK=$(HALF_CLK) +SEED=$(SEED) \
           $(if $(filter 1,$(VERBOSE)),+VERBOSE) $(PLUSARGS)

sim: $(call BIN,$(V))
	$(call BIN,$(V)) $(RUN_ARGS) $(if $(filter 1,$(NO_WAVE)),+NO_WAVE,+WAVEFILE=$(WAVE)) \
	    -l sim_v$(V).log
	@grep -q "$(PASS_STR)" sim_v$(V).log \
	    && echo ">>> PASS (variant $(V)$(if $(filter 1,$(NO_WAVE)),,, waveform $(WAVE)))" \
	    || (echo ">>> FAIL, see sim_v$(V).log"; exit 1)

# one line per variant: pass/fail + cycles of the random test
regress:
	@mkdir -p regress; fail=0; \
	for v in $(VARIANTS); do \
	    $(MAKE) --no-print-directory compile V=$$v > regress/compile_v$$v.log 2>&1 \
	        || { echo "v$$v: COMPILE FAILED (regress/compile_v$$v.log)"; fail=1; continue; }; \
	    build/v$$v/simv $(RUN_ARGS) +NO_WAVE -l regress/v$$v.log > /dev/null; \
	    cyc=$$(grep -m1 'test=random' regress/v$$v.log | grep -oE 'cycles=[0-9]+'); \
	    if grep -q "$(PASS_STR)" regress/v$$v.log; then echo "v$$v: PASS  ($$cyc)"; \
	    else echo "v$$v: FAIL  (regress/v$$v.log)"; fail=1; fi; \
	done; exit $$fail

# -----------------------------------------------------------------------------
# Waveform
# -----------------------------------------------------------------------------
wave:
	@test -f $(WAVE) || (echo "$(WAVE) not found, run 'make sim V=$(V)' first"; exit 1)
	$(VERDI) -sv -dbdir $(call BIN,$(V)).daidir -ssf $(WAVE) -nologo &

check:
	@echo "VCS_HOME   : $${VCS_HOME:-NOT SET (source env_vcs.cshrc)}"
	@echo "VERDI_HOME : $${VERDI_HOME:-NOT SET (source env_vcs.cshrc)}"
	@test -x $(VCS) && $(VCS) -ID 2>/dev/null | head -3 || echo "vcs        : NOT FOUND at $(VCS)"
	@echo "TB         : $(TB_TOP) ($(TB_F)), variant $(V)"

clean:
	rm -rf build regress csrc DVEfiles verdiLog
	rm -f ucli.key vc_hdrs.h tr_db.log *.log *.fsdb novas.conf novas.rc verdi_config_file

help:
	@awk 'NR > 1 && /^# =====/ { exit } NR > 1 { sub(/^# ?/, ""); print }' Makefile

.PHONY: help check compile sim regress wave clean
