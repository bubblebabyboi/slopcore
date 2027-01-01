// Runs random programs on builds of the core and on Spike.
//
//   random-programs [seeds=1-20] [jobs=2] [out=DIR] [spike=PATH]
//                   [vector=1] [directed=DIR|core-directed=DIR] SIMULATOR...
//
// Three programs for each seed:
// - one that fills the window of an out-of-order core,
// - one like it that also uses the test device and is interrupted by a timer
//   at random times (never on Spike),
// - one with every instruction and every kind of trap, in every mode.
// With directed=DIR instead the programs of that folder (kDirected), which
// draw their numbers from the seed themselves.
// With core-directed=DIR, the existing core tests with an HTIF exit. Spike
// is mandatory for these and each test runs once, with bus seed 1.
//
// Each runs on every simulator (builds of core_tb, each with options of its own if
// they are in one argument: "core_tb +x=1"), and on Spike if there is
// one. All must retire the same instructions with the same results.
//
// vector=0: the simulators have no vector unit (SLOP_VECTOR=0), and Spike gets none.
//
// What happened is counted (measure.cpp, coverage.cpp), and a run of 20 seeds
// or more fails if something that must happen never did. All counts are in
// DIR/counts.txt, next to the files of the programs that fail.
#include <algorithm>
#include <atomic>
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <thread>
#include <utility>

#include "programs.h"

namespace {

using std::string;
using std::to_string;

struct Options {
  uint64_t first = 1, last = 20;
  int jobs = 2;
  string out = "build/random-programs", spike, directed, gcc = "riscv64-unknown-elf-gcc";
  bool core_directed = false;
  std::vector<string> simulators;
};


// Spike as the core is, docs/VERIFICATION.md; v goes into the gap if the core has it.
// Spike counts up to 5,000 of --instructions for each trap.
const char kSpike[] = " --isa=rv64imafdcb", kSpikeVector[] = "v_zvl512b";
const char kSpikeOptions[] =
    "_zicsr_zifencei_zicntr_zbc_zbkb_zbkc_zbkx_zkne_zknd_zknh_zicond_zcb_svnapot_svadu"
    " --priv=msu --triggers=0 --pmpregions=16 --pmpgranularity=4 --wfi-as-nop"
    " --instructions=100000000 -l --log-commits";
const char kBus[] = " --mem-lat 1:6 --mem-gap 2 --mem-ready 70";

// The programs written by hand, and what defines a variant of one. The first ones run
// without the vector unit, too.
const struct { const char *name, *file, *defines; } kDirected[] = {
    {"bitmanip_crypto", "slop_bitmanip_crypto_test.S", ""},
    {"hint", "slop_hint_test.S", ""},
    {"pmp", "slop_pmp_test.S", ""},
    {"priv", "slop_priv_test.S", ""},
    {"pmp_whole64", "slop_pmp_test.S", " -DPMP_WHOLE64"},
    {"vector", "slop_vector_test.S", ""},
    {"vf_nanbox", "slop_vf_nanbox_test.S", ""},
    {"vfcvt_sew16", "slop_vfcvt_sew16_test.S", ""},
    {"viota", "slop_viota_test.S", ""},
    {"viota_sweep", "slop_viota_test.S", " -DVIOTA_SWEEP=1"},
    {"viota_vstart", "slop_viota_test.S", " -DVIOTA_VSTART=1"},
    {"viota_overlap", "slop_viota_test.S", " -DVIOTA_OVERLAP=1"},
};
constexpr size_t kScalar = 4;     // of kDirected
// A wrapper supplies the handler for single --expect-trap tests. The rest
// handle their own traps. Count the exceptions the assembly asks for even
// if all the builds and Spike agree on a shorter path through the test.
constexpr int kM = 3, kS = 1;
const struct {
  const char* name;
  std::vector<TrapCount> traps;
  bool wrapper = false;
} kCoreDirected[] = {
    {"trap_illegal", {{kM, 2}}, true}, {"trap_ebreak", {{kM, 3}}, true},
    {"trap_misalign", {{kM, 4}}, true}, {"trap_store_misalign", {{kM, 6}}, true},
    {"trap_ecall", {{kM, 11}}, true},
    // EXP checks. The vector paths add four load faults and one store fault.
    {"pmp_modes_directed", {{kM, 1}, {kM, 4, 2}, {kM, 5, 11, 4}, {kM, 6}, {kM, 7, 6, 1},
                            {kS, 1, 6}, {kS, 9}}},
    {"pmp_whole64_directed", {{kM, 5, 4}}},
    // TRAPS, ONETRAP and CASE macros each expect one illegal instruction.
    {"fpvec_nanbox_directed", {{kM, 2, 35}}}, {"vfcvt_sew16_directed", {{kM, 2, 27}}},
    {"viota_cases_directed", {{kM, 2, 4}}}, {"vstart_illegal_directed", {{kM, 2, 26}}}};
constexpr size_t kScalarCore = 6;
constexpr size_t kGenerated = 3;  // programs for a seed, without directed=
constexpr uint64_t kEnough = 20;  // seeds in which everything must happen

bool Call(const string& command) { return std::system(command.c_str()) == 0; }

string LastLine(const string& path) {
  std::ifstream in(path);
  string line, last;
  while (std::getline(in, line))
    if (!line.empty()) last = line;
  return last;
}

uint64_t ToHost(const string& gcc, const string& base) {
  const string nm = gcc.substr(0, gcc.rfind("gcc")) + "nm";
  if (!Call(nm + " --defined-only --extern-only " + base + ".elf > " + base + ".symbols")) return 0;
  std::ifstream in(base + ".symbols");
  uint64_t address;
  string type, symbol;
  while (in >> std::hex >> address >> type >> symbol)
    if (symbol == "tohost") return address;
  return 0;
}

// Runs program `which` of a seed everywhere; returns what went wrong.
string Program(const Options& o, uint64_t seed, size_t which, Counts* counts, Coverage* coverage) {
  const bool device = o.directed.empty() && which == 1, isa = o.directed.empty() && which == 2;
  string name = to_string(seed);
  if (o.core_directed) name = kCoreDirected[which].name;
  else if (!o.directed.empty()) name += string("-") + kDirected[which].name;
  else if (device) name += "-device";
  else if (isa) name += "-isa";
  const string base = o.out + "/" + name;
  string source = base + ".S", flags;
  if (!o.directed.empty()) {
    source = o.directed + "/" + (o.core_directed ? name + ".S" : kDirected[which].file);
    flags = string(" -Wl,--no-relax -DSLOP_VECTOR=") + (has_vectors ? "1" : "0");
    flags += o.core_directed ? " -DSPIKE_HTIF -Werror=undef" : " -DSEED=" + to_string(seed) + kDirected[which].defines;
    if (o.core_directed && kCoreDirected[which].wrapper)
      flags += " -include " + o.directed + "/spike_trap.h -DSPIKE_CAUSE=" +
               to_string(kCoreDirected[which].traps.front().cause);
  } else {
    std::ofstream(source) << (isa ? GenerateIsa(seed) : GenerateWindow(seed, device));
  }
  if (!Call(o.gcc + kMarch + " -static -mcmodel=medany -nostdlib -nostartfiles" +
            " -Wl,-n,--no-warn-rwx-segments,-Ttext=0x80000000,--section-start=.pages=0x8040a000" + flags +
            " " + source + " -o " + base + ".elf"))
    return "FAIL " + name + "\n  does not assemble\n";

  const uint64_t tohost = o.core_directed ? ToHost(o.gcc, base) : 0;
  if (o.core_directed && !tohost) return "FAIL " + name + "\n  missing tohost symbol\n";
  string wrong;
  Run first;
  std::vector<std::pair<string, Run>> others;
  auto check = [&](const string& where, const Run& run, bool ended, bool spike) {
    if (!ended) wrong += "  " + where + ": did not reach the end\n";
    if (o.core_directed) {
      const string error = CheckDirected(run, tohost, kCoreDirected[which].traps, spike);
      if (!error.empty()) wrong += "  " + where + ": " + error + "\n";
    }
    for (const Step& s : run) {
      if (s.trap || !Reserved(s.insn)) continue;
      char text[80];
      std::snprintf(text, sizeof text, ": executes %08x at %" PRIx64 ", which does not exist\n", s.insn, s.pc);
      wrong += "  " + where + text;
      break;
    }
    const string difference = Compare(first, run, spike);
    if (!difference.empty()) wrong += "  " + where + ": " + difference + "\n";
  };
  for (const string& simulator : o.simulators) {
    // core_tb wants the program first, then its options.
    const size_t space = std::min(simulator.find(' '), simulator.size());
    const string program = simulator.substr(0, space), options = simulator.substr(space);
    string where = simulator.substr(simulator.rfind('/', space) + 1);
    std::replace(where.begin(), where.end(), ' ', '_');
    const string file = base + "." + where;
    if (o.core_directed) std::filesystem::remove(file + ".trace");
    const bool passed =
        Call(program + " " + base + ".elf 5000000 --drain 64 +slop_trace=" + file + ".trace" + options + kBus +
             " --mem-seed " + to_string(seed) + (device ? " --irq-timer-every 300" : "") + " > " + file +
             ".log 2>&1");
    if (!passed) wrong += "  " + where + ": " + LastLine(file + ".log") + "\n";
    bool ended;
    Run run = ReadCore(file + ".trace", device, &ended, o.core_directed);
    if (&simulator == &o.simulators[0]) {
      first = run;
      if (isa) Cover(run, coverage);
      if (!isa && o.directed.empty()) {
        *counts = Measure(base + ".elf", file + ".trace", base + ".packed");
        if (counts->empty()) wrong += "  the core model cannot read the trace\n";
      }
    }
    check(where, run, ended, false);
    if (o.core_directed && &simulator != &o.simulators[0]) others.emplace_back(where, std::move(run));
  }
  if (!o.spike.empty() && !device) {
    if (o.core_directed) std::filesystem::remove(base + ".spike");
    if (!Call(o.spike + kSpike + (has_vectors ? kSpikeVector : "") + kSpikeOptions + " --log=" + base + ".spike " + base + ".elf > " + base + ".spike.log 2>&1"))
      wrong += "  Spike: " + LastLine(base + ".spike.log") + "\n";
    bool ended;
    const Run run = ReadSpike(base + ".spike", &ended, o.core_directed);
    check("Spike", run, ended, true);
    // Also compare each additional directed build directly against Spike.
    for (const auto& [where, other] : others) {
      const string difference = Compare(other, run, true);
      if (!difference.empty()) wrong += "  " + where + " vs Spike: " + difference + "\n";
    }
    if (!o.core_directed) (*counts)["instructions compared with Spike"] = run.size();
  }
  if (!wrong.empty()) return "FAIL " + name + "\n" + wrong;
  if (o.core_directed) {
    const size_t traps = std::count_if(first.begin(), first.end(), [](const Step& s) { return s.trap; });
    (*counts)["directed instructions compared with Spike"] = first.size() - traps;
    (*counts)["directed traps compared with Spike"] = traps;
    std::printf("PASS %s: %zu retired, %zu traps\n", name.c_str(), first.size() - traps, traps);
    return "";  // Keep the ELFs and their traces for inspection.
  }
  for (const auto& f : std::filesystem::directory_iterator(o.out))
    if (f.path().string().compare(0, base.size() + 1, base + ".") == 0) std::filesystem::remove(f.path());
  return "";
}

}  // namespace

int main(int argc, char** argv) {
  Options o;
  bool seeded = false;
  if (const char* gcc = std::getenv("RISCV_GCC")) o.gcc = gcc;
  for (int i = 1; i < argc; i++) {
    const string a = argv[i], value = a.substr(a.find('=') + 1);
    if (a.rfind("seeds=", 0) == 0) {
      seeded = true;
      o.first = o.last = std::strtoull(value.c_str(), nullptr, 10);
      if (value.find('-') != string::npos)
        o.last = std::strtoull(value.c_str() + value.find('-') + 1, nullptr, 10);
    } else if (a.rfind("jobs=", 0) == 0) {
      o.jobs = std::max(1, std::atoi(value.c_str()));
    } else if (a.rfind("out=", 0) == 0) {
      o.out = value;
    } else if (a.rfind("spike=", 0) == 0) {
      o.spike = value;
    } else if (a.rfind("vector=", 0) == 0) {
      if (value != "0" && value != "1") {
        std::fprintf(stderr, "vector must be 0 or 1, not %s\n", value.c_str());
        return 2;
      }
      has_vectors = value == "1";
    } else if (a.rfind("directed=", 0) == 0 || a.rfind("core-directed=", 0) == 0) {
      if (value.empty() || !o.directed.empty()) {
        std::fprintf(stderr, "expected one directed source directory\n");
        return 2;
      }
      o.core_directed = a.rfind("core-directed=", 0) == 0;
      o.directed = value;
    } else {
      o.simulators.push_back(a);
    }
  }
  if (o.core_directed) {
    if (o.spike.empty() || seeded) {
      std::fprintf(stderr, "core-directed requires spike=PATH and takes no seeds\n");
      return 2;
    }
    o.last = o.first;
  }
  if (o.simulators.empty() || o.last < o.first) {
    std::fprintf(stderr, "random-programs [seeds=1-20] [jobs=2] [out=DIR] [spike=PATH] [vector=1]"
                         " [directed=DIR|core-directed=DIR] SIMULATOR...\n");
    return 2;
  }
  std::filesystem::create_directories(o.out);
  if (o.core_directed && std::filesystem::equivalent(o.out, o.directed)) {
    std::fprintf(stderr, "core-directed needs a separate output directory\n");
    return 2;
  }

  const size_t each = o.core_directed ? (has_vectors ? std::size(kCoreDirected) : kScalarCore) :
                      o.directed.empty() ? kGenerated : has_vectors ? std::size(kDirected) : kScalar;
  const size_t programs = each * size_t(o.last - o.first + 1);
  std::atomic<size_t> next{0};
  std::mutex mutex;
  Counts total;
  Coverage coverage;
  int failed = 0;
  auto work = [&] {
    for (size_t i; (i = next++) < programs;) {
      Counts counts;
      Coverage covered;
      const string wrong = Program(o, o.first + i / each, i % each, &counts, &covered);
      const std::lock_guard<std::mutex> lock(mutex);
      Add(covered, &coverage);
      for (const auto& [what, count] : counts)
        total[what] = what == kLongest ? std::max(total[what], count) : total[what] + count;
      if (wrong.empty()) continue;
      failed++;
      std::printf("%s", wrong.c_str());
      std::fflush(stdout);
    }
  };
  std::vector<std::thread> pool;
  for (int i = 0; i < o.jobs; i++) pool.emplace_back(work);
  for (std::thread& t : pool) t.join();

  bool all = true;
  const bool enough = o.last - o.first + 1 >= kEnough;
  auto report = [&](const string& what, uint64_t count) {
    std::printf("%10" PRIu64 "  %s%s\n", count, what.c_str(), count || !enough ? "" : ": NEVER HAPPENED");
    all &= count > 0 || !enough;
  };
  for (const auto& [what, count] : total) report(what, count);
  if (o.directed.empty()) {
    const Counts counts = Name(coverage, o.gcc, o.out + "/names");
    std::ofstream list(o.out + "/counts.txt");
    for (const auto& [what, count] : counts) list << count << "\t" << what << "\n";
    // Too many to print: only how many there are, and those that are missing.
    std::vector<string> must = IsaInstructions();
    for (const string& what : MustHappen()) must.push_back(what);
    size_t reached = 0;
    for (const string& what : must) {
      if (counts.count(what)) reached++;
      else if (enough) report(what, 0);
    }
    std::printf("%zu of %zu kinds of instructions, CSRs and situations\n", reached, must.size());
  }
  std::printf("%s: %zu on %zu builds%s, %d failed\n", o.core_directed ? "spike-directed" : "random programs",
              programs, o.simulators.size(),
              o.spike.empty() ? "" : " and Spike", failed);
  return failed || !all;
}
