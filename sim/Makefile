# Verilator C++ testbenches for the in-house core (issue #18).
# Everything builds and runs on the host: verilator, verilator_coverage,
# and a riscv64 bare-metal gcc (riscv64-unknown-elf- or riscv64-elf-).
#
#   make -C sim            # unit + core tests, prints coverage summary
#   make -C sim coverage   # (re)build the annotated coverage report
#
# Coverage .dat files from every run in this directory's build output
# are merged; the annotated report lands in build/sim/coverage/.

ROOT   := ..
RTL    := $(ROOT)/rtl/core
PKG    := $(RTL)/slop_pkg.sv
# VECTOR=1 builds and tests the core with the vector unit, VECTOR=0 without it, each in a
# folder of its own: build/sim-v1 and build/sim-v0. Whoever does not say it gets the
# default of slop_pkg.sv, in build/sim.
VDIR   := $(if $(filter undefined,$(origin VECTOR)),,-v$(VECTOR))
VECTOR ?= $(shell sed -n 's/^ *localparam int unsigned VECTOR = \([01]\);.*/\1/p' $(PKG))
ifeq ($(filter 0 1,$(VECTOR)),)
$(error VECTOR must be 0 or 1, not "$(VECTOR)")
endif
# MMU=0 builds a physical-address core. Never reuse an Sv39 simulator or
# its test binaries for a bare build, including when VECTOR is implicit.
MMU ?= 1
ifeq ($(MMU),0)
MMU_DEF := +define+SLOP_MMU=0
MDIR := -nommu
.DEFAULT_GOAL := nommu
else ifneq ($(MMU),1)
$(error MMU must be 0 or 1, not "$(MMU)")
endif
DCACHE_KIB ?= 32
ifeq ($(DCACHE_KIB),128)
DCACHE_DEF := +define+SLOP_DCACHE_128
DDIR := -d128
else ifneq ($(DCACHE_KIB),32)
$(error DCACHE_KIB must be 32 or 128)
endif
BUILD  := $(ROOT)/build/sim$(VDIR)$(MDIR)$(DDIR)
OBJ    := $(BUILD)/obj
export SIM_BUILD := $(abspath $(BUILD))
export SIM_MMU := $(MMU)

VERILATOR ?= verilator
# For recipes. The "+" gives the C++ build that Verilator starts a share of the jobs of
# make -j; without it make lets that build run only one compiler at a time. With make -n
# there is none, or make would start Verilator all the same. VERILATOR_CMD is without it;
# a make in a recipe can get the variable with it from the environment.
VERILATOR_CMD := $(subst ^,,$(subst ^+,^,^$(VERILATOR)))
override VERILATOR = $(if $(findstring n,$(filter-out --%,$(firstword -$(MAKEFLAGS)))),,+)$(VERILATOR_CMD)
# Verilator build/verilation jobs; 0 = all cores. CI sets VJOBS=1: Ubuntu's
# Verilator 5.020 intermittently aborts with "attempted to destroy locked
# Thread Pool" when verilating multi-threaded. BJOBS=N keeps that safe and
# still compiles the generated C++ on N cores.
# VM_PARALLEL_BUILDS=1 compiles the files of small models one by one too:
# Verilator would first join them with a Python script (#247).
VJOBS     ?= 0
BJOBS     ?=
# COMPILER=clang (CI) is for the simulators of a whole core or SoC: against GCC it builds them
# in about two thirds of the time, and they are faster, too. The testbenches of single modules
# keep the compiler of the system: many draw two random numbers in one expression, clang draws
# them in another order, and then other cases are tested. ccache needs the same precompiled
# header from every build, so without the time in it.
COMPILER  ?=
COMPILER_clang := --compiler clang -MAKEFLAGS CXX=clang++ -MAKEFLAGS LINK=clang++ \
                  -CFLAGS -Xclang -CFLAGS -fno-pch-timestamp
WHOLE_CORES := core_tb% soc_tb% soc_rtl_tb% fpga_top_tb% fpga_ocl_tb% slop_host_tb%
VJFLAGS    = $(if $(BJOBS),--verilate-jobs 1 --build-jobs $(BJOBS),-j $(VJOBS)) \
             -MAKEFLAGS VM_PARALLEL_BUILDS=1 $(if $(filter $(WHOLE_CORES),$(@F)),$(COMPILER_$(COMPILER)))
# COV=0 builds the testbenches without line and toggle coverage: the same
# checks, many times faster (CI; `make coverage` needs the default COV=1).
# --coverage-user only links the coverage library the testbenches call.
COV       ?= 1
COVFLAGS_1 := --coverage-line --coverage-toggle
COVFLAGS_0 := --coverage-user -O3
# -O2 for the code that runs every cycle only. In -CFLAGS it would also
# reach the run-once setup code (OPT_SLOW), where the coverage tables take
# the compiler minutes to optimize for nothing.
OPTFLAGS  := -MAKEFLAGS OPT_FAST=-O2 -MAKEFLAGS OPT_GLOBAL=-O2
VECTOR_DEF := $(if $(VDIR),+define+SLOP_VECTOR=$(VECTOR)) $(DCACHE_DEF)
# ooo_levels passes preprocessor defines to sv2v, which uses -D.
LEVEL_VECTOR := $(patsubst +define+%,-D%,$(VECTOR_DEF) $(MMU_DEF))
VFLAGS     = --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME \
             $(COVFLAGS_$(COV)) --assert $(VECTOR_DEF) $(MMU_DEF) -I$(RTL) \
             -CFLAGS -std=c++17 $(OPTFLAGS) --Mdir
# The platform harness writes no coverage; build it without the
# (expensive) coverage instrumentation for long OS boots.
VFLAGS_FAST = --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME --assert -O3 $(VECTOR_DEF) $(MMU_DEF) -I$(RTL) \
               -CFLAGS -std=c++17 $(OPTFLAGS) --Mdir
# `included by slop_fpu_pkg.sv and slop_fpu.sv (dependency only)
FPU_INC   := $(RTL)/slop_fpu_ops.svh
# Everything that elaborates slop_cpu also `includes the simulation-only
# performance counters (dependency only).
CPU_INC   := $(FPU_INC) $(RTL)/slop_perf.svh $(RTL)/slop_perf_ooo.svh
# Harness bus timing for the randomized-latency runs (core_tb).
CORE_RAND_ARGS := --mem-lat 1:6 --mem-gap 2 --mem-ready 70

RISCV_PREFIX ?= $(shell command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 \
                  && echo riscv64-unknown-elf- || echo riscv64-elf-)
RISCV_GCC     := $(RISCV_PREFIX)gcc
RISCV_OBJCOPY := $(RISCV_PREFIX)objcopy
SWFLAGS       := -march=rv64imafdc_zba_zbb_zbc_zbs_zcb_zicond_zbkb_zbkx_zkne_zknd_zknh_zicsr_zifencei -mabi=lp64 -nostdlib -T $(ROOT)/sw/core-tests/link.ld \
                 -DSLOP_VECTOR=$(VECTOR) -Werror=undef

# The MMU: the 32 entries, the walker, and the second level of the TLB.
MMU_RTL  := $(RTL)/slop_tlb2.sv $(RTL)/slop_mmu.sv
CORE_RTL := $(PKG) $(RTL)/slop_cache_pkg.sv $(RTL)/slop_regfile.sv \
            $(RTL)/slop_fpregfile.sv $(RTL)/slop_alu.sv \
            $(RTL)/slop_muldiv.sv \
            $(RTL)/slop_muldiv_mc.sv \
            $(RTL)/slop_mul_pipe.sv \
            $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
            $(RTL)/slop_bext_pkg.sv $(RTL)/slop_bext.sv \
            $(RTL)/slop_aes.sv $(RTL)/slop_clmul.sv $(RTL)/slop_crypto_pipe.sv \
            $(RTL)/slop_vregfile.sv \
            $(RTL)/slop_vec_pkg.sv $(RTL)/slop_vec.sv \
            $(RTL)/slop_rvc.sv \
            $(RTL)/slop_decoder.sv \
            $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(MMU_RTL) \
            $(RTL)/slop_bpred.sv $(RTL)/slop_jpred.sv \
            $(RTL)/slop_vlegal.sv $(RTL)/slop_amo.sv $(RTL)/slop_vls.sv $(RTL)/slop_fetch.sv $(RTL)/slop_core.sv
# L1 caches + CPU wrapper (slop_cpu is the harness top).
CACHE_RTL := $(RTL)/slop_cache_pkg.sv $(RTL)/slop_sram_sp.sv \
             $(RTL)/slop_icache.sv $(RTL)/slop_dcache.sv \
             $(RTL)/slop_bus_arb.sv
# slop_cpu with both cores, packages first: the out-of-order one, or with
# $(INORDER) the in-order one. That is the reference for the traces
# (sim/ooo_tests.txt) and what the public F2 image uses.
# The last file is no part of the core: its checks, in every simulation with these files.
OOO_RTL  := $(ROOT)/rtl/ooo
CPU_PKG  := $(PKG) $(RTL)/slop_bext_pkg.sv $(RTL)/slop_cache_pkg.sv $(RTL)/slop_vec_pkg.sv
CPU_RTL  := $(CPU_PKG) \
            $(addprefix $(OOO_RTL)/slop_ooo_,pkg.sv alu.sv branch.sv regfile.sv iq.sv rename.sv exec.sv rob.sv \
              sq.sv slow.sv mem.sv fetch.sv decode.sv vec.sv head.sv pages.sv dcache.sv core.sv) \
            $(filter-out $(CPU_PKG),$(CORE_RTL) $(CACHE_RTL)) $(RTL)/slop_cpu.sv \
            $(ROOT)/tb/sv/slop_ooo_checks.sv
INORDER  := +define+SLOP_INORDER
TESTS    := rv64i_directed rv64m_directed md_directed md_irq_directed md_kill_directed irq_exc_race_directed amo_directed amo_window_directed csr_window_directed mode_edges_directed vec_atomic_directed sc_fp_directed fp_directed fp_stall_directed fp_irq_directed bext_directed crypto_pipe_directed crypto_pipe_results_directed crypto_irq_directed rvc_directed pipeline_directed priv_directed counter_time_directed no_hyp_directed no_vec_directed vec_directed fpvec_directed fpvec_nanbox_directed vfcvt_sew16_directed vec_trap_directed viota_directed viota_cases_directed \
            viota_vstart_directed viota_overlap_directed vstart_illegal_directed \
            vm_directed \
            trap_illegal trap_misalign trap_ecall trap_ebreak \
            trap_store_misalign trap_younger_store trap_younger_csr irq_seip_rmw irq_mip_rmw_variants \
            trap_pa_fetch trap_pa_load \
            smc_fencei_directed amo_cache_directed walk_denied_directed mmio_bypass_directed \
            vm_sfence_cache_directed fp_hold_cache_directed ptw_drop_directed \
            ptw_preempt_directed ptw_preempt_cached_directed ptw_preempt_pmp_directed ptw_preempt_twoload_directed \
            ptw_preempt_b2b_directed ptw_preempt_trapdrop_directed ptw_preempt_sled_directed \
            ptw_ad_store_race_directed ptw_svadu_race_directed ptw_lock_fencei_directed \
            vm_ctx_directed vm_mode_directed page_ask_directed dbit_directed vm_fetch_directed vm_vec_directed vm_satp_fetch_directed \
            vm_irq_directed vm_fetch_fill_directed \
            mem53_wf_sum_directed mem53_wf_ctx_directed mem53_ifault_kind_directed \
            mem53_itlb_remap_directed mem53_ctx_directed mem53_walk_contend_directed \
            vm_ctx_switch_directed fetch_page_directed tlb2_directed \
            vec_vm_directed vec_follow_directed vseg_legal_directed vm_walk_overlap_directed csr_intent_directed vm_stale_fetch_directed \
            pmp_partial_directed pmp_modes_directed pmp_whole64_directed \
            mem53r_vmisal_fault_directed mem53r_vmisal_dbit_directed \
            irq_csr_window_directed irq_csr_window_stall_directed instret_exact_directed irq_ctl_window_directed irq_withdrawn_directed irq_mie_sweep_directed \
            pa56_trap_directed vm_bound_trap_directed vls_io_once_directed vls_pack_directed target_buffer_directed pair_directed block_timer_directed hpm_directed bpred_directed return_stack_directed jpred_directed \
            mem53r_pmpvec_directed mem53r_pmpwalk_directed mem53r_vmisal_directed \
            mem53r_tlbthrash_directed mem53r_vst_ad_directed mem53r_race_directed \
            pipe53_page_hazard_directed pipe53_page_rand_1_directed pipe53_page_rand_2_directed \
            pipe53_page_rand_user_1_directed \
            irq_mie_io_sweep_directed fs_dirty_load_directed fp_flags_directed spec_fetch_io_directed \
            store_buffer_directed shift_directed
TESTS    += write_back_buffer_directed
TESTS    += bpred_irq_directed bpred_long_directed
TESTS    += load_chain_directed store_starved_directed
TESTS    += write_lines_directed
TESTS    += fetch_queue_directed judge_directed verdict_directed
TESTS    += vreserved_directed
TESTS    += vls_mask_fault_directed
TESTS    += spec_walk_io_directed walk_uncached_directed
TESTS    += jump_level_directed
TESTS    += big_pages_directed wait_cycles_directed
TESTS    += icache_index_directed icache_size_directed
TESTS    += spec_load_directed
TESTS    += dcache_index_directed

# A new test gets its own `.PHONY: name` and `all: name` lines next to its rule:
# additions to these two lists collide in every merge.
.PHONY: core-single all alu muldiv muldiv_mc decoder regfile csr csr-desc plic mmu fpu fpu-ds1 bext crypto_pipe bpred rvc vec vec-xinit icache dcache core core-par core-quick core-quick-fpga core-par-fpga core-par-fpga-nocache core-ds1 core-xinit sw coverage clean riscv-tests \
        core-mdcomb srammacro directed-bins \
        axibridge l2cache fpgatop-l2 fpgatop-l2-16 fpgatop-l2-1024 fpgatop-l2-f2 slop-host-l2 fpgatop-quick fpgatop-aes-reset fpgatop-f2-quick fpgatop fpgatop-rvtests fpgatop-hello \
        fpgaocl-quick fpgaocl examples examples-bins crypto-header fpgatop-examples fpgatop-f2-examples \
        crypto-lib crypto-lib-files crypto-lib-secrets
all: alu muldiv muldiv_mc decoder regfile csr plic mmu fpu fpu-ds1 bext crypto_pipe bpred rvc $(if $(filter 1,$(VECTOR)),vec vec-xinit) icache dcache core core-ds1 core-single core-mdcomb core-xinit srammacro axibridge l2cache fpgatop-l2 fpgatop-quick fpgatop-aes-reset fpgatop-f2-quick fpgatop-f2-examples fpgaocl-quick \
     examples crypto-header crypto-lib fpgatop-example-hello fpgatop-example-timer_irq coverage

## ---- Stage gate: upstream riscv-tests (not part of `all`) -------------
# Caches on, seeded random bus latency/gaps/backpressure.
riscv-tests: $(BUILD)/core_tb
	CORE_TB_ARGS="$(CORE_RAND_ARGS)" bash $(ROOT)/sim/run_riscv_tests.sh

## ---- Random programs (#193, #254) -------------------------------------
# The same programs on three builds of the core (or BUILDS), and on Spike with
# SPIKE=path. SEEDS=7 or 1-20, JOBS=4. random-programs fails if some kind of
# instruction or situation never came up. random-directed: the programs written
# by hand. docs/VERIFICATION.md.
RANDOM_SRC := $(wildcard $(ROOT)/tools/random-programs/*.cpp) \
  $(addprefix $(ROOT)/tools/core-model/,trace.cpp predictor.cpp inorder.cpp ooo.cpp)
SPIKE_DIRECTED_BUILDS := $(if $(filter undefined,$(origin BUILDS)),core_tb core_tb_ooo core_tb_ooo_fpga,$(BUILDS))
BUILDS ?= core_tb core_tb_single core_tb_fpga
.PHONY: random-programs random-directed spike-directed test-spike-directed
random-programs: $(BUILD)/random-programs $(addprefix $(BUILD)/,$(BUILDS))
	RISCV_GCC=$(RISCV_GCC) $< seeds=$(or $(SEEDS),1-20) jobs=$(JOBS) out=$(ROOT)/build/random-programs$(VDIR) vector=$(VECTOR) \
	  $(if $(SPIKE),spike=$(SPIKE)) $(filter-out $<,$^)
random-directed: $(BUILD)/random-programs $(addprefix $(BUILD)/,$(BUILDS))
	RISCV_GCC=$(RISCV_GCC) $< seeds=$(or $(SEEDS),1) jobs=$(JOBS) out=$(ROOT)/build/random-directed$(VDIR) vector=$(VECTOR) \
	  $(if $(SPIKE),spike=$(SPIKE)) directed=$(ROOT)/tools/random-programs/directed $(filter-out $<,$^)
# AWS runs three directed seeds per Spike configuration. Run the fixed cases
# once, on seed 1. Order-only keeps the phony target out of the simulator list.
ifneq ($(strip $(SPIKE)),)
ifeq ($(SEEDS),1)
random-directed: | spike-directed
endif
endif
# Existing sw/core-tests cases with a Spike HTIF exit. Include both OOO builds by default.
spike-directed: $(BUILD)/random-programs $(addprefix $(BUILD)/,$(SPIKE_DIRECTED_BUILDS)) | test-spike-directed
	RISCV_GCC=$(RISCV_GCC) $< jobs=$(JOBS) out=$(ROOT)/build/spike-directed$(VDIR) vector=$(VECTOR) \
	  spike=$(SPIKE) core-directed=$(ROOT)/sw/core-tests $(filter-out $<,$^)
test-spike-directed: $(BUILD)/test-spike-directed
	$< $<.trace
$(BUILD)/test-spike-directed: $(addprefix $(ROOT)/tools/random-programs/,test/directed.cpp compare.cpp programs.h) | $(BUILD)
	$(CXX) -std=c++17 -Wall -Wextra $(filter %.cpp,$^) -o $@
$(BUILD)/random-programs: $(RANDOM_SRC) $(wildcard $(ROOT)/tools/random-programs/*.h $(ROOT)/tools/core-model/*.h) | $(BUILD)
	$(CXX) -std=c++17 -O2 -Wall -Wextra -pthread $(RANDOM_SRC) -o $@

## ---- Formal proofs of single units (#193) -----------------------------
# Not part of `all`: needs scripts/install_formal.sh. PROOFS="dcache bpred"
# picks units, JOBS=N runs N steps at a time, LARGE=1 adds the sizes that
# take many minutes, CHANGED=/path/to/list only what reads a file of that list;
# docs/VERIFICATION.md.
FORMAL_TOOLS ?= $(ROOT)/deps/oss-cad-suite
.PHONY: formal-interfaces
formal-interfaces:
	cd $(ROOT) && bash tb/formal/prove_interfaces.sh $(abspath $(FORMAL_TOOLS)) \
	  $(patsubst $(ROOT)/%,%,$(filter $(ROOT)/rtl/%,$(CPU_RTL)))

.PHONY: formal-pick
formal-pick:
	cd $(ROOT) && bash tb/formal/prove_pick.sh $(abspath $(FORMAL_TOOLS))

.PHONY: formal-walk
formal-walk:
	cd $(ROOT) && bash tb/formal/prove_walk.sh $(abspath $(FORMAL_TOOLS)) \
	  $(patsubst $(ROOT)/%,%,$(filter $(ROOT)/rtl/%,$(CPU_RTL)))

.PHONY: formal
# Include the integrated walker proof in the unfiltered full CI job.
# Keep focused unit and changed-file runs scoped to their selections.
ifeq ($(LARGE),1)
ifeq ($(strip $(PROOFS) $(CHANGED)),)
formal: formal-walk
endif
endif
formal: $(BUILD)/formal
	LARGE=$(LARGE) CHANGED=$(CHANGED) $(BUILD)/formal $(ROOT) $(FORMAL_TOOLS) $(BUILD)/../formal $(or $(JOBS),2) $(PROOFS)
$(BUILD)/formal: $(ROOT)/tb/formal/run.cpp | $(BUILD)
	$(CXX) -std=c++17 -O1 -Wall -Wextra -pthread $< -o $@

$(BUILD) $(OBJ):
	mkdir -p $@

## ---- ALU unit test ----------------------------------------------------
$(BUILD)/alu_tb: $(ROOT)/tb/cpp/alu_tb.cpp $(PKG) $(RTL)/slop_alu.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/alu --top-module slop_alu \
	  -o $(abspath $(BUILD)/alu_tb) $(PKG) $(RTL)/slop_alu.sv \
	  $(abspath $(ROOT)/tb/cpp/alu_tb.cpp)

alu: $(BUILD)/alu_tb
	cd $(BUILD) && COV_FILE=cov_alu.dat ./alu_tb

## ---- Muldiv unit test ---------------------------------------------------
$(BUILD)/muldiv_tb: $(ROOT)/tb/cpp/muldiv_tb.cpp $(ROOT)/tb/cpp/muldiv_golden.h \
                    $(RTL)/slop_muldiv.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv --top-module slop_muldiv \
	  -o $(abspath $(BUILD)/muldiv_tb) $(RTL)/slop_muldiv.sv \
	  $(abspath $(ROOT)/tb/cpp/muldiv_tb.cpp)

muldiv: $(BUILD)/muldiv_tb
	cd $(BUILD) && COV_FILE=cov_muldiv.dat ./muldiv_tb

## ---- Multi-cycle muldiv unit test (COMB=0 and the COMB=1 legacy mode) ----
MULDIV_MC_SRC := $(RTL)/slop_muldiv.sv $(RTL)/slop_muldiv_mc.sv
MULDIV_MC_DEP := $(ROOT)/tb/cpp/muldiv_mc_tb.cpp $(ROOT)/tb/cpp/muldiv_golden.h $(MULDIV_MC_SRC)
$(BUILD)/muldiv_mc_tb: $(MULDIV_MC_DEP) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv_mc --top-module slop_muldiv_mc \
	  -o $(abspath $(BUILD)/muldiv_mc_tb) $(MULDIV_MC_SRC) \
	  $(abspath $(ROOT)/tb/cpp/muldiv_mc_tb.cpp)

$(BUILD)/muldiv_mc_comb_tb: $(MULDIV_MC_DEP) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/muldiv_mc_comb --top-module slop_muldiv_mc \
	  -GCOMB=1 -CFLAGS -DMDU_COMB \
	  -o $(abspath $(BUILD)/muldiv_mc_comb_tb) $(MULDIV_MC_SRC) \
	  $(abspath $(ROOT)/tb/cpp/muldiv_mc_tb.cpp)

muldiv_mc: $(BUILD)/muldiv_mc_tb $(BUILD)/muldiv_mc_comb_tb
	cd $(BUILD) && COV_FILE=cov_muldiv_mc.dat ./muldiv_mc_tb
	cd $(BUILD) && COV_FILE=cov_muldiv_mc_comb.dat ./muldiv_mc_comb_tb 100000

# The units that know SLOP_VECTOR are tested with both values, whatever the default is.
# Those called *_novec have no vector unit.
VECTOR_FLAGS = +define+SLOP_VECTOR=$(1) -CFLAGS -DSLOP_VECTOR=$(1) $(filter-out +define+SLOP_VECTOR=%,$(VFLAGS))

## ---- Decoder unit test -------------------------------------------------
$(BUILD)/decoder_tb:       VFLAGS := $(call VECTOR_FLAGS,1)
$(BUILD)/decoder_tb_novec: VFLAGS := $(call VECTOR_FLAGS,0)
$(BUILD)/decoder_tb $(BUILD)/decoder_tb_novec: $(ROOT)/tb/cpp/decoder_tb.cpp $(PKG) $(RTL)/slop_decoder.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$(@F) --top-module slop_decoder \
	  -o $(abspath $@) $(PKG) $(RTL)/slop_decoder.sv $(abspath $<)

decoder: $(BUILD)/decoder_tb $(BUILD)/decoder_tb_novec
	cd $(BUILD) && COV_FILE=cov_decoder.dat ./decoder_tb
	cd $(BUILD) && COV_FILE=nocov_decoder_novec.dat ./decoder_tb_novec

## ---- Register file unit test --------------------------------------------
$(BUILD)/regfile_tb: $(ROOT)/tb/cpp/regfile_tb.cpp $(RTL)/slop_regfile.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/regfile --top-module slop_regfile \
	  -o $(abspath $(BUILD)/regfile_tb) $(RTL)/slop_regfile.sv \
	  $(abspath $(ROOT)/tb/cpp/regfile_tb.cpp)

$(BUILD)/regfile_lvt_tb: $(ROOT)/tb/cpp/regfile_tb.cpp $(RTL)/slop_regfile.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/regfile_lvt --top-module slop_regfile "-GLVT=1'b1" \
	  -o $(abspath $(BUILD)/regfile_lvt_tb) $(RTL)/slop_regfile.sv \
	  $(abspath $(ROOT)/tb/cpp/regfile_tb.cpp)

regfile: $(BUILD)/regfile_tb $(BUILD)/regfile_lvt_tb
	cd $(BUILD) && COV_FILE=cov_regfile.dat ./regfile_tb
	cd $(BUILD) && COV_FILE=cov_regfile_lvt.dat ./regfile_lvt_tb

## ---- CSR / privileged unit test ------------------------------------------
$(BUILD)/csr_tb: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csr --top-module slop_csr \
	  -o $(abspath $(BUILD)/csr_tb) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv \
	  $(abspath $(ROOT)/tb/cpp/csr_tb.cpp)

# FPGA_TIMING form (#53): write-intent read-only check, parallel PMP.
# (1'b1: CI's Verilator 5.020 -Wall rejects a 32-bit 1 for the bit parameter.)
$(BUILD)/csr_tb_fpga: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csr_fpga --top-module slop_csr "-GFPGA_TIMING=1'b1" \
	  -o $(abspath $(BUILD)/csr_tb_fpga) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv \
	  $(abspath $(ROOT)/tb/cpp/csr_tb.cpp)

$(BUILD)/csr_tb_novec: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(call VECTOR_FLAGS,0) $(OBJ)/$(@F) --top-module slop_csr "-GHAS_V=1'b0" \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)

# With the MMU omitted, satp, SUM and ADUE must read back as zero.
$(BUILD)/csr_tb_nommu: $(ROOT)/tb/cpp/csr_tb.cpp $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$(@F) --top-module slop_csr "-GHAS_MMU=1'b0" \
	  -CFLAGS -DSLOP_MMU=0 -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)
.PHONY: csr-nommu
csr: csr-nommu
csr-nommu: $(BUILD)/csr_tb_nommu
	cd $(BUILD) && COV_FILE=nocov_csr_nommu.dat ./csr_tb_nommu

# The RTL against the CSR description (regs/slop_csrs.rdl via csr_desc.h).
CSRDESC_SRC := $(ROOT)/tb/cpp/csr_desc_tb.cpp $(ROOT)/tb/cpp/csr_desc.h $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv
$(BUILD)/csr_desc_tb: $(CSRDESC_SRC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csrdesc --top-module slop_csr \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)
$(BUILD)/csr_desc_tb_fpga: $(CSRDESC_SRC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/csrdesc_fpga --top-module slop_csr "-GFPGA_TIMING=1'b1" \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)

$(BUILD)/csr_desc_tb_novec: $(CSRDESC_SRC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(call VECTOR_FLAGS,0) $(OBJ)/$(@F) --top-module slop_csr "-GHAS_V=1'b0" \
	  -o $(abspath $@) $(RTL)/slop_pmp.sv $(RTL)/slop_csr.sv $(abspath $<)

csr-desc: $(BUILD)/csr_desc_tb $(BUILD)/csr_desc_tb_fpga $(BUILD)/csr_desc_tb_novec
	cd $(BUILD) && COV_FILE=cov_csr_desc.dat ./csr_desc_tb
	cd $(BUILD) && COV_FILE=nocov_csr_desc_novec.dat ./csr_desc_tb_novec
	cd $(BUILD) && COV_FILE=nocov_csr_desc_fpga.dat ./csr_desc_tb_fpga | sed 's/TB PASS.*/& [FPGA_TIMING]/' | tee csr_desc_fpga.log; \
	  grep -q "TB PASS" csr_desc_fpga.log

# Each long run gets a target so make -j can schedule it as soon as its build finishes.
.PHONY: csr-default csr-novec csr-fpga
csr: csr-desc csr-default csr-novec csr-fpga
csr-default: $(BUILD)/csr_tb
	cd $(BUILD) && COV_FILE=cov_csr.dat ./csr_tb
csr-novec: $(BUILD)/csr_tb_novec
	cd $(BUILD) && COV_FILE=nocov_csr_novec.dat ./csr_tb_novec
csr-fpga: $(BUILD)/csr_tb_fpga
	cd $(BUILD) && { COV_FILE=nocov_csr_fpga.dat ./csr_tb_fpga > csr_fpga.log 2>&1 || { cat csr_fpga.log; exit 1; }; } && \
	  tail -1 csr_fpga.log | sed 's/$$/ [FPGA_TIMING]/'

## ---- RTL PLIC unit test (claim arbitration vs a reference model) ----
$(BUILD)/plic_tb: $(ROOT)/tb/cpp/plic_tb.cpp $(ROOT)/rtl/soc/slop_plic.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/plic --top-module slop_plic \
	  -o $(abspath $(BUILD)/plic_tb) $(ROOT)/rtl/soc/slop_plic.sv \
	  $(abspath $(ROOT)/tb/cpp/plic_tb.cpp)

plic: $(BUILD)/plic_tb
	cd $(BUILD) && COV_FILE=cov_plic.dat ./plic_tb

## ---- Second level of the TLB (#177) --------------------------------------
# With 4 sets nearly every page meets others in its set.
$(BUILD)/tlb2_tb_%: $(ROOT)/tb/cpp/tlb2_tb.cpp $(RTL)/slop_tlb2.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/tlb2_$* -GSETS=$* -CFLAGS -DTLB2_SETS=$* \
	  --top-module slop_tlb2 -o $(abspath $@) $(RTL)/slop_tlb2.sv \
	  $(abspath $(ROOT)/tb/cpp/tlb2_tb.cpp)

.PHONY: tlb2
all: tlb2
tlb2: $(BUILD)/tlb2_tb_4 $(BUILD)/tlb2_tb_512
	cd $(BUILD) && COV_FILE=cov_tlb2.dat ./tlb2_tb_4 && COV_FILE=nocov_tlb2.dat ./tlb2_tb_512

## ---- MMU unit test -------------------------------------------------------
$(BUILD)/mmu_tb: $(ROOT)/tb/cpp/mmu_tb.cpp $(MMU_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu --top-module slop_mmu -GTLB2_SETS=512 \
	  -o $(abspath $(BUILD)/mmu_tb) $(MMU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/mmu_tb.cpp)

# FPGA_TIMING form (#53): one-hot port lookups, registered data port.
$(BUILD)/mmu_tb_fpga: $(ROOT)/tb/cpp/mmu_tb.cpp $(MMU_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu_fpga --top-module slop_mmu "-GFPGA_TIMING=1'b1" \
	  -GTLB2_SETS=512 -CFLAGS -DMMU_TB_DREG \
	  -o $(abspath $(BUILD)/mmu_tb_fpga) $(MMU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/mmu_tb.cpp)

# Exercise the page walker with the second level of the TLB disabled.
$(BUILD)/mmu_tb_no_tlb2: $(ROOT)/tb/cpp/mmu_tb.cpp $(MMU_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu_no_tlb2 --top-module slop_mmu -GTLB2_SETS=0 \
	  -o $(abspath $(BUILD)/mmu_tb_no_tlb2) $(MMU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/mmu_tb.cpp)

# Random page tables, accesses and SFENCE.VMA. mmu_random_tb_<sets of the
# second level>_<FPGA_TIMING>.
$(BUILD)/mmu_random_tb_%: $(ROOT)/tb/cpp/mmu_random_tb.cpp $(MMU_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/mmu_random_$* --top-module slop_mmu \
	  -GTLB2_SETS=$(word 1,$(subst _, ,$*)) "-GFPGA_TIMING=1'b$(word 2,$(subst _, ,$*))" \
	  -CFLAGS -DTLB2_SETS=$(word 1,$(subst _, ,$*)) -o $(abspath $@) $(MMU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/mmu_random_tb.cpp)

MMU_RANDOM := 16_0 16_1 0_0
.PHONY: mmu-random $(MMU_RANDOM:%=mmu-random-%)
all: mmu-random
mmu-random: $(MMU_RANDOM:%=mmu-random-%)
$(MMU_RANDOM:%=mmu-random-%): mmu-random-%: $(BUILD)/mmu_random_tb_%
	cd $(BUILD) && COV_FILE=nocov_mmu_random_$*.dat ./mmu_random_tb_$*

mmu: $(BUILD)/mmu_tb $(BUILD)/mmu_tb_fpga $(BUILD)/mmu_tb_no_tlb2
	cd $(BUILD) && COV_FILE=cov_mmu.dat ./mmu_tb
	cd $(BUILD) && COV_FILE=nocov_mmu_no_tlb2.dat ./mmu_tb_no_tlb2
	cd $(BUILD) && { COV_FILE=nocov_mmu_fpga.dat ./mmu_tb_fpga > mmu_fpga.log 2>&1 || { cat mmu_fpga.log; exit 1; }; } && \
	  tail -1 mmu_fpga.log | sed 's/$$/ [FPGA_TIMING]/'

## ---- FPU unit test --------------------------------------------------------
SOFTFLOAT := $(ROOT)/third_party/berkeley-softfloat-3
SF_HOST   := $(ROOT)/build/softfloat-host
$(SF_HOST)/softfloat.a: softfloat-host/Makefile softfloat-host/platform.h
	mkdir -p $(SF_HOST)
	cp softfloat-host/Makefile softfloat-host/platform.h $(SF_HOST)/
	cd $(SF_HOST) && sed -i.bak 's|../../source|../../third_party/berkeley-softfloat-3/source|' Makefile && $(MAKE) -j8
$(BUILD)/fpu_tb: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/fpu --top-module slop_fpu \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

fpu: $(BUILD)/fpu_tb
	cd $(BUILD) && COV_FILE=cov_fpu.dat ./fpu_tb
# Again, short, with random values in every register before the first reset.
	cd $(BUILD) && for s in 1 2 3 4 5 6 7 8; do \
	  ./fpu_tb --n 20 +verilator+rand+reset+2 +verilator+seed+$$s > fpu_xinit.log 2>&1 \
	    || { cat fpu_xinit.log; exit 1; }; \
	  tail -1 fpu_xinit.log | sed "s/^FPU TB PASS/FPU TB PASS [random initial state, seed $$s]/"; \
	done

# Same TB without coverage instrumentation (about 2x faster): for
# long TestFloat vector runs (scripts/testfloat_fpu_l2.sh).
$(BUILD)/fpu_tb_fast: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpu_fast --top-module slop_fpu \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb_fast) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

# Same TB on the FPU_DS_BITS=1 configuration (one div/sqrt step
# per cycle: the shorter-critical-path alternative).
$(BUILD)/fpu_tb_ds1: $(ROOT)/tb/cpp/fpu_tb.cpp $(FPU_INC) \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(SF_HOST)/softfloat.a | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/fpu_ds1 --top-module slop_fpu \
	  +define+SLOP_FPU_DS_BITS=1 -CFLAGS -DFPU_DS_BITS=1 \
	  -CFLAGS "-I$(abspath $(SOFTFLOAT))/source/include -I$(abspath $(SF_HOST))" \
	  -LDFLAGS "$(abspath $(SF_HOST))/softfloat.a" \
	  -o $(abspath $(BUILD)/fpu_tb_ds1) $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(abspath $(ROOT)/tb/cpp/fpu_tb.cpp)

fpu-ds1: $(BUILD)/fpu_tb_ds1
	cd $(BUILD) && COV_FILE=cov_fpu_ds1.dat ./fpu_tb_ds1

## ---- B/crypto unit test ---------------------------------------------------
$(BUILD)/bext_tb: $(ROOT)/tb/cpp/bext_tb.cpp $(ROOT)/tb/cpp/bext_golden.h \
                  $(RTL)/slop_bext_pkg.sv $(RTL)/slop_bext.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/bext --top-module slop_bext \
	  -o $(abspath $(BUILD)/bext_tb) $(RTL)/slop_bext_pkg.sv \
	  $(RTL)/slop_bext.sv \
            $(RTL)/slop_rvc.sv \
	  $(abspath $(ROOT)/tb/cpp/bext_tb.cpp)

bext: $(BUILD)/bext_tb
	cd $(BUILD) && COV_FILE=cov_bext.dat ./bext_tb

## ---- Direction predictor unit test (#180) ---------------------------------
# Against the predictor of the core model, cycle by cycle.
# bpred_16: the same for the out-of-order core (#295). bpred_small: two short-history
# tables with only 32 entries each, to exercise aliasing and replacement.
BPRED_DEP := $(ROOT)/tb/cpp/bpred_tb.cpp $(ROOT)/tools/core-model/bpred.h $(ROOT)/tb/cpp/ooo_window.h \
             $(RTL)/slop_bpred.sv
BPRED_BUILD = $(VERILATOR) $(VFLAGS) $(OBJ)/$(basename $(@F)) \
  -CFLAGS -I$(abspath $(ROOT)/tools/core-model) -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
  --top-module slop_bpred -o $(abspath $@) $(RTL)/slop_bpred.sv $(abspath $<)
$(BUILD)/bpred_tb: $(BPRED_DEP) | $(BUILD) $(OBJ)
	$(BPRED_BUILD)
$(BUILD)/bpred_16_tb: $(BPRED_DEP) | $(BUILD) $(OBJ)
	$(BPRED_BUILD) "-GANY_ORDER=1'b1" -CFLAGS -DANY_ORDER
$(BUILD)/bpred_small_tb: $(BPRED_DEP) | $(BUILD) $(OBJ)
	$(BPRED_BUILD) "-GANY_ORDER=1'b1" -GIW=5 -GTABLES=2 -GTW=8 "-GHISTORY=32'h400b" \
	  -CFLAGS -DANY_ORDER -CFLAGS -DSMALL_BPRED

bpred: $(BUILD)/bpred_tb
	cd $(BUILD) && COV_FILE=cov_bpred.dat ./bpred_tb
.PHONY: bpred_16 bpred_small
all: bpred_16
# The unit job and cache warm-up both select bpred_16. Include the small tables too.
bpred_16: bpred_small
bpred_16 bpred_small: %: $(BUILD)/%_tb
	cd $(BUILD) && COV_FILE=nocov_$@.dat ./$@_tb

## ---- Jump predictor unit test (#182) --------------------------------------
# Against the predictor of the core model, cycle by cycle. jpred_16: the same
# for the out-of-order core (#295).
JPRED_DEP := $(ROOT)/tb/cpp/jpred_tb.cpp $(ROOT)/tools/core-model/jpred.h $(ROOT)/tools/core-model/returns.h \
             $(ROOT)/tb/cpp/ooo_window.h $(RTL)/slop_jpred.sv
JPRED_BUILD = $(VERILATOR) $(VFLAGS) $(OBJ)/$(basename $(@F)) \
  -CFLAGS -I$(abspath $(ROOT)/tools/core-model) -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
  --top-module slop_jpred -o $(abspath $@) $(RTL)/slop_jpred.sv $(abspath $<)
$(BUILD)/jpred_tb: $(JPRED_DEP) | $(BUILD) $(OBJ)
	$(JPRED_BUILD)
$(BUILD)/jpred_16_tb: $(JPRED_DEP) | $(BUILD) $(OBJ)
	$(JPRED_BUILD) "-GANY_ORDER=1'b1" -CFLAGS -DANY_ORDER

.PHONY: jpred jpred_16
all: jpred jpred_16
jpred: $(BUILD)/jpred_tb
	cd $(BUILD) && COV_FILE=cov_jpred.dat ./jpred_tb
jpred_16: $(BUILD)/jpred_16_tb
	cd $(BUILD) && COV_FILE=nocov_jpred_16.dat ./jpred_16_tb

# LUT levels and sizes of the predictors with 16 branches. Block RAMs count like
# registers.
PREDICT_16 := $(addprefix ooo-levels_,bpred_16 jpred_16)
ooo-levels_bpred_16: PREDICT_TOP := slop_bpred
ooo-levels_jpred_16: PREDICT_TOP := slop_jpred
$(PREDICT_16):
	@$(MAKE) -s -C $(ROOT) build/tools/ooo_levels
	@printf '%-9s' $(@:ooo-levels_%=%)
	@$(ROOT)/build/tools/ooo_levels $(PREDICT_TOP) ANY_ORDER=1 $(RTL)/$(PREDICT_TOP).sv
.PHONY: $(PREDICT_16)
ooo-levels: $(PREDICT_16)

CRYPTO_RTL := $(RTL)/slop_bext_pkg.sv $(RTL)/slop_aes.sv $(RTL)/slop_clmul.sv \
              $(RTL)/slop_crypto_pipe.sv
$(BUILD)/crypto_pipe_tb: $(ROOT)/tb/cpp/crypto_pipe_tb.cpp $(ROOT)/tb/cpp/bext_golden.h \
                         $(CRYPTO_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/crypto_pipe --top-module slop_crypto_pipe \
	  -o $(abspath $(BUILD)/crypto_pipe_tb) $(CRYPTO_RTL) \
	  $(abspath $(ROOT)/tb/cpp/crypto_pipe_tb.cpp)
# FPGA_TIMING form (#208): the S-box of AES in block RAM.
$(BUILD)/crypto_pipe_tb_fpga: $(ROOT)/tb/cpp/crypto_pipe_tb.cpp $(ROOT)/tb/cpp/bext_golden.h \
                         $(CRYPTO_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/crypto_pipe_fpga --top-module slop_crypto_pipe "-GFPGA_TIMING=1'b1" \
	  -o $(abspath $(BUILD)/crypto_pipe_tb_fpga) $(CRYPTO_RTL) \
	  $(abspath $(ROOT)/tb/cpp/crypto_pipe_tb.cpp)

crypto_pipe: $(BUILD)/crypto_pipe_tb $(BUILD)/crypto_pipe_tb_fpga
	cd $(BUILD) && COV_FILE=cov_crypto_pipe.dat ./crypto_pipe_tb
	cd $(BUILD) && COV_FILE=nocov_crypto_pipe_fpga.dat ./crypto_pipe_tb_fpga

## ---- The hard circuits of the out-of-order core (#187) --------------------
# One testbench per circuit, built once per size. `make ooo` runs them.
# They test the *_top modules that fpga/scripts/ooo_clock.tcl measures.
# Rename is tested without its registers, because what comes next depends
# on the numbers it gives out.
OOO_TOP_rename := slop_ooo_rename
OOO_FILES_iq := slop_ooo_pkg.sv slop_ooo_iq.sv slop_ooo_iq_top.sv
OOO_FILES_rename := slop_ooo_pkg.sv slop_ooo_rename.sv slop_ooo_rename_top.sv
OOO_FILES_exec := slop_ooo_pkg.sv slop_ooo_alu.sv slop_ooo_branch.sv slop_ooo_regfile.sv \
                  slop_ooo_exec.sv slop_ooo_exec_top.sv
OOO_iq_2      :=   # its sizes are in slop_ooo_pkg.sv
OOO_rename_2  :=   # as above
OOO_exec_2    :=   # as above
OOO_SIZES := iq_2 rename_2 exec_2

# $(1): size, $(2): circuit. OOO_VFLAGS_<size> instead of VFLAGS, if there is one.
define OOO_TEST
$(BUILD)/ooo_$(1)_tb: $(ROOT)/tb/cpp/ooo_$(2)_tb.cpp $(ROOT)/tb/cpp/ooo_tb.h \
                      $(addprefix $(OOO_RTL)/,$(OOO_FILES_$(2))) | $(BUILD) $(OBJ)
	$(VERILATOR) $(or $(OOO_VFLAGS_$(1)),$(VFLAGS)) $(OBJ)/ooo_$(1) --top-module $(or $(OOO_TOP_$(2)),slop_ooo_$(2)_top) \
	  $(addprefix -G,$(OOO_$(1))) $(addprefix -CFLAGS -D,$(OOO_$(1))) \
	  -o $(abspath $(BUILD)/ooo_$(1)_tb) $(addprefix $(OOO_RTL)/,$(OOO_FILES_$(2))) \
	  $(abspath $(ROOT)/tb/cpp/ooo_$(2)_tb.cpp)
ooo_$(1): $(BUILD)/ooo_$(1)_tb
	cd $(BUILD) && COV_FILE=nocov_ooo_$(1).dat ./ooo_$(1)_tb
endef
define OOO_RULE
$(call OOO_TEST,$(1),$(2))
ooo-lint_$(1):
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module slop_ooo_$(2)_top \
	  $(addprefix -G,$(OOO_$(1))) $(addprefix $(OOO_RTL)/,$(OOO_FILES_$(2)))
ooo-list_$(1):
	@echo $(1) slop_ooo_$(2)_top $(OOO_$(1)) $(addprefix rtl/ooo/,$(OOO_FILES_$(2)))
ooo-levels_$(1):
	@$(MAKE) -s -C $(ROOT) build/tools/ooo_levels
	@printf '%-9s' $(1)
	@$(ROOT)/build/tools/ooo_levels slop_ooo_$(2)_top $(OOO_$(1)) $(OOO_LEVELS_$(1)) \
	  $(addprefix $(OOO_RTL)/,$(OOO_FILES_$(2)))
endef
$(foreach s,$(OOO_SIZES),$(eval $(call OOO_RULE,$(s),$(firstword $(subst _, ,$(s))))))
ooo: $(addprefix ooo_,$(OOO_SIZES))
ooo-lint: $(addprefix ooo-lint_,$(OOO_SIZES))
# For fpga/scripts/ooo_clock.tcl: size, top module, parameters, files.
ooo-list: $(addprefix ooo-list_,$(OOO_SIZES))
# LUT levels and sizes with Yosys, minutes for the large ones.
ooo-levels: $(addprefix ooo-levels_,$(OOO_SIZES))
.PHONY: ooo ooo-lint ooo-list ooo-levels
all: ooo

# Reorder buffer (#188). Its size is WINDOW in slop_ooo_pkg.sv; with 24 places
# the ring is not a power of two, as it would be with 48.
OOO_FILES_rob := slop_ooo_pkg.sv slop_ooo_rob.sv slop_ooo_rob_top.sv
OOO_rob_24 := PLACES=24
OOO_rob_32 := PLACES=32
$(foreach s,rob_24 rob_32,$(eval $(call OOO_RULE,$(s),rob)))
.PHONY: ooo_rob_24 ooo_rob_32
ooo: ooo_rob_24 ooo_rob_32
ooo-lint: ooo-lint_rob_24 ooo-lint_rob_32
ooo-list: ooo-list_rob_32
ooo-levels: ooo-levels_rob_32

# Store queue (#191). Its size is NUM_STORES in slop_ooo_pkg.sv; with 6 places
# the ring is not a power of two.
OOO_FILES_sq := slop_ooo_pkg.sv slop_ooo_sq.sv slop_ooo_sq_top.sv
OOO_sq_6 := PLACES=6
OOO_sq_8 := PLACES=8
$(foreach s,sq_6 sq_8,$(eval $(call OOO_RULE,$(s),sq)))
.PHONY: ooo_sq_6 ooo_sq_8
ooo: ooo_sq_6 ooo_sq_8
ooo-lint: ooo-lint_sq_6 ooo-lint_sq_8
ooo-list: ooo-list_sq_8
ooo-levels: ooo-levels_sq_8

# Slow units (#190): the queue with the multiplier, divider and crypto unit.
# slow_fpga: the S-boxes in block RAM, as on the FPGA. ooo_levels cannot read that.
OOO_FILES_slow := slop_ooo_pkg.sv $(addprefix ../core/,slop_bext_pkg.sv slop_aes.sv slop_clmul.sv \
                  slop_crypto_pipe.sv slop_muldiv.sv slop_muldiv_mc.sv slop_mul_pipe.sv) \
                  slop_ooo_slow.sv slop_ooo_slow_top.sv
OOO_slow      := FPGA_TIMING=0
OOO_slow_fpga := FPGA_TIMING=1
$(foreach s,slow slow_fpga,$(eval $(call OOO_RULE,$(s),slow)))
$(BUILD)/ooo_slow_tb $(BUILD)/ooo_slow_fpga_tb: $(addprefix $(ROOT)/tb/cpp/,bext_golden.h muldiv_golden.h)
.PHONY: ooo_slow ooo_slow_fpga
ooo: ooo_slow ooo_slow_fpga
ooo-lint: ooo-lint_slow ooo-lint_slow_fpga
ooo-list: ooo-list_slow_fpga
ooo-levels: ooo-levels_slow

# Memory queue and load pipe (#191), with LINES_EARLY of slop_ooo_pkg.sv off and
# on. Tested without the registers around it, because what comes next depends on
# what it says.
OOO_TOP_mem := slop_ooo_mem
OOO_FILES_mem := slop_ooo_pkg.sv slop_ooo_mem.sv slop_ooo_mem_top.sv
OOO_mem_late := EARLY=0
OOO_mem_early := EARLY=1
$(foreach s,mem_late mem_early,$(eval $(call OOO_RULE,$(s),mem)))
.PHONY: ooo_mem_late ooo_mem_early
ooo: ooo_mem_late ooo_mem_early
ooo-lint: ooo-lint_mem_late ooo-lint_mem_early
ooo-list: ooo-list_mem_early
ooo-levels: ooo-levels_mem_early

# The same testbench with the real store queue (#191) behind the load pipe.
OOO_TOP_pair := slop_ooo_pair
OOO_FILES_pair := slop_ooo_pkg.sv slop_ooo_mem.sv slop_ooo_sq.sv ../../tb/sv/slop_ooo_pair.sv
OOO_pair := EARLY=1
$(eval $(call OOO_RULE,pair,pair))
$(BUILD)/ooo_pair_tb: $(ROOT)/tb/cpp/ooo_mem_tb.cpp
.PHONY: ooo_pair
ooo: ooo_pair

# Data cache with hits under a miss (#191, #178), tested without the registers around
# it. Small ones, so that lines fight for their places all the time.
OOO_TOP_dcache := slop_ooo_dcache_harness
OOO_FILES_dcache := ../core/slop_cache_pkg.sv slop_ooo_pkg.sv slop_ooo_dcache.sv slop_ooo_dcache_top.sv \
                    ../../tb/sv/slop_ooo_dcache_harness.sv
OOO_dcache_2 := SETS=2 WAYS=2 PART=2
OOO_dcache_4 := SETS=4 WAYS=4 PART=3
OOO_dcache_8 := SETS=64 WAYS=8 PART=8
OOO_dcache_128 := SETS=256 WAYS=8 PART=8
OOO_dcache_128_compact := $(OOO_dcache_128) C1_PA_BITS=37
DCACHE_SIZES := dcache_2 dcache_4 dcache_8 dcache_128
DCACHE_TESTS := $(DCACHE_SIZES) $(addsuffix _copy,$(DCACHE_SIZES)) dcache_128_compact
$(eval $(call OOO_TEST,dcache_128_compact,dcache))
$(foreach s,$(DCACHE_SIZES),$(eval $(call OOO_RULE,$(s),dcache)))
# The optional predictor gets its own test binaries. Measure clocks on the default circuit.
$(foreach s,$(DCACHE_SIZES),\
  $(eval OOO_$(s)_copy := $(OOO_$(s))) \
  $(eval OOO_VFLAGS_$(s)_copy := +define+SLOP_DCACHE_COPY -CFLAGS -DSLOP_DCACHE_COPY $(VFLAGS)) \
  $(eval $(call OOO_TEST,$(s)_copy,dcache)))
$(addprefix $(BUILD)/ooo_,$(addsuffix _tb,$(DCACHE_TESTS))): $(ROOT)/tb/cpp/mbus_model.h
.PHONY: $(addprefix ooo_,$(DCACHE_TESTS))
ooo: $(addprefix ooo_,$(DCACHE_TESTS))
ooo-lint: $(addprefix ooo-lint_,$(DCACHE_SIZES))
ooo-list: ooo-list_dcache_8
ooo-levels: ooo-levels_dcache_8
# The way of a load through the blocks: how long the joined paths are.
OOO_FILES_load := ../core/slop_cache_pkg.sv $(addprefix slop_ooo_,pkg.sv alu.sv branch.sv regfile.sv iq.sv \
                    exec.sv mem.sv sq.sv dcache.sv load_top.sv)
$(eval $(call OOO_RULE,load,load))
ooo-lint: ooo-lint_load
ooo-levels: ooo-levels_load

# Decode (#188, #192), around slop_decoder. slop_rvc is only for the test.
OOO_FILES_decode := ../core/slop_pkg.sv ../core/slop_bext_pkg.sv slop_ooo_pkg.sv ../core/slop_decoder.sv \
                    ../core/slop_rvc.sv slop_ooo_decode.sv slop_ooo_decode_top.sv
OOO_VFLAGS_decode       := $(call VECTOR_FLAGS,1)
OOO_VFLAGS_decode_novec := $(call VECTOR_FLAGS,0)
OOO_LEVELS_decode       := $(LEVEL_VECTOR)
OOO_LEVELS_decode_novec := -DSLOP_VECTOR=0
$(foreach s,decode decode_novec,$(eval $(call OOO_RULE,$(s),decode)))
.PHONY: ooo_decode ooo_decode_novec
ooo: ooo_decode ooo_decode_novec
ooo-lint: ooo-lint_decode
ooo-list: ooo-list_decode
ooo-levels: ooo-levels_decode

# The front end (#155, #181). fetch_small: with so few places and tag bits that the
# tables say wrong things all the time.
OOO_TOP_fetch := slop_ooo_fetch
OOO_FILES_fetch := ../core/slop_pkg.sv ../core/slop_cache_pkg.sv slop_ooo_pkg.sv ../core/slop_rvc.sv \
                   ../core/slop_bpred.sv ../core/slop_jpred.sv slop_ooo_fetch.sv slop_ooo_fetch_top.sv
OOO_fetch := NEAR=256
OOO_fetch_small := NEAR=32 FAR=64 TAG=1 PAGES=2
$(foreach s,fetch fetch_small,$(eval $(call OOO_RULE,$(s),fetch)))
$(BUILD)/ooo_fetch_tb $(BUILD)/ooo_fetch_small_tb: $(ROOT)/tb/cpp/ooo_window.h
$(BUILD)/ooo_fetch_tb $(BUILD)/ooo_fetch_small_tb: VFLAGS := +define+SLOP_RANDOM_TABLES $(VFLAGS)
.PHONY: ooo_fetch ooo_fetch_small
ooo: ooo_fetch ooo_fetch_small
ooo-lint: ooo-lint_fetch ooo-lint_fetch_small
ooo-list: ooo-list_fetch
ooo-levels: ooo-levels_fetch

# A chain of N additions takes N cycles (#190): the ALU queues with the registers
# and ALUs behind them.
OOO_TOP_chain := slop_ooo_chain
OOO_FILES_chain := slop_ooo_pkg.sv slop_ooo_iq.sv slop_ooo_alu.sv slop_ooo_branch.sv slop_ooo_regfile.sv \
                   slop_ooo_exec.sv ../../tb/sv/slop_ooo_chain.sv
$(eval $(call OOO_RULE,chain,chain))
.PHONY: ooo_chain
ooo: ooo_chain

# The default directed suites include programs that require virtual memory.
# Test the physical-address option on both cores and both timing configurations.
.PHONY: nommu
ifeq ($(MMU),0)
BARE_TESTS := no_mmu_directed pa56_trap_directed pmp_partial_directed \
              rv64i_directed rv64m_directed amo_directed $(if $(filter 1,$(VECTOR)),pmp_whole64_directed)
BARE_TBS := core_tb_ooo core_tb_ooo_fpga core_tb core_tb_fpga
nommu: $(addprefix $(BUILD)/,$(BARE_TBS) $(addsuffix .bin,$(BARE_TESTS)))
	set -e; cd $(BUILD); \
	for tb in $(BARE_TBS); do \
	  for test in $(BARE_TESTS); do \
	    ./$$tb $$test.bin $(CORE_RAND_ARGS) --mem-seed 178; \
	    ./$$tb $$test.bin --no-cache; \
	  done; \
	  echo "Bare core tests passed on $$tb (VECTOR=$(VECTOR))"; \
	done
else
nommu:
	$(MAKE) MMU=0 nommu
endif

# The whole out-of-order core (#188). core_tb_ooo_fpga and soc_rtl_tb_ooo_fpga have
# the structures of the FPGA build.
OOO_DEF = $(if $(filter %_ooo_fpga,$@),$(SRAM_DEF_fpga))
$(BUILD)/core_tb_ooo $(BUILD)/core_tb_ooo_fpga: $(BUILD)/core_tb_%: $(ROOT)/tb/cpp/core_tb.cpp \
    $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_$* --top-module slop_cpu +define+SLOP_COMMIT_TRACE \
	  $(OOO_DEF) "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)
ooo-lint_core:
	for v in 0 1; do \
	  lint="$(VERILATOR_CMD) $(DCACHE_DEF) --lint-only -Wall -Wno-DECLFILENAME -I$(RTL) +define+SLOP_VECTOR=$$v" && \
	  $$lint --top-module slop_cpu $(CPU_RTL) && \
	  $$lint --top-module slop_cpu $(SRAM_DEF_fpga) $(CPU_RTL) && \
	  $$lint -Wno-UNUSEDSIGNAL --top-module slop_cpu +define+SYNTHESIS $(SRAM_DEF_fpga) $(CPU_RTL) && \
	  $$lint --top-module slop_fpga_top $(SRAM_DEF_fpga) $(FPGA_RTL) || exit 1; \
	done
.PHONY: ooo-lint_core
ooo-lint: ooo-lint_core
# Remove both translation units from the source list. The normal build must
# fail without them, otherwise this lint could be passing through -I search.
.PHONY: lint-nommu
ooo-lint: lint-nommu
lint-nommu:
	@set -e; lint="$(VERILATOR_CMD) $(DCACHE_DEF) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL --relative-includes --top-module slop_cpu"; \
	  files="+define+SYNTHESIS $(filter-out $(MMU_RTL),$(CPU_RTL))"; \
	  for core in '' '$(INORDER)'; do \
	    $$lint +define+SLOP_MMU=0 $$core $$files; \
	    $$lint +define+SLOP_MMU=0 +define+SLOP_VECTOR=1 $$core $(SRAM_DEF_fpga) $$files; \
	    $$lint $$core $$files 2>&1 | grep "Cannot find file containing module: 'slop_mmu'"; \
	  done
# With SLOP_VECTOR=0 nothing of the vector unit may be left. This lint does not get its files,
# so a module that the core still has is missing. (-I would find it, hence --relative-includes.)
# With SLOP_VECTOR=1 the same lint has to miss the unit, or it proves nothing.
VECTOR_FILES := $(filter-out %_pkg.sv,$(filter $(RTL)/slop_v%.sv $(OOO_RTL)/slop_ooo_v%.sv,$(CPU_RTL)))
ooo-lint_novec:
	@echo "SLOP_VECTOR=0 without $(notdir $(VECTOR_FILES))"
	@lint="$(VERILATOR_CMD) $(DCACHE_DEF) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL --relative-includes --top-module slop_cpu"; \
	  files="+define+SYNTHESIS $(filter-out $(VECTOR_FILES),$(CPU_RTL))"; \
	  $$lint +define+SLOP_VECTOR=0 $$files && $$lint +define+SLOP_VECTOR=0 $(SRAM_DEF_fpga) $$files && \
	  $$lint +define+SLOP_VECTOR=1 $$files 2>&1 | grep "Cannot find file containing module: 'slop_ooo_vec'"
.PHONY: ooo-lint_novec
ooo-lint: ooo-lint_novec
OOO_HEAD_RTL := $(PKG) $(RTL)/slop_vec_pkg.sv $(OOO_RTL)/slop_ooo_pkg.sv $(RTL)/slop_cache_pkg.sv $(RTL)/slop_amo.sv $(RTL)/slop_vlegal.sv \
                $(OOO_RTL)/slop_ooo_head.sv
ooo-levels_core:
	@$(MAKE) -s -C $(ROOT) build/tools/ooo_levels
	@$(ROOT)/build/tools/ooo_levels slop_ooo_head $(LEVEL_VECTOR) $(OOO_HEAD_RTL)
.PHONY: ooo-levels_core
ooo-levels: ooo-levels_core
# The FPU, which the head and the vector unit share. With an explicit VECTOR,
# match u_fpu in slop_ooo_core. Otherwise measure the standalone FPU as before.
ooo-levels_fpu:
	@$(MAKE) -s -C $(ROOT) build/tools/ooo_levels
	@$(ROOT)/build/tools/ooo_levels slop_fpu $(if $(VDIR),STREAM=$(VECTOR)) -I$(RTL) $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv
.PHONY: ooo-levels_fpu
ooo-levels: ooo-levels_fpu
# The whole core with the settings of the FPGA, about 20 minutes. LIST=9 also lists the longest
# path between any two registers, if it has 9 levels or more, with the blocks on the way.
ooo-levels_cpu:
	@$(MAKE) -s -C $(ROOT) build/tools/ooo_levels
	@$(ROOT)/build/tools/ooo_levels slop_cpu $(LEVEL_VECTOR) -I$(RTL) -DSLOP_FPGA_TIMING -DSLOP_VRF_OREG \
	  $(if $(LIST),--list=$(LIST) --blocks --depth) $(CPU_RTL)
.PHONY: ooo-levels_cpu
# All that this core passes, against the in-order one (sim/ooo_tests.txt), and random programs.
# +slop_slower=<slower_t in hex>: 00, the default, lets everything into the window;
# ff runs every instruction alone; 1f lets loads and stores into the window; 80 is 00
# without the early wakeup of loads.
.PHONY: ooo-core ooo-riscv-elfs ooo-riscv-tests ooo-alone ooo-open ooo-fpga ooo-random
ooo-core: ooo-alone ooo-open ooo-fpga ooo-random
ooo-riscv-elfs:
	BUILD_ONLY=1 bash $(ROOT)/sim/run_riscv_tests.sh
ooo-riscv-tests: $(BUILD)/core_tb_ooo ooo-riscv-elfs
	CORE_TB=$(SIM_BUILD)/core_tb_ooo bash $(ROOT)/sim/run_riscv_tests.sh
ooo-alone ooo-open: ooo-riscv-tests
# ooo-open also checks that the parts of the lists (PART=1/4) are together the whole lists.
.PHONY: ooo-parts-test
ooo-open: ooo-parts-test
ooo-parts-test:
	bash $(ROOT)/sim/test_run_ooo.sh
ooo-alone ooo-open ooo-fpga: ooo-riscv-elfs directed-bins $(BUILD)/core_tb
ooo-alone:
	CORE_TB=./core_tb_ooo JOBS=$(JOBS) bash run_ooo.sh alone +slop_slower=ff
ooo-open:
	CORE_TB=./core_tb_ooo JOBS=$(JOBS) bash run_ooo.sh open $(CORE_RAND_ARGS)
ooo-fpga: $(BUILD)/core_tb_ooo_fpga
	CORE_TB=./core_tb_ooo_fpga JOBS=$(JOBS) bash run_ooo.sh fpga $(CORE_RAND_ARGS) \
	  +slop_slower_random +verilator+seed+1
# Only the programs that use the vector unit. A pull request runs this with VECTOR=1, and
# everything else with VECTOR=0.
.PHONY: ooo-vector
ooo-vector: directed-bins $(addprefix $(BUILD)/,core_tb core_tb_ooo core_tb_ooo_fpga)
	ONLY=vector CORE_TB=./core_tb_ooo JOBS=$(JOBS) bash run_ooo.sh vector $(CORE_RAND_ARGS)
	ONLY=vector CORE_TB=./core_tb_ooo_fpga JOBS=$(JOBS) bash run_ooo.sh vector-fpga $(CORE_RAND_ARGS) \
	  +slop_slower_random +verilator+seed+1
ooo-random: $(addprefix $(BUILD)/,core_tb core_tb_ooo core_tb_ooo_fpga random-programs)
	RISCV_GCC=$(RISCV_GCC) $(BUILD)/random-programs seeds=$(or $(SEEDS),1-10) jobs=$(or $(JOBS),2) \
	  out=$(ROOT)/build/random-ooo$(VDIR) vector=$(VECTOR) $(BUILD)/core_tb "$(BUILD)/core_tb_ooo +slop_slower=ff" "$(BUILD)/core_tb_ooo +slop_slower=1f" \
	  $(BUILD)/core_tb_ooo $(BUILD)/core_tb_ooo_fpga

## ---- RVC decompressor unit test --------------------------------------------
$(BUILD)/rvc_tb: $(ROOT)/tb/cpp/rvc_tb.cpp $(RTL)/slop_rvc.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/rvc --top-module slop_rvc \
	  -o $(abspath $(BUILD)/rvc_tb) $(RTL)/slop_rvc.sv \
	  $(abspath $(ROOT)/tb/cpp/rvc_tb.cpp)

rvc: $(BUILD)/rvc_tb
	cd $(BUILD) && COV_FILE=cov_rvc.dat ./rvc_tb

## ---- Vector unit test ------------------------------------------------------
# Harness = slop_vec + banked slop_vregfile + TB backdoor.
$(BUILD)/vec_tb: $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) \
                 $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
                 $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/vec --top-module slop_vec_harness \
	  -o $(abspath $(BUILD)/vec_tb) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

vec: $(BUILD)/vec_tb
	cd $(BUILD) && COV_FILE=cov_vec.dat ./vec_tb

# Same harness with randomized initial state (--x-initial unique,
# +verilator+rand+reset+2): the simulation cross-checks must stay
# quiet until reset. Short runs; seeds 1, 2 and 4 each fired a
# cross-check at time 0 before the reset gating. No coverage.
$(BUILD)/vec_tb_xinit: $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) \
                 $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
                 $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv | $(BUILD) $(OBJ)
	$(VERILATOR) --cc --exe --build $(VJFLAGS) -Wall -Wno-DECLFILENAME --assert --coverage-line \
	  --x-initial unique -I$(RTL) -CFLAGS "-std=c++17 -O2" \
	  --Mdir $(OBJ)/vec_xinit --top-module slop_vec_harness \
	  -o $(abspath $(BUILD)/vec_tb_xinit) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

vec-xinit: $(BUILD)/vec_tb_xinit
	cd $(BUILD) && for s in 1 2 4; do \
	  ./vec_tb_xinit 20 +verilator+rand+reset+2 +verilator+seed+$$s > vec_xinit.log 2>&1 \
	    || { cat vec_xinit.log; exit 1; }; \
	  tail -1 vec_xinit.log | sed "s/^VEC TB PASS/VEC TB PASS [random initial state, seed $$s]/"; \
	done

## ---- L1 cache unit tests ----------------------------------------------
# Small geometry (4 sets of 32 B lines) so the random streams hit every
# miss/evict/write-back path constantly, with 1, 2, 4 and 8 ways; two
# cacheable windows with I/O around them. cache_tb_rule: cache, name of the
# build, ways, defines. srammacro runs the _oreg and _fpga builds.
CACHE_TB_G := -GSETS=4 -GLINE_BYTES=32 \
              "-GC0_BASE=64'h1000" "-GC0_SIZE=64'h2000" \
              "-GC1_BASE=64'h0080000000000000" "-GC1_SIZE=64'h0080000000000000"
CACHE_TB_WAYS := 1 2 4 8
define cache_tb_rule
$(BUILD)/$(1)_tb$(2)_w$(3): $(ROOT)/tb/cpp/$(1)_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CACHE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$(1)$(2)_w$(3) --top-module slop_$(1) $(CACHE_TB_G) -GWAYS=$(3) $(4) \
	  -CFLAGS "-I$(abspath $(ROOT)/tb/cpp) -DWAYS=$(3)" \
	  -o $(abspath $(BUILD))/$(1)_tb$(2)_w$(3) $(CACHE_RTL) \
	  $(abspath $(ROOT)/tb/cpp/$(1)_tb.cpp)
endef
$(foreach c,icache dcache,$(foreach w,$(CACHE_TB_WAYS),\
  $(eval $(call cache_tb_rule,$(c),,$(w),)) \
  $(eval $(call cache_tb_rule,$(c),_oreg,$(w),+define+SLOP_SRAM_OREG)) \
  $(eval $(call cache_tb_rule,$(c),_fpga,$(w),+define+SLOP_FPGA_TIMING))))

icache dcache: %: $(foreach w,$(CACHE_TB_WAYS),$(BUILD)/%_tb_w$(w))
	cd $(BUILD) && for w in $(CACHE_TB_WAYS); do COV_FILE=cov_$*_w$$w.dat ./$*_tb_w$$w || exit 1; done

# The instruction cache in the size of the core, and with the structures of the FPGA.
IC_PARAM = $(shell sed -n "s/.* IC_$(1) = \([0-9]*\),.*/\1/p" $(RTL)/slop_cpu.sv)
IC_LINE := 64
$(BUILD)/icache_tb_core $(BUILD)/icache_tb_core_fpga: $(ROOT)/tb/cpp/icache_tb.cpp $(ROOT)/tb/cpp/mbus_model.h \
    $(CACHE_RTL) $(RTL)/slop_cpu.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/$(@F) --top-module slop_icache $(if $(filter %_fpga,$@),$(SRAM_DEF_fpga)) \
	  -GSETS=$(call IC_PARAM,SETS) -GWAYS=$(call IC_PARAM,WAYS) -GLINE_BYTES=$(IC_LINE) \
	  "-GC0_BASE=64'h1000" "-GC0_SIZE=64'd$$((64 * $(call IC_PARAM,SETS) * $(IC_LINE)))" \
	  "-GC1_BASE=64'h0080000000000000" "-GC1_SIZE=64'h0080000000000000" \
	  -CFLAGS "-I$(abspath $(ROOT)/tb/cpp) -DSETS=$(call IC_PARAM,SETS) -DWAYS=$(call IC_PARAM,WAYS) -DLINE_BYTES=$(IC_LINE)" \
	  -o $(abspath $@) $(CACHE_RTL) $(abspath $(ROOT)/tb/cpp/icache_tb.cpp)
.PHONY: icache_core
icache: icache_core
icache_core: $(BUILD)/icache_tb_core $(BUILD)/icache_tb_core_fpga
	cd $(BUILD) && for b in core core_fpga; do COV_FILE=nocov_icache_$$b.dat ./icache_tb_$$b || exit 1; done

## ---- Core harness + directed software ---------------------------------
# core_tb and its versions core_tb_... have the in-order core, the reference of
# every comparison. core_tb_ooo and core_tb_ooo_fpga have the other one.
# core_tb cacheability: [0, 0x1000_0000) (directed tests at PA 0)
# plus the default DRAM window at 0x8000_0000 (ELF tests).
# SLOP_COMMIT_TRACE: the core's sim-only retire trace reads
# +slop_trace=FILE (docs/VERIFICATION.md).
$(BUILD)/core_tb: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core --top-module slop_cpu $(INORDER) +define+SLOP_COMMIT_TRACE \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

## ---- SoC platform harness (Linux/OpenSBI boot, issue #21) --------------
# The RAM of soc_tb and soc_rtl_tb (kRamSize there). Only that is cacheable
# (#276); ROM/CLINT/PLIC/UART are I/O.
SOC_RAM := 64'h8000000
$(BUILD)/soc_tb: $(ROOT)/tb/cpp/soc_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/soc --top-module slop_cpu "-GC0_SIZE=$(SOC_RAM)" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/soc_tb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_tb.cpp)

$(ROOT)/build/linux/boot_stub.bin: $(ROOT)/sw/linux/boot_stub.S
	mkdir -p $(ROOT)/build/linux
	$(RISCV_GCC) -march=rv64imac -mabi=lp64 -nostdlib -Wl,-Ttext=0x1000 $< -o $(ROOT)/build/linux/boot_stub.elf
	$(RISCV_OBJCOPY) -O binary $(ROOT)/build/linux/boot_stub.elf $@

$(ROOT)/build/linux/s_hello.bin: $(ROOT)/sw/linux/s_hello.S
	mkdir -p $(ROOT)/build/linux
	$(RISCV_GCC) -march=rv64imac -mabi=lp64 -nostdlib -Wl,-Ttext=0x80200000 $< -o $(ROOT)/build/linux/s_hello.elf
	$(RISCV_OBJCOPY) -O binary $(ROOT)/build/linux/s_hello.elf $@

soc: $(BUILD)/soc_tb $(ROOT)/build/linux/boot_stub.bin $(ROOT)/build/linux/s_hello.bin

## ---- RTL SoC harness (synthesizable SoC, issue #4) ---------------------
SOCDIR    := $(ROOT)/rtl/soc
SOC_RTL   := $(CPU_RTL) \
             $(SOCDIR)/slop_clint.sv $(SOCDIR)/slop_plic.sv \
             $(SOCDIR)/slop_uart16550.sv \
             $(SOCDIR)/slop_bootrom.sv \
             $(SOCDIR)/slop_test_finisher.sv \
             $(SOCDIR)/slop_rtc_goldfish.sv \
             $(SOCDIR)/slop_soc_fabric.sv \
             $(SOCDIR)/slop_soc_top.sv
# Absolute: recipes below cd into $(BUILD), where ROOT-relative paths break.
SOCFW     := $(abspath $(ROOT)/build/soc-tests)

# Long firmware runs: no coverage instrumentation (as soc_tb). With the retire
# trace (+slop_trace=FILE). soc_rtl_tb_inorder and the memory variants
# below (including soc_rtl_tb_fpga) have the in-order core.
$(BUILD)/soc_rtl_tb $(BUILD)/soc_rtl_tb_ooo_fpga: $(BUILD)/%: \
    $(ROOT)/tb/cpp/soc_rtl_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(SOC_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/$* --top-module slop_soc_top +define+SLOP_COMMIT_TRACE \
	  $(OOO_DEF) "-GRAM_CACHE_SIZE=$(SOC_RAM)" -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(SOC_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_rtl_tb.cpp)

# cpu_soc_test: SHA-256, AES-128 and X25519 on the CPU, known answers.
$(SOCFW)/cpu_soc_test.bin: $(ROOT)/sw/soc-tests/cpu_soc_test.c \
		$(ROOT)/sw/sdk/include/slop_crypto.h \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/soc-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc_zkne_zknd_zknh -mabi=lp64 -mcmodel=medany \
	  -I$(ROOT)/sw/sdk/include -nostdlib -ffreestanding -fno-builtin -O2 -mstrict-align \
	  -fno-tree-loop-distribute-patterns \
	  -T $(ROOT)/sw/soc-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/cpu_soc_test.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/cpu_soc_test.elf $@

# SOCRTL_ARGS=--no-cache runs it with the L1 caches off.
SOCRTL_ARGS ?=
socrtl: $(BUILD)/soc_rtl_tb $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && ./soc_rtl_tb 50000000 $(CORE_RAND_ARGS) $(SOCRTL_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin \
	  --exit-string "SOC CPU PASS"

# Both ends of the RAM (#276): the first and the last byte are cached, the
# bytes next to them are not.
.PHONY: socrtl-ram-range
all: socrtl-ram-range
RAM_RANGE = --load 0x80000000=$(SOCFW)/ram_range_test.bin \
	  --exit-string "RAM RANGE PASS" --fail-string "RAM RANGE FAIL"
socrtl-ram-range: $(BUILD)/soc_rtl_tb $(SOCFW)/ram_range_test.bin
	cd $(BUILD) && ./soc_rtl_tb 1000000 $(CORE_RAND_ARGS) $(RAM_RANGE)

## ---- SDK example programs (sw/examples, sw/sdk) -----------------------
# Each example is self-checking and ends with "SLOP TEST PASS <name>"
# or "SLOP TEST FAIL <name>: ..." (docs/PROGRAMMING.md). `examples`
# builds every one through its own Makefile (sw/sdk/sdk.mk, output in
# build/examples/<name>/) and runs it on soc_rtl_tb (default SoC
# build, caches on, randomized memory latency) to its PASS line; a FAIL
# line, a trap or EXAMPLE_MAX_CYCLES without PASS fails the target.
# Independent per-example targets, so `make -j` runs them in parallel.
# Logs: build/examples/<name>.log.
EXAMPLES     := hello timer_irq sha256 aes crypto_instr $(if $(filter 1,$(VECTOR)),vector_dot) fp_math block_timer event_counters
# Examples that need the F2 memory map (DDR4 64 GiB + HBM 16 GiB): built
# by examples-bins, run on fpga_top_tb_f2 (fpgatop-f2-examples), not on
# the 128 MiB window of soc_rtl_tb / fpga_top_tb.
F2_EXAMPLES  := hbm_touch
EXDIR        := $(abspath $(ROOT)/build/examples$(VDIR))
EXAMPLE_MAX_CYCLES ?= 60000000
EXAMPLES_ARGS ?= $(CORE_RAND_ARGS)

# Always delegate to the example's Makefile (it knows its sources and
# rebuilds only when something changed). With VECTOR=0 it also checks that no
# vector instruction is in the program.
.PHONY: $(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES)) $(addprefix example-,$(EXAMPLES)) \
        $(addprefix fpgatop-example-,$(EXAMPLES)) $(addprefix fpgatop-f2-example-,$(F2_EXAMPLES))
$(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES)): example-bin-%: | $(EXDIR)
	@$(MAKE) --no-print-directory -s -C $(ROOT)/sw/examples/$* OUT=$(EXDIR)/$* VECTOR=$(VECTOR) \
	  RISCV_PREFIX=$(RISCV_PREFIX) > $(EXDIR)/$*.build.log 2>&1 || \
	  { cat $(EXDIR)/$*.build.log; exit 1; }
$(EXDIR):
	mkdir -p $@
examples-bins: $(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES))

$(addprefix example-,$(EXAMPLES)): example-%: example-bin-% $(BUILD)/soc_rtl_tb
	@start=$$(date +%s); \
	if $(BUILD)/soc_rtl_tb $(EXAMPLE_MAX_CYCLES) $(EXAMPLES_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.log 2>&1; then \
	  echo "EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.log; echo "EXAMPLE FAIL $* (log: $(EXDIR)/$*.log)"; exit 1; \
	fi

# Both SDK CI lanes already run examples. Also compile the installed copies
# outside the source tree, including the F2-only program.
.PHONY: sdk-install-check
sdk-install-check:
	bash $(ROOT)/sw/sdk/tests/install.sh "$(VECTOR)"

examples: sdk-install-check $(addprefix example-,$(EXAMPLES))
	@echo "ALL $(words $(EXAMPLES)) EXAMPLES PASS on soc_rtl_tb"

# slop_crypto.h: warnings, C++ and the intended compile errors (seconds).
crypto-header:
	bash $(ROOT)/sw/sdk/tests/crypto_header.sh $(RISCV_GCC)

# slop_crypto_lib.h: published and random cases, in three parts (cases.cpp
# needs OpenSSL's C library and zlib); and, without cases and with the
# caches off, whether the time, the branches or the addresses depend on
# secrets: one simulation for each set of secrets, then a comparison. The
# time is that of one core, so on the default one and on that of the public F2 image.
# No job asks the out-of-order core with the FPGA structures: CRYPTO_LIB_TBS=soc_rtl_tb_ooo_fpga.
CRYPTO_LIB_CASES ?= 100
CRYPTO_LIB_PARTS := 1 2 3
CRYPTO_LIB_KEYS  := 0 1 2 3
CRYPTO_LIB_TBS   := soc_rtl_tb soc_rtl_tb_fpga
CRYPTO_LIB_RUNS  := $(foreach tb,$(CRYPTO_LIB_TBS),$(addprefix $(tb).,$(CRYPTO_LIB_KEYS)))
CRYPTO_LIB       := $(ROOT)/sw/sdk/tests/crypto_lib
CRYPTO_LIB_OUT   := $(EXDIR)/crypto_lib
# On a Mac without pkg-config, OpenSSL is Homebrew's.
LIBCRYPTO         = $(shell pkg-config --cflags --libs libcrypto 2>/dev/null || \
                      { dir=$$(brew --prefix openssl@3 2>/dev/null) && echo "-I$$dir/include -L$$dir/lib"; echo -lcrypto; })
CRYPTO_LIB_ARGS   = 100000000 --load 0x80000000=$(CRYPTO_LIB_OUT)/crypto_lib.bin \
                    --exit-string "SLOP TEST PASS crypto_lib" --fail-string "SLOP TEST FAIL"
crypto-lib: $(addprefix crypto-lib-,$(CRYPTO_LIB_PARTS) secrets)
$(CRYPTO_LIB_OUT)/cases: LIBS = $(LIBCRYPTO) -lz
$(CRYPTO_LIB_OUT)/cases: $(ROOT)/sw/core-tests/gen_random.h
$(CRYPTO_LIB_OUT)/cases $(CRYPTO_LIB_OUT)/trace: $(CRYPTO_LIB_OUT)/%: $(CRYPTO_LIB)/%.cpp
	@mkdir -p $(CRYPTO_LIB_OUT)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $< $(LIBS)
crypto-lib-files: $(CRYPTO_LIB_OUT)/cases $(CRYPTO_LIB_OUT)/trace
	$(MAKE) -s -C $(CRYPTO_LIB) OUT=$(CRYPTO_LIB_OUT) VECTOR=$(VECTOR) RISCV_PREFIX=$(RISCV_PREFIX)
	# No vector instructions, even when it is compiled with V.
	$(RISCV_GCC) -march=rv64gcv_zba_zbb_zbc_zbs_zbkb_zbkx_zkne_zknd_zknh -mabi=lp64d -mcmodel=medany -O2 -ffreestanding \
	  -I$(ROOT)/sw/sdk/include -c $(ROOT)/sw/sdk/lib/slop_crypto_lib.c -o $(CRYPTO_LIB_OUT)/with_v.o
	bash $(ROOT)/sw/sdk/no_vector.sh --compiled-with-v $(RISCV_PREFIX) $(CRYPTO_LIB_OUT)/with_v.o
	$(CRYPTO_LIB_OUT)/cases $(CRYPTO_LIB_CASES) $(CRYPTO_LIB_PARTS:%=$(CRYPTO_LIB_OUT)/cases%.bin)
$(addprefix crypto-lib-,$(CRYPTO_LIB_PARTS)): crypto-lib-%: crypto-lib-files $(BUILD)/soc_rtl_tb
	$(BUILD)/soc_rtl_tb $(CRYPTO_LIB_ARGS) --load 0x84000000=$(CRYPTO_LIB_OUT)/cases$*.bin
# SIMULATOR.SECRETS, e.g. crypto-lib-trace-soc_rtl_tb.0
$(addprefix crypto-lib-trace-,$(CRYPTO_LIB_RUNS)): crypto-lib-trace-%: crypto-lib-files $(CRYPTO_LIB_TBS:%=$(BUILD)/%)
	printf '\$(subst .,,$(suffix $*))' > $(CRYPTO_LIB_OUT)/secrets-$*.bin
	$(BUILD)/$(basename $*) $(CRYPTO_LIB_ARGS) --no-cache --load 0x84000000=$(CRYPTO_LIB_OUT)/secrets-$*.bin \
	  +slop_trace=$(CRYPTO_LIB_OUT)/trace-$*.txt
.PHONY: $(addprefix crypto-lib-trace-,$(CRYPTO_LIB_RUNS))
crypto-lib-secrets: $(addprefix crypto-lib-trace-,$(CRYPTO_LIB_RUNS))
	set -e; for tb in $(CRYPTO_LIB_TBS); do \
	  $(CRYPTO_LIB_OUT)/trace $(foreach k,$(CRYPTO_LIB_KEYS),$(CRYPTO_LIB_OUT)/trace-$$tb.$k.txt); done

## ---- FPGA SoC top + mbus->AXI4 bridge (issue #52) ---------------------
FPGADIR    := $(ROOT)/rtl/fpga
BRIDGE_RTL := $(FPGADIR)/slop_mbus_axi4.sv
L2_RTL     := $(FPGADIR)/slop_l2_ram.sv $(FPGADIR)/slop_l2cache.sv
FPGA_RTL   := $(SOC_RTL) $(FPGADIR)/slop_fifo.sv $(BRIDGE_RTL) $(L2_RTL) \
              $(FPGADIR)/slop_axi_memeng.sv $(FPGADIR)/slop_fpga_top.sv
AXI_TB_H   := $(ROOT)/tb/cpp/axi4_slave_model.h
AXIB_WIDTHS := 64 128 256 512
# Bridge unit TB at each AXI data width (window 1 MiB, AXI base
# 0x40_0000: must match the constants in axi_bridge_tb.cpp).
$(BUILD)/axi_bridge_tb_%: $(ROOT)/tb/cpp/axi_bridge_tb.cpp $(AXI_TB_H) $(BRIDGE_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/axib_$* --top-module slop_mbus_axi4 \
	  -GAXI_DATA_W=$* "-GMEM_SIZE=64'h100000" "-GAXI_BASE=64'h400000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=$$(($*/8)) \
	  -o $(abspath $@) $(BRIDGE_RTL) $(abspath $(ROOT)/tb/cpp/axi_bridge_tb.cpp)

# Part of `all` (core-test): seconds. Per width: ideal slave, then
# DDR-like latency with R gaps and AW/W/AR backpressure at two seeds, then
# a slave that reads fast and answers writes late.
AXIB_SLOW := --axi-lat 1:24 --axi-gap 3 --axi-ready 60
AXIB_LATE := --axi-lat 1:20 --axi-wlat 10:60
axibridge: $(addprefix $(BUILD)/axi_bridge_tb_,$(AXIB_WIDTHS))
	cd $(BUILD) && for w in $(AXIB_WIDTHS); do \
	  ./axi_bridge_tb_$$w --txns 20000 || exit 1; \
	  for s in 1 2; do ./axi_bridge_tb_$$w --txns 20000 $(AXIB_SLOW) --axi-seed $$s || exit 1; done; \
	  ./axi_bridge_tb_$$w --txns 20000 $(AXIB_LATE) || exit 1; \
	done

# Second-level cache unit TB: <KiB>_<ways>_<DATA_LAT>, on the F2's 80 GiB
# window. Part of `all`.
L2_GEOMS := 1_2_2 16_4_3 1024_8_2 4096_8_3 8192_16_4
l2_geom = $(word $(1),$(subst _, ,$*))
$(BUILD)/l2cache_tb_%: $(ROOT)/tb/cpp/l2cache_tb.cpp $(ROOT)/tb/cpp/l2cache_tb.vlt $(ROOT)/tb/cpp/mbus_model.h $(L2_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/l2_$* --top-module slop_l2cache \
	  -GSIZE_KIB=$(call l2_geom,1) -GWAYS=$(call l2_geom,2) -GDATA_LAT=$(call l2_geom,3) "-GMEM_SIZE=64'h1400000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DL2_KIB=$(call l2_geom,1) \
	  -CFLAGS -DL2_WAYS=$(call l2_geom,2) -CFLAGS -DL2_DATA_LAT=$(call l2_geom,3) \
	  -o $(abspath $@) $(ROOT)/tb/cpp/l2cache_tb.vlt $(L2_RTL) $(abspath $(ROOT)/tb/cpp/l2cache_tb.cpp)
l2cache: $(addprefix $(BUILD)/l2cache_tb_,$(L2_GEOMS))
	cd $(BUILD) && for g in $(L2_GEOMS); do ./l2cache_tb_$$g || exit 1; done

# One request per cycle directly into the L2 data array: <lines>_<LAT>.
L2_RAM_GEOMS := 16384_2 65536_3 131072_4
.PHONY: l2-ram
l2cache: l2-ram
l2-ram: $(addprefix $(BUILD)/l2cache_ram_tb_,$(L2_RAM_GEOMS))
	for tb in $^; do $$tb || exit 1; done
$(BUILD)/l2cache_ram_tb_%: $(ROOT)/tb/cpp/l2cache_ram_tb.cpp $(FPGADIR)/slop_l2_ram.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/l2_ram_$* --top-module slop_l2_ram \
	  -GDEPTH=$(call l2_geom,1) -GLAT=$(call l2_geom,2) \
	  -CFLAGS -DL2_RAM_DEPTH=$(call l2_geom,1) -CFLAGS -DL2_RAM_LAT=$(call l2_geom,2) \
	  -o $(abspath $@) $(FPGADIR)/slop_l2_ram.sv $(abspath $<)

# Next-line prefetch (#178), including the end of RAM in the middle of a page.
.PHONY: l2-prefetch
l2cache: l2-prefetch
l2-prefetch: $(BUILD)/l2_prefetch_tb
	$<
$(BUILD)/l2_prefetch_tb: $(ROOT)/tb/cpp/l2_prefetch_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(L2_RTL) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/l2_prefetch --top-module slop_l2cache \
	  -GSIZE_KIB=1 -GWAYS=2 -GDATA_LAT=3 "-GPREFETCH=1'b1" "-GMEM_SIZE=64'h1888" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(L2_RTL) $(abspath $(ROOT)/tb/cpp/l2_prefetch_tb.cpp)

# L2_KIB=1024 on the command line builds the FPGA top harnesses below with
# a second-level cache of that size (as fpga_top_tb..._l2_1024), and every
# fpgatop target then runs with it.
L2_KIB ?= 0
L2X    := $(if $(filter-out 0,$(L2_KIB)),_l2_$(L2_KIB))
L2_DEF := $(if $(L2X),-GL2_KIB=$(L2_KIB))

# FPGA top harness: 64-bit AXI (default) and 512-bit (F2 Shell DDR4
# width). Long firmware runs: no coverage instrumentation.
$(BUILD)/fpga_top_tb$(L2X): $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop$(L2X) --top-module slop_fpga_top $(L2_DEF) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)
$(BUILD)/fpga_top_tb_w512$(L2X): $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop_w512$(L2X) --top-module slop_fpga_top $(L2_DEF) \
	  -GAXI_DATA_W=512 -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=64 \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)
# The F2 map (issues #65, #66): 512-bit AXI, 80 GiB RAM window (DDR4 64 GiB
# at AXI 0 + HBM 16 GiB at AXI 0x10_0000_0000) over a sparse memory model.
$(BUILD)/fpga_top_tb_f2$(L2X): $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(FPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgatop_f2$(L2X) --top-module slop_fpga_top $(L2_DEF) \
	  -GAXI_DATA_W=512 "-GRAM_SIZE=64'h1400000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=64 -CFLAGS -DSLOP_F2_MAP \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)

# The whole F2: that map and the structures of the F2 build, with the reference core or
# with _ooo the out-of-order one, which the image has. With the retire trace, for
# tools/core-model/replay_rtl.sh.
$(BUILD)/fpga_top_tb_f2_fpga$(L2X) $(BUILD)/fpga_top_tb_f2_ooo_fpga$(L2X): $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/$(@F) --top-module slop_fpga_top $(L2_DEF) \
	  $(if $(findstring _ooo_,$(@F)),,$(INORDER)) $(SRAM_DEF_fpga) +define+SLOP_COMMIT_TRACE -GAXI_DATA_W=512 "-GRAM_SIZE=64'h1400000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DAXI_DW_BYTES=64 -CFLAGS -DSLOP_F2_MAP \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)

# With the structures of the F2 build, such as the AES tables in block RAM: the
# reference core, and with _ooo the out-of-order one.
$(BUILD)/fpga_top_tb_fpga$(L2X) $(BUILD)/fpga_top_tb_ooo_fpga$(L2X): $(ROOT)/tb/cpp/fpga_top_tb.cpp $(AXI_TB_H) $(FPGA_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/$(@F) --top-module slop_fpga_top $(L2_DEF) \
	  $(if $(findstring _ooo_,$(@F)),,$(INORDER)) $(SRAM_DEF_fpga) -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_RTL) $(abspath $(ROOT)/tb/cpp/fpga_top_tb.cpp)

# FPGA smoke firmware: D$-thrashing memory test with partial
# stores, then a 170-byte line over the virtual UART RX path.
$(SOCFW)/fpga_smoke_test.bin: $(ROOT)/sw/fpga-tests/fpga_smoke_test.c \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/soc-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc -mabi=lp64 -mcmodel=medany \
	  -nostdlib -ffreestanding -fno-builtin -O1 \
	  -T $(ROOT)/sw/soc-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/fpga_smoke_test.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/fpga_smoke_test.elf $@

# F2 platform test firmware (issues #62-#67): RTC, window edges of DDR4
# and HBM, Linux-style 16-byte UART bursts, finisher; the F2 memory
# test (sparse DDR4 + HBM test and load latency); ram_range_test.
$(SOCFW)/%.bin: $(ROOT)/sw/fpga-tests/%.c \
		$(ROOT)/sw/soc-tests/crt.S $(ROOT)/sw/fpga-tests/link.ld
	mkdir -p $(SOCFW)
	$(RISCV_GCC) -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -mcmodel=medany \
	  -nostdlib -ffreestanding -fno-builtin -O1 \
	  -T $(ROOT)/sw/fpga-tests/link.ld \
	  $(ROOT)/sw/soc-tests/crt.S $< -o $(SOCFW)/$*.elf
	$(RISCV_OBJCOPY) -O binary $(SOCFW)/$*.elf $@

# DDR-like AXI timing for the FPGA-top runs (Shell DDR4 round trips
# are tens of core cycles; seeded random backpressure on every
# channel).
FPGA_AXI_ARGS ?= --axi-lat 8:40 --axi-gap 2 --axi-ready 70
FPGA_FW := $(addprefix $(SOCFW)/,fpga_smoke_test.bin cpu_soc_test.bin)
# fpgatop-quick is part of `all` (core-test, ~1.5 min): the smoke
# test on 64- and 512-bit AXI (a SoC reset mid-traffic, then two
# full runs with a SoC reset between them) and cpu_soc_test through the
# FPGA top. fpgatop adds cpu_soc_test on 512-bit AXI and every SDK
# example (fpgatop-examples).
# fpgatop-rvtests / fpgatop-hello are separate. `all` (core-test) runs
# the SDK examples on soc_rtl_tb (~35 s) and hello + timer_irq through
# the FPGA top (a few seconds).
# Separate targets, so that make -j runs them side by side.
.PHONY: fpgatop-smoke fpgatop-smoke-w512 fpgatop-engine
FPGA_SMOKE = 50000000 $(FPGA_AXI_ARGS) --reset-mid 3000000 --rerun 1 \
	  --load 0x80000000=$(SOCFW)/fpga_smoke_test.bin \
	  --uart-in $(abspath $(ROOT)/sw/fpga-tests/fpga_smoke_uart_in.txt) \
	  --exit-string "FPGA SMOKE PASS"
fpgatop-quick: fpgatop-smoke fpgatop-smoke-w512 fpgatop-engine
fpgatop-smoke: $(BUILD)/fpga_top_tb$(L2X) $(FPGA_FW)
	cd $(BUILD) && ./fpga_top_tb$(L2X) $(FPGA_SMOKE)
fpgatop-smoke-w512: $(BUILD)/fpga_top_tb_w512$(L2X) $(FPGA_FW)
	cd $(BUILD) && ./fpga_top_tb_w512$(L2X) $(FPGA_SMOKE)
fpgatop-engine: $(BUILD)/fpga_top_tb$(L2X) $(FPGA_FW)
	cd $(BUILD) && ./fpga_top_tb$(L2X) 50000000 $(FPGA_AXI_ARGS) --engine-test \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"

# Both ends of the RAM on both versions of the core: first only accesses
# inside, with no error on the bus, then outside as well.
.PHONY: fpgatop-ram-range
all: fpgatop-ram-range
fpgatop-ram-range: $(BUILD)/fpga_top_tb$(L2X) $(BUILD)/fpga_top_tb_fpga$(L2X) $(SOCFW)/ram_range_test.bin
	cd $(BUILD) && for tb in fpga_top_tb$(L2X) fpga_top_tb_fpga$(L2X); do \
	  ./$$tb 1000000 $(FPGA_AXI_ARGS) $(RAM_RANGE) --poke $(F2_MAILBOX)=0x88000001 && \
	  ./$$tb 1000000 $(FPGA_AXI_ARGS) $(RAM_RANGE) --expect-err 0x88000000 || exit 1; \
	done

# Resets while the core runs AES (#233), on both cores with the structures of the
# F2 build: 32 from the host, 8 of them as short as possible, and 8 of the whole
# FPGA design.
# After them the answers must still be right, and slop_fpga_top checks that
# no AES table is read when a reset starts. Simulation cannot show what a
# badly timed reset does to a real block RAM.
fpgatop-aes-reset: $(BUILD)/fpga_top_tb_fpga$(L2X) $(BUILD)/fpga_top_tb_ooo_fpga$(L2X) example-bin-aes
	cd $(BUILD) && for tb in fpga_top_tb_fpga$(L2X) fpga_top_tb_ooo_fpga$(L2X); do \
	  ./$$tb 50000000 $(FPGA_AXI_ARGS) \
	  $$(seq -f '--reset-mid %.0f' 20000 1303 49969) $$(seq -f '--reset-pulse %.0f' 20200 2503 37721) \
	  $$(seq -f '--cl-reset-mid %.0f' 20500 2503 38021) \
	  --load 0x80000000=$(EXDIR)/aes/aes.bin \
	  --exit-string "SLOP TEST PASS aes" --fail-string "SLOP TEST FAIL" || exit 1; \
	done

# The F2 map (fpgatop-f2-quick is in `all`): memory engine across 4 GiB
# and the DDR4/HBM boundary; f2_platform_test with the TX FIFO drained
# slowly (back-pressure, every burst byte checked), then with an
# out-of-window read (error capture), a fail code and a reboot through
# the finisher (the pmem-window image kept across it); a disk written, power
# off, saved by the host, loaded for a second boot and compared there;
# cpu_soc_test on the 80 GiB window; f2_memtest with a 16 MiB stride
# (mailbox) over all of DDR4 and HBM; both ends of the RAM.
# F2_TB=fpga_top_tb_f2_ooo_fpga runs these and the examples on the F2 build.
F2_TB     ?= fpga_top_tb_f2
F2_RTC_NS := 1761091200000000000
F2_MAILBOX := 0x80080000
# Three parts, which -j runs side by side. The memory test is one long run, so it starts first.
.PHONY: fpgatop-f2-memtest fpgatop-f2-platform fpgatop-f2-disk
fpgatop-f2-quick: fpgatop-f2-memtest fpgatop-f2-platform fpgatop-f2-disk
fpgatop-f2-platform: $(BUILD)/$(F2_TB)$(L2X) $(SOCFW)/f2_platform_test.bin $(SOCFW)/cpu_soc_test.bin \
		$(SOCFW)/ram_range_test.bin
	cd $(BUILD) && ./$(F2_TB)$(L2X) 20000000 $(FPGA_AXI_ARGS) --engine-test --rtc-ns $(F2_RTC_NS) \
	  --uart-pop 3 --check-bursts 64 --finisher \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./$(F2_TB)$(L2X) 20000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x1 --expect-err 0x1480000000 \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./$(F2_TB)$(L2X) 20000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x100 --expect-fin 0x2a3333 \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	printf 'PMEMDISK' > $(SOCFW)/f2_pmem_marker.bin
	cd $(BUILD) && ./$(F2_TB)$(L2X) 40000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x202 --load 0xC80000000=$(SOCFW)/f2_pmem_marker.bin \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./$(F2_TB)$(L2X) 50000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"
	cd $(BUILD) && ./$(F2_TB)$(L2X) 1000000 $(FPGA_AXI_ARGS) $(RAM_RANGE) \
	  --poke $(F2_MAILBOX)=0x1480000001
	cd $(BUILD) && ./$(F2_TB)$(L2X) 1000000 $(FPGA_AXI_ARGS) $(RAM_RANGE) \
	  --poke $(F2_MAILBOX)=0x1480000000 --expect-err 0x1480000000
# The second run reads the disk that the first one saved.
fpgatop-f2-disk: $(BUILD)/$(F2_TB)$(L2X) $(SOCFW)/f2_platform_test.bin
	cd $(BUILD) && ./$(F2_TB)$(L2X) 40000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x4 --save 0xC80000000=$(SOCFW)/f2_disk$(L2X).bin:0x80000 \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
	cd $(BUILD) && ./$(F2_TB)$(L2X) 40000000 $(FPGA_AXI_ARGS) --rtc-ns $(F2_RTC_NS) --finisher \
	  --poke $(F2_MAILBOX)=0x8 --load 0xC80000000=$(SOCFW)/f2_disk$(L2X).bin \
	  --load 0x80000000=$(SOCFW)/f2_platform_test.bin --fail-string "F2 PLATFORM FAIL"
fpgatop-f2-memtest: $(BUILD)/$(F2_TB)$(L2X) $(SOCFW)/f2_memtest.bin
	cd $(BUILD) && ./$(F2_TB)$(L2X) 200000000 $(FPGA_AXI_ARGS) --finisher --poke $(F2_MAILBOX)=0x0618 \
	  --load 0x80000000=$(SOCFW)/f2_memtest.bin --fail-string "F2 MEMTEST FAIL"
# SDK examples through the FPGA top (64-bit AXI, DDR-like latency):
# the same binaries and pass/fail strings as `examples`.
FPGATOP_EXAMPLES ?= $(EXAMPLES)
$(addprefix fpgatop-example-,$(EXAMPLES)): fpgatop-example-%: example-bin-% $(BUILD)/fpga_top_tb$(L2X)
	@start=$$(date +%s); \
	if $(BUILD)/fpga_top_tb$(L2X) $(EXAMPLE_MAX_CYCLES) $(FPGA_AXI_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.fpgatop.log 2>&1; then \
	  echo "FPGATOP EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.fpgatop.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.fpgatop.log; echo "FPGATOP EXAMPLE FAIL $* (log: $(EXDIR)/$*.fpgatop.log)"; exit 1; \
	fi
fpgatop-examples: $(addprefix fpgatop-example-,$(FPGATOP_EXAMPLES))
	@echo "ALL $(words $(FPGATOP_EXAMPLES)) EXAMPLES PASS on fpga_top_tb"
# F2-map examples (in `all`): fpga_top_tb_f2, same pass/fail strings.
$(addprefix fpgatop-f2-example-,$(F2_EXAMPLES)): fpgatop-f2-example-%: example-bin-% $(BUILD)/$(F2_TB)$(L2X)
	@start=$$(date +%s); \
	if $(BUILD)/$(F2_TB)$(L2X) $(EXAMPLE_MAX_CYCLES) $(FPGA_AXI_ARGS) \
	    --load 0x80000000=$(EXDIR)/$*/$*.bin \
	    --exit-string "SLOP TEST PASS $*" --fail-string "SLOP TEST FAIL" \
	    > $(EXDIR)/$*.fpgatop-f2.log 2>&1; then \
	  echo "FPGATOP-F2 EXAMPLE PASS $* ($$(grep -o 'at [0-9]* cycles' $(EXDIR)/$*.fpgatop-f2.log), $$(( $$(date +%s) - start )) s)"; \
	else \
	  tail -30 $(EXDIR)/$*.fpgatop-f2.log; echo "FPGATOP-F2 EXAMPLE FAIL $* (log: $(EXDIR)/$*.fpgatop-f2.log)"; exit 1; \
	fi
fpgatop-f2-examples: $(addprefix fpgatop-f2-example-,$(F2_EXAMPLES))
	@echo "ALL $(words $(F2_EXAMPLES)) F2-MAP EXAMPLES PASS on $(F2_TB)"

# With the second-level cache: resets, reboots, the F2 map and the examples.
# 16 KiB, no more than the L1 has, so that lines are evicted all the time;
# 1 MiB on the F2 map. The last run has the cache but switched off. Both
# sizes also with slop_host and a disk (slop-host-sim, slop-host-l2).
# fpgaocl-quick: the registers of an image without the cache.
# The firmware is built here first: the makes below may run side by side.
L2_FW := $(FPGA_FW) $(addprefix $(SOCFW)/,f2_platform_test.bin f2_memtest.bin ram_range_test.bin disk_test.bin) \
         $(addprefix example-bin-,$(EXAMPLES) $(F2_EXAMPLES))
fpgatop-l2: fpgatop-l2-16 fpgatop-l2-1024 fpgatop-l2-f2 slop-host-l2
fpgatop-l2-16: $(L2_FW)
	$(MAKE) L2_KIB=16 fpgatop-quick fpgatop-examples fpgatop-aes-reset fpgatop-ram-range slop-host-sim fpgaocl-quick
fpgatop-l2-1024: $(L2_FW)
	$(MAKE) L2_KIB=1024 fpgatop-f2-quick fpgatop-f2-examples
	$(MAKE) L2_KIB=1024 fpgatop-f2-examples FPGA_AXI_ARGS="$(FPGA_AXI_ARGS) --no-l2"
# The F2 build with the reference core.
fpgatop-l2-f2: $(L2_FW)
	$(MAKE) L2_KIB=1024 F2_TB=fpga_top_tb_f2_fpga fpgatop-f2-quick fpgatop-f2-examples
# slop_host with 1 MiB, on both cores.
.PHONY: slop-host-l2-slop_host_tb slop-host-l2-slop_host_tb_inorder
slop-host-l2: slop-host-l2-slop_host_tb slop-host-l2-slop_host_tb_inorder
slop-host-l2-slop_host_tb slop-host-l2-slop_host_tb_inorder: slop-host-l2-%: $(SOCFW)/disk_test.bin $(OBJ)/slop_host_sim.o
	$(MAKE) L2_KIB=1024 HOST_TB=$* slop-host-sim

fpgatop: fpgatop-quick fpgatop-examples
	cd $(BUILD) && ./fpga_top_tb_w512$(L2X) 400000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS"

# Upstream riscv-tests (ELFs from `make riscv-tests`) through the
# FPGA top with the L1 caches off, so every access -- including the
# HTIF tohost store -- is an AXI transaction.
# FPGA_RVTESTS_CSV=path writes a per-test CSV.
fpgatop-rvtests: $(BUILD)/fpga_top_tb$(L2X)
	FPGA_TB=$(SIM_BUILD)/fpga_top_tb$(L2X) FPGA_TB_ARGS="$(FPGA_AXI_ARGS)" \
	  bash $(ROOT)/sim/run_riscv_tests.sh $(FPGA_RVTESTS_CSV)

# OpenSBI fw_jump + DTB + S-mode payload through the FPGA top
# (images from scripts/build_opensbi.sh / `make soc`; FW_DIR and
# DTB override where they are found).
FW_DIR ?= $(abspath $(ROOT)/build/linux)
DTB    ?= $(FW_DIR)/slop.dtb
fpgatop-hello: $(BUILD)/fpga_top_tb$(L2X) $(ROOT)/build/linux/s_hello.bin
	cd $(BUILD) && ./fpga_top_tb$(L2X) 100000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(FW_DIR)/fw_jump.bin \
	  --load 0x83000000=$(DTB) \
	  --load 0x80200000=$(abspath $(ROOT)/build/linux/s_hello.bin) \
	  --exit-string "HELLO FROM S-MODE"

## ---- AWS F2 CL core-clock half via its OCL registers (issue #54) ------
FPGA_OCL_RTL := $(FPGA_RTL) $(FPGADIR)/slop_ocl_regs.sv $(FPGADIR)/slop_fpga_ocl.sv
OCL_TB_H     := $(ROOT)/tb/cpp/fpga_ocl_harness.h $(AXI_TB_H)
$(BUILD)/fpga_ocl_tb: $(ROOT)/tb/cpp/fpga_ocl_tb.cpp $(OCL_TB_H) $(FPGA_OCL_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgaocl --top-module slop_fpga_ocl \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(FPGA_OCL_RTL) $(abspath $(ROOT)/tb/cpp/fpga_ocl_tb.cpp)
# fpgaocl-quick (in `all`): register map, cycle counter, cpu_soc_test run to
# its pass string with the UART drained over OCL, re-hold. fpgaocl adds
# the smoke test (virtual-UART RX line pushed over OCL).
fpgaocl-quick: $(BUILD)/fpga_ocl_tb $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && ./fpga_ocl_tb 50000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS" --vlenb
fpgaocl: fpgaocl-quick $(FPGA_FW)
	cd $(BUILD) && ./fpga_ocl_tb 100000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/fpga_smoke_test.bin \
	  --uart-in $(abspath $(ROOT)/sw/fpga-tests/fpga_smoke_uart_in.txt) \
	  --exit-string "FPGA SMOKE PASS"

# The F2 image itself (docs/FPGA_F2.md): the core-clock half of the CL from the files
# and defines that the build script gives to Vivado, SYNTHESIS among them, with the
# parameters of cl_slop.sv (build_test.sh compares them). With VECTOR=1 or 0 it is the
# image of --vector or --no-vector. It boots the firmware and the smoke test. Then the
# tests of the F2 memory map and devices, on the same core and structures.
.PHONY: fpga-image fpga-image-boot fpga-image-f2
all: fpga-image
$(BUILD)/fpga_ocl_tb_image: $(ROOT)/rtl/slop_soc_files.mk $(ROOT)/tb/cpp/fpga_ocl_tb.cpp $(OCL_TB_H) $(FPGA_OCL_RTL) $(CPU_INC) \
    $(wildcard $(ROOT)/fpga/test/* $(ROOT)/fpga/scripts/* $(ROOT)/fpga/cl_slop/build/scripts/*.tcl \
      $(ROOT)/fpga/cl_slop/design/*.sv) | $(BUILD) $(OBJ)
	bash $(ROOT)/fpga/test/build_test.sh
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/fpgaocl_image --top-module slop_fpga_ocl -Wno-UNUSEDSIGNAL \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -DSLOP_F2_IMAGE \
	  -o $(abspath $@) -f $(ROOT)/build/fpga-image/parameters.f \
	  -f $(ROOT)/build/fpga-image/$(IMAGE)/cl_slop.f $(abspath $(ROOT)/tb/cpp/fpga_ocl_tb.cpp)
IMAGE := $(if $(VDIR),$(if $(filter 1,$(VECTOR)),vector,no-vector),out-of-order)
fpga-image: fpga-image-boot fpga-image-f2
fpga-image-boot: $(BUILD)/fpga_ocl_tb_image $(FPGA_FW)
	cd $(BUILD) && ./fpga_ocl_tb_image 50000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/cpu_soc_test.bin --exit-string "SOC CPU PASS" --vlenb
	cd $(BUILD) && ./fpga_ocl_tb_image 100000000 $(FPGA_AXI_ARGS) \
	  --load 0x80000000=$(SOCFW)/fpga_smoke_test.bin \
	  --uart-in $(abspath $(ROOT)/sw/fpga-tests/fpga_smoke_uart_in.txt) \
	  --exit-string "FPGA SMOKE PASS"
fpga-image-f2: $(FPGA_FW) $(addprefix $(SOCFW)/,f2_platform_test.bin f2_memtest.bin ram_range_test.bin)
	$(MAKE) F2_TB=fpga_top_tb_f2_ooo_fpga fpgatop-f2-quick

# fpga/host/slop_host.c against the simulated FPGA with a second-level cache
# of L2_KIB: a disk larger than the cache is written, saved, booted again.
# Without L2_KIB, 16 KiB. slop_host_tb_inorder has the in-order core.
HOST_TB ?= slop_host_tb
HOSTDIR := $(ROOT)/fpga/host
$(OBJ)/slop_host_sim.o: $(HOSTDIR)/slop_host.c $(HOSTDIR)/clock_measure.h $(HOSTDIR)/cosim/slop_host_cosim.h | $(OBJ)
	$(CC) -std=gnu11 -O1 -Wall -Wextra -Werror -DSV_TEST -I$(HOSTDIR)/test/mock -c -o $@ $<
$(BUILD)/slop_host_tb$(L2X) $(BUILD)/slop_host_tb_inorder$(L2X): $(ROOT)/tb/cpp/slop_host_tb.cpp $(OBJ)/slop_host_sim.o $(OCL_TB_H) $(FPGA_OCL_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/$(@F) --top-module slop_fpga_ocl $(if $(findstring _inorder,$@),$(INORDER)) $(L2_DEF) "-GRAM_SIZE=64'h1400000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) -CFLAGS -I$(abspath $(HOSTDIR)/test/mock) -CFLAGS -DL2_KIB=$(L2_KIB) \
	  -o $(abspath $@) $(FPGA_OCL_RTL) $(abspath $(ROOT)/tb/cpp/slop_host_tb.cpp $(OBJ)/slop_host_sim.o)
.PHONY: slop-host-sim
ifeq ($(L2X),)
slop-host-sim:
	$(MAKE) L2_KIB=16 $@
else
slop-host-sim: $(BUILD)/$(HOST_TB)$(L2X) $(SOCFW)/disk_test.bin
	mkdir -p $(BUILD)/$(HOST_TB)$(L2X).disks
	cd $(BUILD)/$(HOST_TB)$(L2X).disks && ../$(HOST_TB)$(L2X) $(SOCFW)/disk_test.bin $$(($(L2_KIB) + 256)) $(FPGA_AXI_ARGS)
endif

# The programs of vector_tests.txt that need the vector unit, or must not have it.
NO_TEST  := $(filter-out $(TESTS),$(shell awk '/^(with|both|without) / { print $$2 }' $(ROOT)/sim/vector_tests.txt))
$(if $(NO_TEST),$(error vector_tests.txt: no such program: $(NO_TEST)))
LEFT_OUT := $(shell awk -v word=$(if $(filter 1,$(VECTOR)),without,with) '$$1 == word { print $$2 }' $(ROOT)/sim/vector_tests.txt)
TESTS    := $(filter-out $(LEFT_OUT),$(TESTS))
# The value that this folder was built with: the run scripts read it, and the programs are
# built again when the default changes.
.PHONY: vector-value
$(BUILD)/vector: vector-value | $(BUILD)
	@echo $(VECTOR) | cmp -s - $@ || echo $(VECTOR) > $@

$(BUILD)/%.bin: $(ROOT)/sw/core-tests/%.S $(ROOT)/sw/core-tests/link.ld $(BUILD)/vector | $(BUILD)
	$(RISCV_GCC) $(SWFLAGS) $< -o $(BUILD)/$*.elf
	$(RISCV_OBJCOPY) -O binary $(BUILD)/$*.elf $@

$(BUILD)/amo_window_directed.bin $(BUILD)/csr_window_directed.bin: $(ROOT)/sw/core-tests/window_ops.h

# Tests written by a program (sw/core-tests/gen_*.cpp) are generated here,
# not kept in git. The output is the same on every run (fixed seeds).
GEN_S := $(BUILD)/gen
GEN_mem53r_race_directed            := gen_mem53r_race $(VECTOR)
GEN_pipe53_page_hazard_directed     := gen_page_hazard $(VECTOR)
GEN_pipe53_page_rand_1_directed     := gen_page_rand $(VECTOR) 1 250
GEN_pipe53_page_rand_2_directed     := gen_page_rand $(VECTOR) 2 250
GEN_pipe53_page_rand_user_1_directed := gen_page_rand $(VECTOR) 1 200 --user
GEN_vm_walk_overlap_directed        := gen_walk_race root0
GEN_TESTS := mem53r_race_directed pipe53_page_hazard_directed \
             pipe53_page_rand_1_directed pipe53_page_rand_2_directed \
             pipe53_page_rand_user_1_directed \
             vm_walk_overlap_directed
HOST_CXX ?= c++
$(GEN_S)/gen_%: $(ROOT)/sw/core-tests/gen_%.cpp $(wildcard $(ROOT)/sw/core-tests/gen*.h)
	@mkdir -p $(GEN_S)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $<
# Each file is written again when its own generator changes.
$(foreach t,$(GEN_TESTS),$(eval $(GEN_S)/$(t).S: $(GEN_S)/$(firstword $(GEN_$(t)))))
$(addprefix $(GEN_S)/,$(addsuffix .S,$(GEN_TESTS))): $(GEN_S)/%.S: $(BUILD)/vector
	$(GEN_S)/$(GEN_$*) > $@.tmp && mv $@.tmp $@
$(addprefix $(BUILD)/,$(addsuffix .bin,$(GEN_TESTS))): $(BUILD)/%.bin: $(GEN_S)/%.S $(ROOT)/sw/core-tests/link.ld $(BUILD)/vector | $(BUILD)
	$(RISCV_GCC) $(SWFLAGS) $< -o $(BUILD)/$*.elf
	$(RISCV_OBJCOPY) -O binary $(BUILD)/$*.elf $@

# Every directed test runs twice: caches on with seeded random bus
# latency/gaps/backpressure, and caches off (all accesses uncached
# single beats, minimum latency).
core: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	bash $(ROOT)/sim/run_directed.sh rand $(CORE_RAND_ARGS)
	bash $(ROOT)/sim/run_directed.sh nocache --no-cache

# The same runs, one per CPU at a time (CORE_JOBS overrides).
core-par: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh rand $(CORE_RAND_ARGS)
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh nocache --no-cache

# One half of core-par each: CI runs them on two machines.
CORE_PAR_rand    := rand $(CORE_RAND_ARGS)
CORE_PAR_nocache := nocache --no-cache
core-par-rand core-par-nocache: core-par-%: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh $(CORE_PAR_$*)

# Pull-request subset: every directed test program, with six offsets of
# each interrupt-timing sweep instead of all of them.
core-quick: $(BUILD)/core_tb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=1 JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh rand $(CORE_RAND_ARGS)

# The same on the FPGA version of the core, and every run of it, with the
# caches on and off: that version has its own memory-protection table and
# timing registers.
core-quick-fpga core-par-fpga core-par-fpga-nocache: $(BUILD)/core_tb_fpga $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=$(if $(filter core-quick-fpga,$@),1) JOBS=$(CORE_JOBS) CORE_TB=./core_tb_fpga COV_PREFIX=nocov \
	  bash $(ROOT)/sim/run_directed_par.sh $(if $(filter %-nocache,$@),fpga-nocache --no-cache,fpga $(CORE_RAND_ARGS))

## ---- M unit in COMB=1 (legacy single-cycle) mode: whole directed suite --
# Proves the core still elaborates and runs with the combinational M
# unit behind the handshake (+define+SLOP_MULDIV_COMB). No coverage
# is written (the main `core` run owns the cov_*.dat files).
MDCOMB_RUNS := rv64i_directed.bin rv64m_directed.bin md_directed.bin md_kill_directed.bin \
  amo_directed.bin fp_directed.bin fp_stall_directed.bin bext_directed.bin "crypto_pipe_directed.bin 4000000" \
  rvc_directed.bin pipeline_directed.bin "priv_directed.bin 6000000 --irq-timer-after 2000" "irq_exc_race_directed.bin --irq-timer-after 40" \
  vm_directed.bin "trap_illegal.bin 100000 --expect-trap 2" \
  "trap_misalign.bin 100000 --expect-trap 4" "trap_ecall.bin 100000 --expect-trap 11" \
  "trap_ebreak.bin 100000 --expect-trap 3" "trap_store_misalign.bin 100000 --expect-trap 6" \
  "trap_younger_store.bin 100000 --expect-trap 4" trap_younger_csr.bin \
  irq_seip_rmw.bin irq_mip_rmw_variants.bin \
  counter_time_directed.bin no_hyp_directed.bin \
  "trap_pa_fetch.bin 100000 --expect-trap 1" "trap_pa_load.bin 100000 --expect-trap 5" \
  $(if $(filter 1,$(VECTOR)),vec_directed.bin fpvec_directed.bin "vec_trap_directed.bin --irq-timer-after 2000")
$(BUILD)/core_tb_mdcomb: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_mdcomb --top-module slop_cpu $(INORDER) \
	  +define+SLOP_MULDIV_COMB \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_mdcomb) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

core-mdcomb: $(BUILD)/core_tb_mdcomb $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	cd $(BUILD) && for r in $(MDCOMB_RUNS); do \
	  ./core_tb_mdcomb $$r $(CORE_RAND_ARGS) > mdcomb.log 2>&1 || { cat mdcomb.log; exit 1; }; \
	  tail -1 mdcomb.log | sed 's/^CORE TB PASS/CORE TB PASS [M COMB=1]/'; \
	done
	cd $(BUILD) && for o in $$(seq 100 7 171); do \
	  ./core_tb_mdcomb md_irq_directed.bin --irq-timer-after $$o $(CORE_RAND_ARGS) > mdcomb.log 2>&1 \
	    || { cat mdcomb.log; exit 1; }; \
	done; echo "CORE TB PASS [M COMB=1] md_irq_directed.bin (11 IRQ offsets 100..170)"

## ---- Core with random initial state -----------------------------------
# --x-initial unique build: the whole directed suite (run_directed.sh,
# caches on, random bus latency) with +verilator+rand+reset+2 at two
# seeds. Every simulation check must stay quiet until reset, and the
# core and the test programs must not depend on initial register
# contents (e.g. a test using sp without setting it). The predictors'
# tables start with random entries too.
$(BUILD)/core_tb_xinit: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_xinit --top-module slop_cpu $(INORDER) \
	  --x-initial unique +define+SLOP_RANDOM_TABLES \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_xinit) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

# Seeds 1 and 2: newer Verilators take the lowest bit of a register from the lowest bit of the
# seed, so with two odd seeds every one-bit register would start the same in both runs.
core-xinit: $(BUILD)/core_tb_xinit $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	for s in 1 2; do \
	  CORE_TB=./core_tb_xinit JOBS=$(CORE_JOBS) bash $(ROOT)/sim/run_directed_par.sh xinit$$s $(CORE_RAND_ARGS) \
	    +verilator+rand+reset+2 +verilator+seed+$$s || exit 1; \
	done

## ---- SRAM read latency and FPGA timing configurations ----------------
# srammacro tests the vector unit, every directed program on the
# reference core (random bus latency) and SoC firmware on each build.
# oreg registers L1 and vector register file reads, vrforeg only the
# vector reads. The F2 build adds SLOP_FPGA_TIMING to vrforeg.
# Small I$/D$ unit tests also run with oreg and fpga, at each way count.
SRAM_DEF_oreg      := +define+SLOP_SRAM_OREG
SRAM_DEF_vrforeg   := +define+SLOP_VRF_OREG
SRAM_DEF_fpga      := +define+SLOP_VRF_OREG +define+SLOP_FPGA_TIMING
SRAM_BUILDS        := oreg vrforeg fpga
$(addprefix $(BUILD)/vec_tb_,$(SRAM_BUILDS)): $(BUILD)/vec_tb_%: \
                 $(ROOT)/tb/cpp/vec_tb.cpp $(PKG) $(RTL)/slop_cache_pkg.sv $(FPU_INC) $(RTL)/slop_vec_pkg.sv \
                 $(RTL)/slop_fpu_pkg.sv $(RTL)/slop_fpu.sv \
                 $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
                 $(ROOT)/tb/sv/slop_vec_harness.sv | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/vec_$* --top-module slop_vec_harness \
	  $(SRAM_DEF_$*) -o $(abspath $@) $(PKG) $(RTL)/slop_cache_pkg.sv \
	  $(RTL)/slop_vec_pkg.sv $(RTL)/slop_fpu_pkg.sv \
	  $(RTL)/slop_fpu.sv \
	  $(RTL)/slop_vregfile.sv $(RTL)/slop_muldiv.sv $(RTL)/slop_mul_pipe.sv $(RTL)/slop_vec.sv \
	  $(ROOT)/tb/sv/slop_vec_harness.sv \
	  $(abspath $(ROOT)/tb/cpp/vec_tb.cpp)

$(addprefix $(BUILD)/core_tb_,$(SRAM_BUILDS)): $(BUILD)/core_tb_%: \
    $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_$* --top-module slop_cpu $(INORDER) +define+SLOP_COMMIT_TRACE \
	  $(SRAM_DEF_$*) \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

$(addprefix $(BUILD)/soc_rtl_tb_,inorder $(SRAM_BUILDS)): $(BUILD)/soc_rtl_tb_%: \
    $(ROOT)/tb/cpp/soc_rtl_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(SOC_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS_FAST) $(OBJ)/socrtl_$* --top-module slop_soc_top "-GRAM_CACHE_SIZE=$(SOC_RAM)" \
	  $(INORDER) +define+SLOP_COMMIT_TRACE $(SRAM_DEF_$*) \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $@) $(SOC_RTL) \
	  $(abspath $(ROOT)/tb/cpp/soc_rtl_tb.cpp)

# All directed-test binaries.
directed-bins: $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))

# This suite checks vector register file latency, so it needs the vector unit.
ifneq ($(VECTOR),1)
srammacro:
	$(MAKE) VECTOR=1 srammacro
else
srammacro: $(addprefix $(BUILD)/vec_tb_,$(SRAM_BUILDS)) $(addprefix $(BUILD)/core_tb_,$(SRAM_BUILDS)) \
           $(addprefix $(BUILD)/soc_rtl_tb_,$(SRAM_BUILDS)) \
           $(foreach c,icache dcache,$(foreach w,$(CACHE_TB_WAYS),$(BUILD)/$(c)_tb_oreg_w$(w) $(BUILD)/$(c)_tb_fpga_w$(w))) \
           $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS))) $(SOCFW)/cpu_soc_test.bin
	cd $(BUILD) && for c in dcache icache; do for b in oreg fpga; do for w in $(CACHE_TB_WAYS); do \
	  COV_FILE=nocov_$${c}_$$b.dat ./$${c}_tb_$${b}_w$$w > srammacro.log 2>&1 || { cat srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [$$b, $$w ways]/"; \
	done; done; done; \
	for m in $(SRAM_BUILDS); do \
	  ./vec_tb_$$m > srammacro.log 2>&1 || { cat srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [SRAM $$m]/"; \
	  CORE_TB=./core_tb_$$m COV_PREFIX=nocov bash $(abspath $(ROOT))/sim/run_directed.sh $$m $(CORE_RAND_ARGS) \
	    > srammacro_core_$$m.log 2>&1 || { tail -40 srammacro_core_$$m.log; exit 1; }; \
	  echo "CORE TB PASS: $$(grep -c 'CORE TB PASS' srammacro_core_$$m.log) directed runs, 0 FAIL [SRAM $$m]"; \
	  ./soc_rtl_tb_$$m 400000000 $(CORE_RAND_ARGS) \
	    --load 0x80000000=$(abspath $(SOCFW))/cpu_soc_test.bin \
	    --exit-string "SOC CPU PASS" > srammacro.log 2>&1 || { tail -20 srammacro.log; exit 1; }; \
	  tail -1 srammacro.log | sed "s/$$/ [SRAM $$m]/"; \
	done
endif

## ---- FPU_DS_BITS=1 core build: FP directed suites ---------------------
$(BUILD)/core_tb_ds1: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_ds1 --top-module slop_cpu $(INORDER) \
	  +define+SLOP_FPU_DS_BITS=1 \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_ds1) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

## ---- Single-issue build (+define+SLOP_SINGLE_ISSUE, #58) -------------
$(BUILD)/core_tb_single: $(ROOT)/tb/cpp/core_tb.cpp $(ROOT)/tb/cpp/mbus_model.h $(CPU_RTL) $(CPU_INC) | $(BUILD) $(OBJ)
	$(VERILATOR) $(VFLAGS) $(OBJ)/core_single --top-module slop_cpu $(INORDER) \
	  +define+SLOP_SINGLE_ISSUE +define+SLOP_COMMIT_TRACE \
	  "-GC1_BASE=64'h0" "-GC1_SIZE=64'h10000000" \
	  -CFLAGS -I$(abspath $(ROOT)/tb/cpp) \
	  -o $(abspath $(BUILD)/core_tb_single) $(CPU_RTL) \
	  $(abspath $(ROOT)/tb/cpp/core_tb.cpp)

core-single: $(BUILD)/core_tb_single $(addprefix $(BUILD)/,$(addsuffix .bin,$(TESTS)))
	QUICK=1 JOBS=$(CORE_JOBS) CORE_TB=./core_tb_single COV_PREFIX=cov_single \
	  bash $(ROOT)/sim/run_directed_par.sh single $(CORE_RAND_ARGS)

core-ds1: $(BUILD)/core_tb_ds1 $(BUILD)/fp_directed.bin $(BUILD)/fp_stall_directed.bin $(BUILD)/fp_irq_directed.bin \
          $(if $(filter 1,$(VECTOR)),$(BUILD)/fpvec_directed.bin)
	cd $(BUILD) && ./core_tb_ds1 fp_directed.bin $(CORE_RAND_ARGS)
	cd $(BUILD) && ./core_tb_ds1 fp_stall_directed.bin $(CORE_RAND_ARGS)
	$(if $(filter 1,$(VECTOR)),cd $(BUILD) && ./core_tb_ds1 fpvec_directed.bin $(CORE_RAND_ARGS))
	cd $(BUILD) && for o in $$(seq 100 3 172); do \
	  ./core_tb_ds1 fp_irq_directed.bin --irq-timer-after $$o $(CORE_RAND_ARGS) \
	    > fp_irq_ds1_$$o.log 2>&1 || { cat fp_irq_ds1_$$o.log; exit 1; }; \
	done; echo "CORE TB PASS fp_irq_directed.bin on FPU_DS_BITS=1 (25 IRQ offsets 100..172)"

## ---- Coverage ----------------------------------------------------------
# Annotate from this directory: the .dat files record source paths
# relative to sim/, where verilator was invoked.
# Every cov_*.dat written by this build's runs (globbed at recipe
# time; the merged output is excluded so it never feeds back).
coverage:
	@rm -f $(BUILD)/cov_merged.dat
	@verilator_coverage --write $(BUILD)/cov_merged.dat $$(ls $(BUILD)/cov_*.dat | grep -v cov_merged)
	@verilator_coverage --annotate $(BUILD)/coverage $(BUILD)/cov_merged.dat | tail -5

clean:
	rm -rf $(BUILD)

## ---- Performance harness: make -C sim perf (sim/perf.mk) --------------
include $(ROOT)/sim/perf.mk
