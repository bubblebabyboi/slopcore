# Slopcore bare-metal SDK build rules. A program's Makefile is:
#
#   PROG      := myprog                 # image name (and test name)
#   SRCS      := myprog.c util.c        # optional, default: all *.c *.S here
#   SLOP_SDK := ../../sdk              # path to sw/sdk
#   include $(SLOP_SDK)/sdk.mk
#
# `make` builds $(OUT)/$(PROG).elf, .bin (flat image for 0x8000_0000,
# what soc_rtl_tb --load and slop_host --bin take) and .dis
# (disassembly). `make run` builds the RTL SoC simulator if needed and
# runs the image to its PASS/FAIL line. Variables you can override:
#   OUT=dir            build directory (default ./build, with VECTOR=1 build/vector)
#   VECTOR=1           for a core with the vector unit (SLOP_VECTOR=1): compiles
#                      with V, and `make run` takes a simulator that has it.
#                      Without it no vector instruction may be in the program.
#   OPT=-O2            optimisation level
#   SLOP_CORE_HZ=...   nominal core clock in Hz for bare-metal timers
#   EXTRA_CFLAGS=...   added to CFLAGS (e.g. -DFOO)
#   STACK_SIZE=65536   stack bytes (link.ld default 64 KiB)
#   RISCV_PREFIX=riscv64-elf-   toolchain prefix (auto-detected)
#   MAX_CYCLES=200000000        `make run` cycle limit
#   SIM_ARGS=...       extra soc_rtl_tb arguments (e.g. --no-cache)
# Guide: docs/PROGRAMMING.md.

SLOP_SDK  := $(abspath $(SLOP_SDK))
SLOP_ROOT := $(abspath $(SLOP_SDK)/../..)

RISCV_PREFIX ?= $(shell command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 \
                  && echo riscv64-unknown-elf- || echo riscv64-elf-)
CC      := $(RISCV_PREFIX)gcc
OBJCOPY := $(RISCV_PREFIX)objcopy
OBJDUMP := $(RISCV_PREFIX)objdump
SIZE    := $(RISCV_PREFIX)size

# What the core implements (docs/CORE.md): RV64GC + B (Zba/Zbb/Zbs) + Zbc +
# Zcb + Zicond + scalar crypto Zbkb/Zbkx/Zkne/Zknd/Zknh. With VECTOR=1 also V
# (RVV 1.0, ELEN 64). A program that cannot do without says NEEDS_VECTOR := 1
# in its Makefile. SLOP_SIM: the folder of the simulator, as in sim/Makefile.
SIM_VECTOR := $(if $(filter undefined,$(origin VECTOR)),,VECTOR=$(VECTOR))
SLOP_SIM := build/sim$(patsubst VECTOR=%,-v%,$(SIM_VECTOR))
VECTOR ?= 0
ifeq ($(filter 0 1,$(VECTOR)),)
$(error VECTOR must be 0 or 1, not "$(VECTOR)")
endif
SLOP_MARCH ?= rv64gc$(if $(filter 1,$(VECTOR)),v)_zba_zbb_zbc_zbs_zcb_zicond_zbkb_zbkx_zkne_zknd_zknh
SLOP_MABI  ?= lp64d

comma := ,
OUT  ?= build$(if $(filter 1,$(VECTOR)),/vector)
OPT  ?= -O2
SRCS ?= $(wildcard *.c *.S)

SDK_SRCS := $(addprefix $(SLOP_SDK)/lib/,crt0.S runtime.c slop_crypto_lib.c)
SDK_DEPS := $(SDK_SRCS) $(wildcard $(SLOP_SDK)/include/*.h) \
            $(addprefix $(SLOP_SDK)/,link.ld sdk.mk no_vector.sh)

# -mstrict-align: misaligned loads/stores trap on this core.
CFLAGS := -march=$(SLOP_MARCH) -mabi=$(SLOP_MABI) -mcmodel=medany \
          -mstrict-align $(OPT) -g -std=gnu11 -Wall -Wextra \
          -ffreestanding -fno-common -ffunction-sections -fdata-sections \
          -fno-asynchronous-unwind-tables -fno-math-errno \
          -I$(SLOP_SDK)/include \
          -DSLOP_PROG='"$(PROG)"' $(if $(filter 1,$(VECTOR)),-DSLOP_NEEDS_VECTOR) \
          $(if $(SLOP_CORE_HZ),-DSLOP_CORE_HZ=$(SLOP_CORE_HZ)) $(EXTRA_CFLAGS)
LDFLAGS := -nostdlib -nostartfiles -static -T $(SLOP_SDK)/link.ld \
           -Wl,--gc-sections -Wl,--no-warn-rwx-segments \
           $(if $(STACK_SIZE),-Wl$(comma)--defsym=__stack_size=$(STACK_SIZE))

ELF := $(OUT)/$(PROG).elf
BIN := $(OUT)/$(PROG).bin

.PHONY: all run clean
all: $(BIN) $(OUT)/$(PROG).dis

# The installed slop command must fail in an unrelated directory, even
# when its Makefile has an "all" target and an old image is still present.
.PHONY: slop-build
slop-build: $(BIN) $(OUT)/$(PROG).dis

# Force every output when the target or flags change. Relying only on
# timestamps can reuse an old binary with two builds in the same second.
# Capture once. CoreMark appends a string describing these flags later.
sdk_flags := printf '%s\n' '$(subst ','"'"',$(CFLAGS) $(LDFLAGS))'
ifneq ($(shell $(sdk_flags) | cmp -s - "$(OUT)/march" && echo same),same)
.PHONY: sdk-flags-changed
$(ELF) $(BIN) $(OUT)/$(PROG).dis: sdk-flags-changed
endif

# Single compile+link step: the SDK is a handful of files, so it is
# built with each program (no separate library to keep in sync). The
# linker leaves out every function that the program does not use.
# A program without VECTOR=1 must run on a core without the vector unit.
$(ELF): $(SRCS) $(SDK_DEPS) $(wildcard *.h) | $(OUT)
ifneq ($(VECTOR)$(NEEDS_VECTOR),01)
	@rm -f $(OUT)/march $(BIN) $(OUT)/$(PROG).dis
	$(CC) $(CFLAGS) $(LDFLAGS) $(SDK_SRCS) $(SRCS) -lgcc -o $@
	$(if $(filter 0,$(VECTOR)),@bash $(SLOP_SDK)/no_vector.sh $(RISCV_PREFIX) $@ || { rm -f $@; exit 1; })
	@$(SIZE) $@
	@$(sdk_flags) > $(OUT)/march
else
	@echo "$(PROG) needs a core with the vector unit: make VECTOR=1 (docs/PROGRAMMING.md)" >&2; exit 1
endif

$(BIN): $(ELF)
	$(OBJCOPY) -O binary $< $@ || { rm -f $@; exit 1; }

$(OUT)/$(PROG).dis: $(ELF)
	$(OBJDUMP) -d -S $< > $@ || { rm -f $@; exit 1; }

$(OUT):
	mkdir -p $@

# ---- run on the RTL SoC simulator (sim/Makefile `soc_rtl_tb`) ----
SOC_RTL_TB := $(SLOP_ROOT)/$(SLOP_SIM)/soc_rtl_tb
MAX_CYCLES ?= 200000000
SIM_ARGS   ?=

run: $(BIN)
	$(MAKE) -C $(SLOP_ROOT)/sim $(SIM_VECTOR) ../$(SLOP_SIM)/soc_rtl_tb
	$(SOC_RTL_TB) $(MAX_CYCLES) $(SIM_ARGS) --load 0x80000000=$(abspath $(BIN)) \
	  --exit-string "SLOP TEST PASS $(PROG)" --fail-string "SLOP TEST FAIL"

clean:
	rm -rf $(OUT)
