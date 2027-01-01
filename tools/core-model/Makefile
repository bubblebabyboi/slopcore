# Core model: how many cycles a program takes on the in-order core and on the
# out-of-order core. See docs/CORE_MODEL.md.

BUILD    ?= ../../build/core-model
CXX      ?= c++
CXXFLAGS ?= -O2
CXXFLAGS += -std=c++17 -Wall -Wextra

SRCS := main.cpp accuracy.cpp config.cpp check.cpp trace.cpp predictor.cpp inorder.cpp ooo.cpp
HDRS := accuracy.h config.h trace.h predictor.h bpred.h jpred.h cache.h model.h
PLUGIN := $(BUILD)/libqemu_trace.so
PREDICTIONS := $(BUILD)/core-model predictions design btb=256 indirect=0,3 : tests/interp.trc.gz tests/coremark.trc.gz

all: $(BUILD)/core-model $(BUILD)/misses

$(BUILD)/core-model: $(SRCS) $(HDRS)
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) $(SRCS) -o $@

$(BUILD)/misses: misses.cpp trace.cpp predictor.cpp $(HDRS)
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) misses.cpp trace.cpp predictor.cpp -o $@

# The recorder of record_qemu.sh, which fetches qemu-plugin.h first.
plugin: $(PLUGIN)
$(PLUGIN): qemu_trace.cpp trace.cpp trace.h
	$(CXX) $(CXXFLAGS) -shared -fPIC -I$(BUILD)/qemu $$(pkg-config --cflags glib-2.0) \
	  qemu_trace.cpp trace.cpp -o $@

# Seconds, no simulator. New numbers after a wanted change of the model:
# make check-accept.
check: $(BUILD)/core-model $(BUILD)/misses
	$(BUILD)/core-model check : tests/*.trc.gz > $(BUILD)/check.txt || { cat $(BUILD)/check.txt; false; }
	diff tests/expected.txt $(BUILD)/check.txt
	$(PREDICTIONS) > $(BUILD)/predictions.tsv
	diff tests/predictions.tsv $(BUILD)/predictions.tsv
	bash tests/f2_presets.sh $(BUILD)/core-model
	bash tests/memory.sh $(BUILD)/core-model
	bash tests/accuracy.sh $(BUILD)/core-model
	bash tests/pack_sfence.sh $(BUILD)/core-model
	@! $(BUILD)/core-model predictions design + today : tests/interp.trc.gz > $(BUILD)/invalid.tsv 2>/dev/null
	@test ! -s $(BUILD)/invalid.tsv
	@tail -1 $(BUILD)/check.txt
	$(BUILD)/misses check
	$(BUILD)/misses tests/*.trc.gz > $(BUILD)/misses.txt
	awk '$$1 == "gaps" { exit $$2 > 0 }' $(BUILD)/misses.txt

check-accept: $(BUILD)/core-model
	$(BUILD)/core-model check : tests/*.trc.gz > tests/expected.txt
	$(PREDICTIONS) > tests/predictions.tsv

.PHONY: all plugin check check-accept
