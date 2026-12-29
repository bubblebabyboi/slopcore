## ---- Performance harness (issue #56, docs/PERFORMANCE.md) -----------
# Included by sim/Makefile.
#
#   make -C sim perf [BENCHES="dhrystone ..."] [CONFIG="default inorder fpga"]
#                    [MEM="soc axi"] [JOBS=4] [REPEAT=1] [PERF_OUT=dir]
#                    [VARIANTS="scalar ..."] [MAX_CYCLES=N] [CLOCK_MHZ="62.5 100"]
#
# Builds every benchmark under sw/bench/<name>/ (its Makefile on
# sw/sdk/sdk.mk plus bench.json; BENCHES= selects, default all) once,
# runs it on the testbench of every MEM x CONFIG pair (JOBS runs in
# parallel, each REPEAT times), validates every run (the exit string,
# the bench.json "expect" lines, the SLOP_PERF record and its
# cross-checks; with REPEAT>1 also identical counts across repeats) and
# writes results.json, results.csv and report.md to PERF_OUT. The program is
# tools/benchmarks; it also compares two results and writes other tables.
#
# CONFIG (RTL build; any of):
#   default  the default SoC build: the out-of-order core, I$ of 64 KiB
#            and D$ of 32 KiB, 8 ways each
#   inorder  the in-order core with the same caches. These have it, too:
#   sky130   the sky130hd chip configuration: SRAM macro models with
#            registered reads (SRAM_OREG) and 4 KiB direct-mapped L1s
#            (srammacro family "sky130", SLOP_SOC_PARAMS_SKY130)
#   oreg     SRAM_OREG on the default arrays and cache geometry
#   fpga     the F2 build: SLOP_VRF_OREG and SLOP_FPGA_TIMING (srammacro family "fpga")
# VECTOR=1 or 0: all of them with or without the vector unit (sim/Makefile). The
# variants that are built for vectors are left out without it.
# MEM (testbench + external memory model; deterministic):
#   soc      soc_rtl_tb: memory-bus RAM model, PERF_SOC_ARGS (default a
#            fixed 1-cycle first-beat latency, 1 beat/cycle, always ready)
#   axi      fpga_top_tb: slop_fpga_top through the mbus->AXI4 bridge
#            (64-bit AXI) to the AXI DDR model, PERF_AXI_ARGS (default a
#            fixed 24-cycle AR->R / W->B latency, no R gaps, always
#            ready; the host drains the virtual UART every cycle)
# L2_KIB=1024 puts a second-level cache of that size into the axi testbench
# (PERF_AXI_ARGS="... --no-l2" switches it off).
# ITER=N overrides every bench's "iterations" (quick checks only).
# VARIANTS selects build variants by name (default: every variant of
# every selected bench; a bench with none of them is skipped).
# MAX_CYCLES=N overrides every bench's "max_cycles" simulation limit
# (long runs, e.g. CoreMark at ITER=1000).
# CLOCK_MHZ adds a projected-throughput table at those clocks to
# report.md (simulation cycles; not a hardware measurement).
CONFIG   ?= default
MEM      ?= soc axi
BENCHES  ?=
JOBS     ?= 4
REPEAT   ?= 1
ITER     ?=
VARIANTS ?=
MAX_CYCLES ?=
CLOCK_MHZ ?=
PERF_OUT ?= $(abspath $(ROOT)/build/perf/run$(MDIR))
PERF_SOC_ARGS ?= --mem-lat 1:1 --mem-gap 0 --mem-ready 100
PERF_AXI_ARGS ?= --axi-lat 24:24 --axi-gap 0 --axi-ready 100 --uart-pop 100

# CONFIG -> testbench build suffix (srammacro families, above).
PERF_FAM_default :=
PERF_FAM_inorder := _inorder
PERF_FAM_sky130  := _sky130
PERF_FAM_oreg    := _oreg
PERF_FAM_fpga    := _fpga
PERF_TB_soc      := soc_rtl_tb
PERF_TB_axi      := fpga_top_tb
perf_tb = $(BUILD)/$(PERF_TB_$(1))$(PERF_FAM_$(2))$(if $(filter axi,$(1)),$(L2X))
PERF_TB_FILES := $(sort $(foreach m,$(MEM),$(foreach c,$(CONFIG),$(call perf_tb,$m,$c))))

# FPGA top harness with the in-order core, on the srammacro families, too (the
# other builds have their own rules above).
$(patsubst %,$(BUILD)/fpga_top_tb_%$(L2X),inorder $(filter-out fpga,$(SRAM_MACROS))): $(BUILD)/fpga_top_tb_%$(L2X): \
    $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) $$(SRAM_MOD_$$*) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop_$*$(L2X) --top-module slop_fpga_top $(L2_DEF) \
	  $(INORDER) $(SRAM_DEF_$*) $(SRAM_GEO_$*) $(SRAM_MOD_$*) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)

.PHONY: perf
perf: $(PERF_TB_FILES) $(BUILD)/benchmarks
	cd $(ROOT) && $(abspath $(BUILD)/benchmarks) run out=$(PERF_OUT) benches="$(BENCHES)" variants="$(VARIANTS)" \
	  iterations=$(ITER) max_cycles=$(MAX_CYCLES) jobs=$(JOBS) repeat=$(REPEAT) clock_mhz="$(CLOCK_MHZ)" \
	  riscv_prefix=$(RISCV_PREFIX) vector=$(VECTOR) soc_args="$(PERF_SOC_ARGS)" axi_args="$(PERF_AXI_ARGS)" \
	  $(foreach m,$(MEM),$(foreach c,$(CONFIG),$m:$c=$(abspath $(call perf_tb,$m,$c))))
$(BUILD)/benchmarks: $(wildcard $(ROOT)/tools/benchmarks/*) | $(BUILD)
	$(HOST_CXX) -std=c++17 -O2 -Wall -Wextra -Werror -pthread $(filter %.cpp,$^) -o $@
