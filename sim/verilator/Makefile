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
#   make cov               merge + annotate coverage (after COV=1 runs)
#   make clean             remove everything this flow produced
#
# Variables (make <target> VAR=value):
#   V=0|2|4|6              Transformation variant               (default 0)
#                            0 Parallel      2 FoldSR      4 Fold32_8
#                            6 Fold32_Overlap
#                            (v1, v3, v5 are not in the public version)
#   VARIANTS="0 1 ..."     variants for make regress            (default 0 2 4 6)
#   SEED=<n>               seed of the random test              (default 1)
#   HALF_CLK=<ns>          half clock period, run time only     (default 0.5 -> 1 GHz)
#   COV=1                  build with --coverage (separate build dir);
#                          each run leaves coverage_v<V>.dat
#   NO_WAVE=1              do not dump a waveform
#   WAVE_FMT=vcd|fst       waveform format (default vcd; fst falls back to vcd when
#                          lz4.h is not found, see below)
#   VERBOSE=1              print every result table
#   PLUSARGS="+a +b"       extra run-time plusargs
#   DEFINES="+define+X"    extra compile-time defines
#   JOBS=<n>               parallel C++ build jobs              (default 8)
#
# Shared sources: ../common/rtl.f (DUT), ../common/tb.f (testbench).
# Needs Verilator >= 5.026 (non-blocking array writes inside for loops).
#
# Waveforms are VCD by default. WAVE_FMT=fst is smaller, but Verilator's FST
# writer needs lz4, which the Homebrew formula does not install: run
# 'brew install lz4' once first (the Makefile adds the Homebrew paths).
# =============================================================================

.DEFAULT_GOAL := help

# -----------------------------------------------------------------------------
# Run selection
# -----------------------------------------------------------------------------
V         ?= 0
VARIANTS  ?= 0 2 4 6
HALF_CLK  ?= 0.5
SEED      ?= 1
COV       ?= 0
NO_WAVE   ?= 0
VERBOSE   ?= 0
PLUSARGS  ?=
DEFINES   ?=
JOBS      ?= 8
WAVE_FMT  ?= vcd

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

# Homebrew (macOS): its headers/libraries are not on the compiler's default
# path, so hand them to the C++ build.
BREW_PREFIX := $(shell brew --prefix 2>/dev/null)
ifneq ($(BREW_PREFIX),)
  VL_CXX_PATHS = -CFLAGS -I$(BREW_PREFIX)/include -LDFLAGS -L$(BREW_PREFIX)/lib
endif

# FST needs lz4.h; without it fall back to VCD instead of failing the build
LZ4_H := $(firstword $(wildcard $(BREW_PREFIX)/include/lz4.h /usr/include/lz4.h /usr/local/include/lz4.h))
ifeq ($(WAVE_FMT),fst)
  ifeq ($(LZ4_H),)
    $(warning lz4.h not found, using VCD waveforms. For FST: brew install lz4 (macOS) or install liblz4-dev)
    override WAVE_FMT := vcd
  endif
endif

ifeq ($(WAVE_FMT),fst)
  VL_TRACE = --trace-fst
else ifeq ($(WAVE_FMT),vcd)
  # --trace-vcd on newer Verilator, --trace on older ones
  VL_TRACE = $(shell $(VERILATOR) --help 2>/dev/null | grep -q -- '--trace-vcd' && echo --trace-vcd || echo --trace)
else
  $(error WAVE_FMT must be fst or vcd, got '$(WAVE_FMT)')
endif

# one build dir per variant / waveform / coverage / defines combination
CFG   = $(WAVE_FMT)$(if $(filter 1,$(COV)),_cov)$(if $(DEFINES),_$(subst +,,$(subst +define+,_,$(DEFINES))))
BUILD = obj_dir/v$(1)_$(CFG)
BIN   = $(call BUILD,$(1))/V$(TB_TOP)
WAVE  = $(TB_TOP)_v$(V).$(WAVE_FMT)

# every file named in the filelists (comments skipped), for rebuilds
SRCS = $(shell grep -hvE '^[[:space:]]*(//|\+|$$)' $(RTL_F) $(TB_F) 2>/dev/null)

VL_FLAGS = --timing --assert $(VL_TRACE) -j $(JOBS) \
           --timescale 1ns/1ps --top-module $(TB_TOP) +define+VCD \
           -Wno-fatal -Wno-lint -Wno-style \
           $(DEFINES) $(VL_CXX_PATHS)

# COV=1: the generated --binary main writes the coverage database at the
# end of the run (file name set by +verilator+coverage+file+<name>).
VL_FLAGS += --binary $(if $(filter 1,$(COV)),--coverage)

obj_dir/v%_$(CFG)/V$(TB_TOP): $(SRCS) $(RTL_F) $(TB_F)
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
COV_ARG  = $(if $(filter 1,$(COV)),+verilator+coverage+file+coverage_v$(1).dat)

sim: $(call BIN,$(V))
	$(call BIN,$(V)) $(RUN_ARGS) $(call COV_ARG,$(V)) \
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
	    obj_dir/v$${v}_$(CFG)/V$(TB_TOP) $(RUN_ARGS) +NO_WAVE \
	        $(if $(filter 1,$(COV)),+verilator+coverage+file+coverage_v$$v.dat) > regress/v$$v.log 2>&1; \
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
# Waveform / coverage
# -----------------------------------------------------------------------------
wave:
	@test -f $(WAVE) || (echo "$(WAVE) not found, run 'make sim V=$(V)' first"; exit 1)
	$(SURFER) $(WAVE) &

cov:
	@ls coverage_v*.dat >/dev/null 2>&1 || (echo "no coverage_v*.dat, run with COV=1 first"; exit 1)
	verilator_coverage --write merged.dat coverage_v*.dat
	verilator_coverage --annotate cov_annotated merged.dat
	@echo ">>> annotated sources in cov_annotated/"

check:
	@echo "verilator : $$($(VERILATOR) --version 2>/dev/null || echo 'NOT FOUND on PATH')"
	@echo "surfer    : $$(command -v $(SURFER) || echo 'NOT FOUND on PATH')"
	@echo "waveform  : $(WAVE_FMT)$(if $(LZ4_H), (lz4: $(LZ4_H)), (lz4.h not found: FST unavailable))"
	@echo "TB        : $(TB_TOP) ($(TB_F)), variant $(V)"

clean:
	rm -rf obj_dir regress cov_annotated
	rm -f *.log *.fst *.vcd coverage*.dat merged.dat

help:
	@awk 'NR > 1 && /^# =====/ { exit } NR > 1 { sub(/^# ?/, ""); print }' Makefile

.PHONY: help check compile sim regress lint wave cov clean
