# Slopcore F2 host runtime (issue #54). On an F2 instance (or the Developer
# AMI): build the SDK library once (aws-fpga/sdk/userspace/
# mkall_fpga_mgmt_tools.sh, or source aws-fpga/sdk_setup.sh), then
# `make -C fpga/host SDK_DIR=<aws-fpga>/sdk`. Links libfpga_mgmt.a
# statically when present, so the binary runs without the SDK
# installed system-wide (the AFI management tools still need it).
SDK_DIR ?= $(HOME)/src/project_data/aws-fpga/sdk
CC      ?= gcc
CFLAGS  ?= -O2 -g -std=gnu11 -Wall -Wextra -Werror
CPPFLAGS += -I$(SDK_DIR)/userspace/include
LDFLAGS += -L$(SDK_DIR)/userspace/lib
LDLIBS  += -lfpga_mgmt -lrt -lpthread

slop_host: slop_host.c clock_measure.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -o $@ $< $(LDFLAGS) $(LDLIBS)

TEST_BUILD ?= ../../build/host-test

# Payload checks for the future packet mailbox. No SDK, TAP or FPGA.
.PHONY: test-net
test: test-net
test-net: $(TEST_BUILD)/test_net_frame $(TEST_BUILD)/test_net_ingress
	$(TEST_BUILD)/test_net_frame
	$(TEST_BUILD)/test_net_ingress

$(TEST_BUILD)/test_net_ingress: net_frame.cpp net_frame.h net_ingress.cpp net_ingress.h test/test_net_ingress.cpp
	mkdir -p $(TEST_BUILD)
	$(CXX) $(CXXFLAGS) -std=c++17 -Wall -Wextra -Werror -o $@ net_frame.cpp net_ingress.cpp test/test_net_ingress.cpp

$(TEST_BUILD)/test_net_frame: net_frame.cpp net_frame.h test/test_net_frame.cpp
	mkdir -p $(TEST_BUILD)
	$(CXX) $(CXXFLAGS) -std=c++17 -Wall -Wextra -Werror -o $@ net_frame.cpp test/test_net_frame.cpp

# Host-side test without an FPGA or the SDK (#75): slop_host.c built
# against test/slop_host_mock.c (a mock of the SDK and of the Slopcore CL),
# then test/test_slop_host.c runs the F2 Linux flow on it with
# relative and absolute image paths. Linux: the real host build (mmap,
# copy threads); other hosts: the co-simulation seam (-DSV_TEST).
TEST_CFLAGS := -O1 -g -std=gnu11 -Wall -Wextra -Werror -fsanitize=undefined -fno-sanitize-recover=undefined $(if $(filter Linux,$(shell uname -s)),,-DSV_TEST)
$(TEST_BUILD)/slop_host_mock: slop_host.c clock_measure.h test/slop_host_mock.c $(wildcard test/mock/*.h) cosim/slop_host_cosim.h
	mkdir -p $(TEST_BUILD)
	$(CC) -Itest/mock $(TEST_CFLAGS) -o $@ test/slop_host_mock.c -lpthread

$(TEST_BUILD)/test_slop_host: test/test_slop_host.c
	mkdir -p $(TEST_BUILD)
	$(CC) $(TEST_CFLAGS) -o $@ $<

$(TEST_BUILD)/test_clock: test/test_clock.c clock_measure.h
	mkdir -p $(TEST_BUILD)
	$(CC) $(TEST_CFLAGS) -o $@ $<

test-clock: $(TEST_BUILD)/test_clock
	$(TEST_BUILD)/test_clock

test: test-clock $(TEST_BUILD)/slop_host_mock $(TEST_BUILD)/test_slop_host
	$(TEST_BUILD)/test_slop_host $(TEST_BUILD)/slop_host_mock

clean:
	rm -f slop_host
	rm -rf $(TEST_BUILD)
.PHONY: clean test test-clock
