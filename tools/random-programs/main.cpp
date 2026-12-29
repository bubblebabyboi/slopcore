// Runs random programs on builds of the core and on Spike.
//
//   random-programs [seeds=1-20] [jobs=2] [out=DIR] [spike=PATH]
//                   [vector=1] [directed=DIR] SIMULATOR...
//
// Three programs for each seed:
// - one that fills the window of an out-of-order core,
// - one like it that also uses the test device and is interrupted by a timer
//   at random times (never on Spike),
// - one with every instruction and every kind of trap, in every mode.
// With directed=DIR instead the programs of that folder (kDirected), which
// draw their numbers from the seed themselves.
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

#include "programs.h"

namespace {

using std::string;
using std::to_string;

struct Options {
  uint64_t first = 1, last = 20;
  int jobs = 2;
  string out = "build/random-programs", spike, directed, gcc = "riscv64-unknown-elf-gcc";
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

// Runs program `which` of a seed everywhere; returns what went wrong.
string Program(const Options& o, uint64_t seed, size_t which, Counts* counts, Coverage* coverage) {
  const bool device = o.directed.empty() && which == 1, isa = o.directed.empty() && which == 2;
  const string name =
      to_string(seed) + (!o.directed.empty() ? string("-") + kDirected[which].name : device ? "-device" : isa ? "-isa" : "");
  const string base = o.out + "/" + name;
  string source = base + ".S", flags;
  if (!o.directed.empty()) {
    source = o.directed + "/" + kDirected[which].file;
    flags = " -Wl,--no-relax -DSEED=" + to_string(seed) + " -DSLOP_VECTOR=" + (has_vectors ? "1" : "0") + kDirected[which].defines;
  } else {
    std::ofstream(source) << (isa ? GenerateIsa(seed) : GenerateWindow(seed, device));
  }
  if (!Call(o.gcc + kMarch + " -static -mcmodel=medany -nostdlib -nostartfiles" +
            " -Wl,-n,--no-warn-rwx-segments,-Ttext=0x80000000,--section-start=.pages=0x8040a000" + flags +
            " " + source + " -o " + base + ".elf"))
    return "FAIL " + name + "\n  does not assemble\n";

  string wrong;
  Run first;
  auto check = [&](const string& where, const Run& run, bool ended) {
    if (!ended) wrong += "  " + where + ": did not reach the end\n";
    for (const Step& s : run) {
      if (s.trap || !Reserved(s.insn)) continue;
      char text[80];
      std::snprintf(text, sizeof text, ": executes %08x at %" PRIx64 ", which does not exist\n", s.insn, s.pc);
      wrong += "  " + where + text;
      break;
    }
    const string difference = Compare(first, run, where == "Spike");
    if (!difference.empty()) wrong += "  " + where + ": " + difference + "\n";
  };
  for (const string& simulator : o.simulators) {
    // core_tb wants the program first, then its options.
    const size_t space = std::min(simulator.find(' '), simulator.size());
    const string program = simulator.substr(0, space), options = simulator.substr(space);
    string where = simulator.substr(simulator.rfind('/', space) + 1);
    std::replace(where.begin(), where.end(), ' ', '_');
    const string file = base + "." + where;
    const bool passed =
        Call(program + " " + base + ".elf 5000000 --drain 64 +slop_trace=" + file + ".trace" + options + kBus +
             " --mem-seed " + to_string(seed) + (device ? " --irq-timer-every 300" : "") + " > " + file +
             ".log 2>&1");
    if (!passed) wrong += "  " + where + ": " + LastLine(file + ".log") + "\n";
    bool ended;
    const Run run = ReadCore(file + ".trace", device, &ended);
    if (&simulator == &o.simulators[0]) {
      first = run;
      if (isa) Cover(run, coverage);
      if (!isa && o.directed.empty()) {
        *counts = Measure(base + ".elf", file + ".trace", base + ".packed");
        if (counts->empty()) wrong += "  the core model cannot read the trace\n";
      }
    }
    check(where, run, ended);
  }
  if (!o.spike.empty() && !device) {
    if (!Call(o.spike + kSpike + (has_vectors ? kSpikeVector : "") + kSpikeOptions + " --log=" + base + ".spike " + base + ".elf > " + base + ".spike.log 2>&1"))
      wrong += "  Spike: " + LastLine(base + ".spike.log") + "\n";
    bool ended;
    const Run run = ReadSpike(base + ".spike", &ended);
    check("Spike", run, ended);
    (*counts)["instructions compared with Spike"] = run.size();
  }
  if (!wrong.empty()) return "FAIL " + name + "\n" + wrong;
  for (const auto& f : std::filesystem::directory_iterator(o.out))
    if (f.path().string().compare(0, base.size() + 1, base + ".") == 0) std::filesystem::remove(f.path());
  return "";
}

}  // namespace

int main(int argc, char** argv) {
  Options o;
  if (const char* gcc = std::getenv("RISCV_GCC")) o.gcc = gcc;
  for (int i = 1; i < argc; i++) {
    const string a = argv[i], value = a.substr(a.find('=') + 1);
    if (a.rfind("seeds=", 0) == 0) {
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
    } else if (a.rfind("directed=", 0) == 0) {
      o.directed = value;
    } else {
      o.simulators.push_back(a);
    }
  }
  if (o.simulators.empty() || o.last < o.first) {
    std::fprintf(stderr, "random-programs [seeds=1-20] [jobs=2] [out=DIR] [spike=PATH] [vector=1] [directed=DIR]"
                         " SIMULATOR...\n");
    return 2;
  }
  std::filesystem::create_directories(o.out);

  const size_t each = o.directed.empty() ? kGenerated : has_vectors ? std::size(kDirected) : kScalar;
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
  std::printf("random programs: %zu on %zu builds%s, %d failed\n", programs, o.simulators.size(),
              o.spike.empty() ? "" : " and Spike", failed);
  return failed || !all;
}
