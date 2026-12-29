// Runs the benchmarks and writes the reports, see docs/PERFORMANCE.md.
#include <cstdio>

#include "benchmarks.h"

namespace {

using std::string;

const char kUsage[] =
    "benchmarks report RESULTS [clock_mhz=\"62.5 100\"] [md=FILE] [csv=FILE]\n"
    "benchmarks diff A B [md=FILE]\n"
    "benchmarks micro RESULTS [md=FILE]\n"
    "benchmarks kernels RESULTS [md=FILE] [csv=FILE]\n"
    "    RESULTS: a results.json, or the directory with it. Without md= the\n"
    "    report goes to the terminal.\n"
    "benchmarks run NAME=VALUE...\n"
    "    make -C sim perf calls this, in the root of the repository.\n";

// The options of a command, and how many files it reads.
struct Command {
  std::vector<string> options;
  size_t files;
};
const std::map<string, Command> kCommands = {
    {"report", {{"clock_mhz", "md", "csv"}, 1}},
    {"diff", {{"md"}, 2}},
    {"micro", {{"md"}, 1}},
    {"kernels", {{"md", "csv"}, 1}},
    {"run",
     {{"out", "benches", "variants", "iterations", "max_cycles", "jobs", "repeat", "clock_mhz", "riscv_prefix", "vector",
       "soc_args", "axi_args"},
      0}}};

}  // namespace

int main(int argc, char** argv) {
  const string name = argc > 1 ? argv[1] : "";
  const auto command = kCommands.find(name);
  std::map<string, string> options;
  std::vector<string> files;
  bool good = command != kCommands.end();
  for (int i = 2; good && i < argc; i++) {
    const string a = argv[i], key = a.substr(0, a.find('='));
    bool known = name == "run" && key.find(':') != string::npos;  // soc:default=TESTBENCH
    for (const string& option : command->second.options) known |= option == key;
    if (known && key != a) options[key] = a.substr(key.size() + 1);
    else files.push_back(a);
  }
  if (!good || files.size() != command->second.files) {
    std::fputs(kUsage, stderr);
    return 2;
  }
  if (name == "run") return RunBenchmarks(options);

  const Results results = Load(files[0]);
  string text, csv;
  if (name == "report") {
    text = Report(results, Clocks(options["clock_mhz"]));
    csv = ReportCsv(results);
  } else if (name == "diff") {
    text = Diff(results, Load(files[1]));
  } else if (name == "micro") {
    text = Micro(results);
  } else {
    text = Kernels(results, &csv);
  }
  if (options.count("csv")) WriteFile(options["csv"], csv);
  if (options.count("md")) WriteFile(options["md"], text);
  else if (std::fputs(text.c_str(), stdout) < 0 || std::fflush(stdout)) Fail("cannot write the report");
  return 0;
}
