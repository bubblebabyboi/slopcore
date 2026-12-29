# Linux check: boots Slopcore Debian in QEMU or on the FPGA, logs in over the
# console and tests it. See docs/LINUX.md.

BUILD  ?= ../../build/linux-check
CC     ?= cc
CFLAGS ?= -O2 -g
CFLAGS += -std=gnu11 -Wall -Wextra -Wno-missing-field-initializers -Werror

all: $(BUILD)/qemu_slop_check

$(BUILD)/%: %.c
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) -o $@ $< -lutil

$(BUILD)/%: test/%.c
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) -o $@ $<

# About 20 seconds, no QEMU.
test: $(BUILD)/qemu_slop_check $(BUILD)/fake_console
	bash test/run.sh $(BUILD)

.PHONY: all test
