# Speed of the SDK's crypto library against plain C (README.md). Built with
# the Slopcore SDK; run by the performance harness:
# make -C sim perf BENCHES=crypto_lib.
PROG     := crypto_lib
SLOP_SDK := ../../sdk
OUT      ?= build
SRCS     := main.c $(OUT)/c_crypto_lib.c

# Calls per region (the harness passes bench.json's "iterations").
BENCH_ITERATIONS ?= 4
ifeq ($(BASELINE_64K),1)
PROG := crypto_lib_64k
EXTRA_CFLAGS += -DCRYPTO_LAST_BYTES=65536
else
EXTRA_CFLAGS += -DCRYPTO_LAST_BYTES=8192
endif
# Every function starts on an I$ line (why: ../sha256chain/Makefile).
EXTRA_CFLAGS += -falign-functions=64 -DBENCH_ITERATIONS=$(BENCH_ITERATIONS) -I$(OUT) -I.

include $(SLOP_SDK)/sdk.mk

# Keep the benchmark harness's 8 KiB inputs and region labels separate.
.PHONY: baseline
baseline:
	$(MAKE) OUT="$(OUT)/baseline" VECTOR=0 BASELINE_64K=1 BENCH_ITERATIONS=4 all

# The plain C side: the library with other names, so that it includes
# c_crypto.h instead of slop_crypto.h. IN_ORDER suits the instructions, not C.
$(OUT)/c_%: $(SLOP_SDK)/lib/slop_% | $(OUT)
	sed 's/slop_/c_/g; s/SLOP_/C_/g; s/^#define IN_ORDER.*/#define IN_ORDER/' $< > $@
$(OUT)/c_%: $(SLOP_SDK)/include/slop_% | $(OUT)
	sed 's/slop_/c_/g; s/SLOP_/C_/g' $< > $@
$(ELF): $(OUT)/c_crypto_lib.h
