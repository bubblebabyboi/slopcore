# Example: see sha256.c. Build with `make`, run on the RTL SoC with `make run`.
PROG      := sha256
SLOP_SDK := ../../sdk
# On this core the plain C is much slower with GCC's vector code.
EXTRA_CFLAGS += -fno-tree-vectorize
include $(SLOP_SDK)/sdk.mk
