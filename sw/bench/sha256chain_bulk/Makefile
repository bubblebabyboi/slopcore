# Bulk hashing benchmark (../sha256chain/README.md). Built with the Slopcore
# SDK; run by the performance harness:
# make -C sim perf BENCHES=sha256chain_bulk. `make` here builds
# build/sha256chain_bulk.{elf,bin,dis}; `make run` runs it on soc_rtl_tb.
# ../sha256chain/gen_kat.cpp runs on the host: it computes the expected
# digests for this buffer size.
PROG      := sha256chain_bulk
NEEDS_VECTOR := 1
SLOP_SDK := ../../sdk
OUT       ?= build
COMMON    := ../sha256chain
SRCS      := sha256chain_bulk.c $(COMMON)/sha256_sw.c $(COMMON)/sha256_rvv.c \
             $(COMMON)/sha256_kat.c

# KiB hashed per region (the harness passes bench.json's "iterations").
BENCH_ITERATIONS ?= 64

KAT_H := $(OUT)/sha256chain_bulk_kat_$(BENCH_ITERATIONS).h
# Every function starts on an I$ line (why: ../sha256chain/Makefile).
EXTRA_CFLAGS += -falign-functions=64
EXTRA_CFLAGS += -DSHA256CHAIN_KIB=$(BENCH_ITERATIONS) \
                -DSHA256CHAIN_KAT_H='"$(notdir $(KAT_H))"' -I$(OUT) -I$(COMMON)

include $(SLOP_SDK)/sdk.mk

$(ELF): $(KAT_H) $(COMMON)/sha256_bench.h

HOST_CXX ?= c++
$(OUT)/gen_kat: $(COMMON)/gen_kat.cpp | $(OUT)
	$(HOST_CXX) -std=c++17 -O1 -Wall -Wextra -Werror -o $@ $<

$(KAT_H): $(OUT)/gen_kat
	$< bulk $(BENCH_ITERATIONS) > $@.tmp && mv $@.tmp $@
