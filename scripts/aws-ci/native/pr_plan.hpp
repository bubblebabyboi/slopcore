#pragma once
#include "dispatch.hpp"
#include <algorithm>
#include <regex>
#include <stdexcept>
#include <string>
#include <vector>

namespace ci::pull {
using Names = std::vector<std::string>;

// CodeBuild equivalents of scripts/ci_plan.sh and the clean, formal and
// Debian workflows. Feed both sides of renames, as for git diff --no-renames.
inline Names plan(const Names& files, bool full = false) {
  // A filename alone cannot tell us which sim/Makefile recipes changed.
  static const std::regex every_group(R"(^(\.github/(workflows/(core-regression|directed)\.yml|actions/)|scripts/ci_|sim/Makefile$))");
  static const std::regex elsewhere(
    R"(^(docs/|[^:]*\.md$|LICENSE$|\.gitignore$|Makefile$|)"
    R"(\.github/workflows/(clean-install|compliance|debian-qemu|formal|full-regression|random-programs|regression)\.yml|)"
    R"((tb/formal|regs|scripts|fpga|tools/(act-generator|act-tests|linux-check|benchmarks))/|)"
    R"(sw/(act4-core|linux|qemu|testfloat|bench|examples|fpga-tests|sdk|soc-tests)/))");
  static const std::regex skip_unit(R"(^(sw|tools/random-programs)/)");
  static const std::regex skip_code(
    R"(^rtl/(fpga|soc)/|^tb/cpp/(alu|axi|bext|bpred|crypto|csr|dcache|decoder|fpga|fpu|icache|jpred|)"
    R"(l2cache|mmu|muldiv|ooo|plic|regfile|rvc|slop_host|soc|tlb2)[a-z0-9_]*\.(cpp|h|vlt)$)");
  static const std::regex reference(R"(^(rtl/core/slop_(pkg|core|fetch|dcache|alu|bext|regfile|fpregfile)\.sv|tools/random-programs/))");
  static const std::regex core(R"(^rtl/(core/slop_(pkg|decoder|csr|fpu)|ooo/slop_ooo_(core|head|decode))\.sv)");
  static const std::regex sdk(
    R"(^(sw/(sdk|examples|soc-tests|bench)/|rtl/soc/|tools/benchmarks/|sim/perf\.mk|)"
    R"(rtl/core/slop_perf|tb/cpp/soc_|scripts/qemu_slop_boot\.sh))");
  static const std::regex crypto(
    R"(^(sw/(sdk/|core-tests/gen_random|examples/aes/)|rtl/(core/slop_(aes|bext|clmul|crypto)|)"
    R"(ooo/slop_ooo_slow|fpga/slop_fpga_top)|scripts/qemu_slop_boot\.sh))");
  static const std::regex image(
    R"(^rtl/((fpga|soc)/|core/slop_(pkg|.cache|cache_pkg|bus_arb|cpu)|ooo/slop_ooo_dcache|slop_soc_files\.mk$)|)"
    R"(^(sw/(fpga|soc)-tests/|fpga/|tb/cpp/(fpga_|slop_host|axi4_slave_model)))");
  static const std::regex clean(R"(^(\.github/workflows/clean-install\.yml$|scripts/(install_deps|setup)\.sh$|Makefile$|fpga/test/))");
  static const std::regex formal(
    R"(^(\.github/workflows/formal\.yml$|scripts/install_formal\.sh$|sim/Makefile$|fpga/test/ram\.ys$|tb/formal/|rtl/ooo/)|)"
    R"(^rtl/core/slop_(alu|amo|bext|bext_pkg|bpred|bus_arb|cache_pkg|dcache|decoder|icache|jpred|pkg|)"
    R"(rvc|sram_sp|tlb2|vec_pkg|vlegal|vregfile)\.sv$|^rtl/fpga/slop_(fifo|l2_ram|l2cache|mbus_axi4|axi_memeng)\.sv$)");
  static const std::regex debian(
    R"(^(\.github/workflows/debian-qemu\.yml$|sw/linux/|tools/linux-check/|scripts/(build_dtbs|build_debian_rootfs|qemu_slop_boot)\.sh$)|)"
    R"(^sw/(sdk/(include/slop_(time|crypto[^/]*)\.h$|lib/slop_crypto_lib\.c$)|examples/(aes|crypto_instr)/))");
  static const std::regex invalid(R"((^|/)\.{0,2}(/|$))"), quoted(R"([^ -~]|["\\])");

  // Preserve insertion order in the saved plan, including on retries.
  Names lanes = full ? ci::all() : Names{"rtl", "vector"};
  auto add = [&](const std::string& lane) {
    if (std::find(lanes.begin(), lanes.end(), lane) == lanes.end()) lanes.push_back(lane);
  };
  for (const auto& file : files) {
    auto matches = [&](const std::regex& rule) { return std::regex_search(file, rule); };
    if (file.empty() || file.find('\0') != std::string::npos || matches(invalid))
      throw std::runtime_error("Invalid PR path");
    bool every = matches(every_group) ||
      (file.rfind("scripts/aws-ci/", 0) == 0 && file.compare(file.size()-3, 3, ".md") != 0);
    // Unknown files get both groups. Git may also quote unusual paths.
    bool common = every || matches(quoted);
    bool relevant = !matches(elsewhere);
    if (common || (relevant && !matches(skip_unit))) add("unit"); // includes bridge
    if (common || (relevant && !matches(skip_code))) {
      add("scalar");    // open, FPGA, random, ISA and smoke
      add("reference"); // quick directed, MMU off and random
    }
    if (matches(reference)) add("reference");
    if (every || matches(core) || matches(sdk)) add("sdk");
    if (every || matches(crypto)) add("crypto");
    if (every || matches(core) || matches(image)) add("soc"); // includes L2
    if (matches(clean)) add("clean");
    if (matches(formal)) add("formal");
    if (matches(debian)) {
      add("debian");
      add("debian-v1");
    }
  }
  return lanes;
}
} // namespace ci::pull
