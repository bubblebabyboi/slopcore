# Slopcore Phase-0 make targets. See docs/ROADMAP.md for phased goals.
RTL := rtl/soc/slop_clint.sv rtl/soc/slop_plic.sv \
       rtl/soc/slop_uart16550.sv rtl/soc/slop_bootrom.sv \
       rtl/soc/slop_test_finisher.sv rtl/soc/slop_rtc_goldfish.sv \
       rtl/soc/slop_soc_fabric.sv rtl/soc/slop_soc_top.sv
BUILD := build
# FPGA SoC top + mbus->AXI4 bridge (issue #52).
FPGA_RTL := rtl/fpga/slop_fifo.sv rtl/fpga/slop_mbus_axi4.sv \
            rtl/fpga/slop_l2_ram.sv rtl/fpga/slop_l2cache.sv \
            rtl/fpga/slop_axi_memeng.sv rtl/fpga/slop_fpga_top.sv
# AWS F2 CL core-clock half: OCL registers + FPGA top (issue #54).
# The CL top fpga/cl_slop/design/cl_slop.sv instantiates Xilinx IP
# (clock converters, SmartConnect, AWS_CLK_GEN, sh_ddr, XPM) and is
# not Verilator-linted; it is checked by the HDK XSIM/Vivado flows.
FPGA_OCL_RTL := $(FPGA_RTL) rtl/fpga/slop_ocl_regs.sv rtl/fpga/slop_fpga_ocl.sv

CORE_RTL := rtl/core/slop_pkg.sv rtl/core/slop_cache_pkg.sv rtl/core/slop_regfile.sv \
            rtl/core/slop_fpregfile.sv rtl/core/slop_alu.sv \
            rtl/core/slop_muldiv.sv \
            rtl/core/slop_muldiv_mc.sv \
            rtl/core/slop_mul_pipe.sv \
            rtl/core/slop_fpu_pkg.sv rtl/core/slop_fpu.sv \
            rtl/core/slop_bext_pkg.sv rtl/core/slop_bext.sv \
            rtl/core/slop_aes.sv rtl/core/slop_clmul.sv rtl/core/slop_crypto_pipe.sv \
            rtl/core/slop_vregfile.sv \
            rtl/core/slop_vec_pkg.sv rtl/core/slop_vec.sv \
            rtl/core/slop_rvc.sv \
            rtl/core/slop_decoder.sv rtl/core/slop_pmp.sv rtl/core/slop_csr.sv \
            rtl/core/slop_tlb2.sv rtl/core/slop_mmu.sv rtl/core/slop_bpred.sv rtl/core/slop_jpred.sv \
            rtl/core/slop_vlegal.sv rtl/core/slop_amo.sv rtl/core/slop_vls.sv rtl/core/slop_fetch.sv rtl/core/slop_core.sv
# Out-of-order core, L1 caches + CPU wrapper (top: slop_cpu); the cache package
# is already in CORE_RTL. With $(INORDER) slop_cpu has the core of CORE_RTL.
CACHE_RTL := rtl/ooo/slop_ooo_pkg.sv $(filter-out %_pkg.sv %_top.sv,$(wildcard rtl/ooo/*.sv)) \
             rtl/core/slop_sram_sp.sv \
             rtl/core/slop_icache.sv rtl/core/slop_dcache.sv \
             rtl/core/slop_bus_arb.sv rtl/core/slop_cpu.sv
INORDER   := +define+SLOP_INORDER

.PHONY: regs regs-check test lint core-test riscv-tests openroad compliance clean
test: ## B/Zicond/scalar-crypto unit TBs, slop_host host test, F2 build without Vivado, Linux check, core model (needs verilator, cc, tclsh)
	$(MAKE) -C sim bext crypto_pipe bpred jpred
	$(MAKE) -C fpga/host test
	bash fpga/test/build_test.sh
	bash fpga/test/platform_test.sh
	bash fpga/test/playground_test.sh
	$(MAKE) -C tools/linux-check test
	$(MAKE) -C tools/core-model check
	@echo "ALL TESTS PASS"

# Defines and SoC parameter overrides of the ASIC flows (SLOP_SOC_DEFINES, SLOP_SOC_PARAMS_*).
include rtl/slop_soc_files.mk
CHIP := $(addprefix +define+,$(SLOP_SOC_DEFINES))
# Behavioural models of the ORFS SRAM macros (VRF + L1 arrays).
SRAM_MODELS_FAKERAM45 := $(addprefix flow/designs/nangate45/slop_soc/sram/,\
  fakeram45_256x64_1r1w.v fakeram45_512x64.v fakeram45_64x44.v)
SRAM_MODELS_SKY130 := $(addprefix flow/designs/sky130hd/slop_soc/sram/,\
  sky130_sram_1rw1r_64x256_8.v sky130_sram_1rw1r_128x256_8.v sky130_sram_1rw1r_44x64_8.v)

lint: ## Verilator lint on all synthesizable RTL
	@# Vivado makes registers of a RAM of structs, or of vectors with two dimensions, and says so only in its log.
	@! grep -rnE 'ram_style *= *[^)]*\) *([a-z_]+_t\b|logic *([[][^]]*[]] *){2,}[a-z_]+ *[[])' rtl | grep -vE '\) *(tag|bank)_t ' || { echo 'lint: these RAMs need plain vectors'; exit 1; }
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(INORDER) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_core $(CORE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_muldiv_mc rtl/core/slop_muldiv.sv rtl/core/slop_muldiv_mc.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_muldiv_mc -GCOMB=1 rtl/core/slop_muldiv.sv rtl/core/slop_muldiv_mc.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu $(INORDER) $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu $(INORDER) +define+SLOP_COMMIT_TRACE $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(CHIP) +define+SLOP_SRAM_FAKERAM45 $(addprefix -G,$(SLOP_SOC_PARAMS_NANGATE45)) $(SRAM_MODELS_FAKERAM45) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(CHIP) +define+SLOP_SRAM_SKY130 $(addprefix -G,$(SLOP_SOC_PARAMS_SKY130)) $(SRAM_MODELS_SKY130) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(CHIP) +define+SLOP_SRAM_SKY130 $(SRAM_MODELS_SKY130) $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(INORDER) +define+SLOP_SRAM_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(INORDER) +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(INORDER) +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL) $(RTL)
	@# As synthesis sees it, without the simulation-only blocks (signals that only they read are fine).
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_soc_top +define+SYNTHESIS $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_soc_top $(INORDER) +define+SYNTHESIS $(CORE_RTL) $(CACHE_RTL) $(RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_fpga_ocl $(INORDER) +define+SYNTHESIS +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG "-GRAM_SIZE=64'h1400000000" "-GHBM_PRESENT=1'b1" $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top $(INORDER) +define+SLOP_FPGA_TIMING $(CORE_RTL) $(CACHE_RTL) $(RTL)
	@# Without the vector unit and with it, whatever the default is.
	for vector in 0 1; do for core in "" $(INORDER); do for form in "" "-Wno-UNUSEDSIGNAL +define+SYNTHESIS +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG"; do \
	  verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_soc_top +define+SLOP_VECTOR=$$vector $$core $$form $(CORE_RTL) $(CACHE_RTL) $(RTL) || exit 1; \
	done; done; done
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_core +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_cpu $(INORDER) +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG $(CORE_RTL) $(CACHE_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_top $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_top -GAXI_DATA_W=512 $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_top -GAXI_DATA_W=512 "-GRAM_SIZE=64'h1400000000" -GL2_KIB=4096 $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Irtl/core --top-module slop_fpga_top $(INORDER) +define+SYNTHESIS +define+SLOP_FPGA_TIMING +define+SLOP_VRF_OREG -GL2_KIB=8192 -GL2_WAYS=16 $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_mbus_axi4 -GAXI_DATA_W=128 rtl/fpga/slop_mbus_axi4.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_ocl $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_ocl "-GRAM_SIZE=64'h1400000000" "-GHBM_PRESENT=1'b1" $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME -Irtl/core --top-module slop_fpga_ocl "-GRAM_SIZE=64'h1400000000" -GL2_KIB=4096 $(CORE_RTL) $(CACHE_RTL) $(RTL) $(FPGA_OCL_RTL)
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_axi_memeng -GAXI_DATA_W=64 rtl/fpga/slop_axi_memeng.sv
	verilator --lint-only -Wall -Wno-DECLFILENAME --top-module slop_axi_decerr rtl/fpga/slop_axi_decerr.sv
	@# The circuits of the out-of-order core, in every size, and the whole core (sim/Makefile).
	$(MAKE) -C sim ooo-lint

# Programs that write files of this repository: the CSR description
# (docs/CSRS.md) and the SRAM macros of the chip flows (docs/SOC_AREA.md).
HOST_CXX ?= c++
NANGATE45_SRAM := flow/designs/nangate45/slop_soc/sram
SKY130_SRAM    := flow/designs/sky130hd/slop_soc/sram
$(BUILD)/gen_regs: regs/gen_regs.cpp
$(BUILD)/gen_fakeram45_1r1w: $(NANGATE45_SRAM)/gen_fakeram45_1r1w.cpp
$(BUILD)/gen_openram_models: $(SKY130_SRAM)/gen_openram_models.cpp
$(BUILD)/gen_regs $(BUILD)/gen_fakeram45_1r1w $(BUILD)/gen_openram_models:
	@mkdir -p $(BUILD)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $<

regs: $(BUILD)/gen_regs ## Regenerate everything derived from regs/slop_csrs.rdl
	$(BUILD)/gen_regs .

regs-check: $(BUILD)/gen_regs ## Fail if a generated CSR file is out of date
	$(BUILD)/gen_regs . --check

# Constants in git that a program computes. Two more checks: --check without a
# file name must fail, not write a file of that name; and gen_kat, whose results
# are not in git, must know the SHA-256 of the bytes 0 to 31.
$(BUILD)/gen_aes_tower: scripts/gen_aes_tower.cpp
$(BUILD)/kernels_model: sw/bench/kernels/kernels_model.cpp
$(BUILD)/gen_kat: sw/bench/sha256chain/gen_kat.cpp
$(BUILD)/gen_aes_tower $(BUILD)/kernels_model $(BUILD)/gen_kat:
	@mkdir -p $(BUILD)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $<

.PHONY: constants-check
constants-check: $(BUILD)/gen_aes_tower $(BUILD)/kernels_model $(BUILD)/gen_kat ## Fail if the RTL's AES S-box or a benchmark's expected results are wrong
	$(BUILD)/gen_aes_tower --check rtl/core/slop_bext_pkg.sv
	$(BUILD)/kernels_model --check sw/bench/kernels/kernels_kat.h
	! $(BUILD)/kernels_model --check 2> /dev/null
	$(BUILD)/gen_kat chain 1 | grep -F 'sha256[32] = {0x63, 0x0d, 0xcd, 0x29, 0x66, 0xc4, 0x33, 0x66,'

.PHONY: sram-models
sram-models: $(BUILD)/gen_fakeram45_1r1w $(BUILD)/gen_openram_models ## Write the SRAM macro views and models again
	$(BUILD)/gen_fakeram45_1r1w $(NANGATE45_SRAM)
	$(BUILD)/gen_openram_models $(SKY130_SRAM)

# Programs that scripts/*.sh run: scripts/NAME.cpp becomes build/tools/NAME.
$(BUILD)/tools/%: scripts/%.cpp
	@mkdir -p $(@D)
	$(HOST_CXX) -std=c++17 -O2 -Wall -Wextra -Werror -o $@ $<
$(BUILD)/tools/act-tests: tools/act-tests/main.cpp
	@mkdir -p $(@D)
	$(HOST_CXX) -std=c++17 -O2 -Wall -Wextra -Werror -pthread -o $@ $<

.PHONY: host-tools host-tools-check
host-tools: $(patsubst scripts/%.cpp,$(BUILD)/tools/%,$(wildcard scripts/*.cpp)) $(BUILD)/tools/act-tests ## Build all of them
	$(MAKE) -C tools/act-generator -j4

# Tools whose output is a stream must fail when they cannot write it: a disk
# that fills up would otherwise leave a short vector file that passes. The
# generator of the official tests must make the same random numbers as Python.
host-tools-check: host-tools ## Run them with a closed output, check the random numbers
	$(MAKE) -C tools/act-generator check
	echo 0 0 0 0 | $(BUILD)/tools/testfloat_fpu_vectors f64_add min 2>&1 >&- | grep "cannot write"
	$(BUILD)/tools/act_sig_cases /dev/null /dev/null /dev/null none --csv 2>&1 >&- | grep "cannot write"

core-test: ## In-house core C++ Verilator TBs + directed asm + coverage (issue #18)
	$(MAKE) -C sim

riscv-tests: ## Stage gate: upstream riscv-tests rv64ui/um on the in-house core (#18)
	$(MAKE) -C sim riscv-tests

openroad: ## Dockerized OpenROAD-flow-scripts run on the whole SoC
	./scripts/openroad_docker.sh

compliance: ## ACT4 riscv-arch-test RV64I on Sail (harness validation)
	./scripts/run_compliance.sh

clean:
	rm -rf $(BUILD)
