# Run from the repository root. A board-side build needs just the client target.
src := scripts/aws-ci/native
out := build/aws/native
CXXFLAGS ?= -O1 -g0
flags = $(CPPFLAGS) $(CXXFLAGS) -std=c++17 -Wall -Wextra
libs = $(LDFLAGS) -lcurl
controllers := dispatch pr publish report
tests := $(patsubst $(src)/%.cpp,$(out)/%,$(wildcard $(src)/*_test.cpp))
headers := $(wildcard $(src)/*.hpp)
.PHONY: check release client
check: $(tests)
	@set -e; for test in $(tests); do echo "$$test"; "$$test"; done
$(out):
	mkdir -p $@
$(out)/native.o: $(src)/native.cpp $(src)/native.hpp | $(out)
	$(CXX) $(flags) -c $< -o $@
$(out)/%_test: $(src)/%_test.cpp $(headers) $(out)/native.o
	$(CXX) $(flags) $< $(out)/native.o $(libs) -o $@
$(out)/%/bootstrap: $(src)/controller.cpp $(headers) $(out)/native.o
	mkdir -p $(@D)
	$(CXX) $(flags) -DCI_$(shell echo $* | tr a-z A-Z) $< $(out)/native.o $(libs) -o $@
$(out)/%.zip: $(out)/%/bootstrap
	zip -qjX $@ $<
release: $(addprefix $(out)/,$(addsuffix .zip,$(controllers)))
	cd $(out) && sha256sum $(addsuffix .zip,$(controllers)) > SHA256SUMS
client: $(out)/slopcore-ci
$(out)/slopcore-ci: $(src)/client.cpp $(headers) $(out)/native.o
	$(CXX) $(flags) $< $(out)/native.o $(libs) -o $@
