// Runs the benchmarks of sw/bench on the simulated core and writes the
// reports (docs/PERFORMANCE.md).
#ifndef SLOP_BENCHMARKS_H_
#define SLOP_BENCHMARKS_H_

#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <utility>
#include <vector>

// ---- json.cpp ----

// A JSON value. A number keeps its text and an object its order, so what was
// read is written again as it was.
struct Json {
  enum Kind { kNull, kBool, kNumber, kString, kList, kObject };
  Kind kind = kNull;
  std::string text;                                 // of a bool, number or string
  std::vector<std::pair<std::string, Json>> items;  // of a list (without names) or an object

  Json() = default;
  Json(bool b) : kind(kBool), text(b ? "true" : "false") {}
  Json(int n) : Json(int64_t(n)) {}
  Json(int64_t n) : kind(kNumber), text(std::to_string(n)) {}
  Json(const char* s) : kind(kString), text(s) {}
  Json(std::string s) : kind(kString), text(std::move(s)) {}

  int64_t integer() const { return std::stoll(text); }
  double number() const { return std::stod(text); }
  bool is_true() const { return kind == kBool && text == "true"; }
  const Json* find(const std::string& name) const;       // null if it is not there, or null
  const Json& operator[](const std::string& name) const;  // must be there
  std::string get(const std::string& name) const;         // its text, or empty
};
Json Object(std::vector<std::pair<std::string, Json>> items);
Json List(const std::vector<Json>& values);
Json ReadJson(const std::string& path);
std::string ToText(const Json& value, int depth = 0);

// ---- results.cpp ----

[[noreturn]] void Fail(const std::string& message);
std::string ReadFile(const std::string& path);
void WriteFile(const std::string& path, const std::string& text);
std::vector<std::string> Words(const std::string& text);
std::vector<double> Clocks(const std::string& text);  // MHz
std::string Join(const std::vector<std::string>& parts, const std::string& between);

std::string Fixed(double value, int digits);       // 1234.5
std::string Commas(double value, int digits = 0);  // 1,234.5
std::string Percent(double part, double whole);    // "-" of nothing
// Markdown: a line of a table, and the line under its head with `left` columns
// of text and `right` columns of numbers.
std::string Line(const std::vector<std::string>& cells);
std::string Rule(size_t left, size_t right);

// One region of one simulation, as results.json has it.
struct Run {
  std::string bench, variant, label, mem, config, testbench, work_unit, bin_sha256;
  int64_t region = 0, rep = 0, iterations = 0, hw_cycles = 0, hw_instret = 0;
  std::optional<int64_t> window, baseline;  // other regions of the same simulation
  double bytes = 0, work = 0;               // of an iteration, 0: not given
  std::vector<std::string> metrics;
  std::map<std::string, std::string> counters;

  const std::string& text(const std::string& counter) const;  // must be there
  int64_t operator[](const std::string& counter) const { return std::stoll(text(counter)); }
  int64_t count(const std::string& counter, int64_t otherwise = 0) const;
};
struct Results {
  std::string path;
  Json meta;
  std::vector<Run> runs;  // the valid ones
  size_t failed = 0;
};
Results Load(const std::string& path);  // results.json, or the directory with it

// The first of the repeats, by benchmark, variant, region, configuration and
// memory model. (Repeats that differ are not valid.)
std::vector<Run> FirstRepeats(const Results& results);
int ConfigOrder(const std::string& config);  // 5: there is no such configuration

// ---- the reports ----

std::string Report(const Results& results, const std::vector<double>& clocks);  // report.cpp
std::string ReportCsv(const Results& results);
std::string Diff(const Results& a, const Results& b);
std::string Micro(const Results& results);                       // micro.cpp
std::string Kernels(const Results& results, std::string* csv);  // kernels.cpp

// ---- run.cpp ----

int RunBenchmarks(const std::map<std::string, std::string>& options);

#endif  // SLOP_BENCHMARKS_H_
