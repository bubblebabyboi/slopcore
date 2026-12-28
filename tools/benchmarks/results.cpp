// Reads results.json, and what all reports need to write numbers and tables.
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <tuple>

#include "benchmarks.h"

using std::string;
using std::vector;

void Fail(const string& message) {
  std::fflush(stdout);
  std::fprintf(stderr, "benchmarks: %s\n", message.c_str());
  std::exit(1);
}

string ReadFile(const string& path) {
  std::ifstream in(path, std::ios::binary);
  const string text(std::istreambuf_iterator<char>(in), {});
  if (!in) Fail("cannot read " + path);
  return text;
}

void WriteFile(const string& path, const string& text) {
  std::ofstream out(path, std::ios::binary);
  if (!(out << text << std::flush)) Fail("cannot write " + path);
}

vector<string> Words(const string& text) {
  std::istringstream in(text);
  vector<string> words;
  for (string word; in >> word;) words.push_back(word);
  return words;
}

vector<double> Clocks(const string& text) {
  vector<double> clocks;
  for (const string& word : Words(text)) {
    char* end;
    clocks.push_back(std::strtod(word.c_str(), &end));
    if (*end) Fail("not a clock in MHz: " + word);
  }
  return clocks;
}

string Join(const vector<string>& parts, const string& between) {
  string out;
  for (size_t i = 0; i < parts.size(); i++) out += (i ? between : "") + parts[i];
  return out;
}

string Fixed(double value, int digits) {
  char text[400];
  std::snprintf(text, sizeof text, "%.*f", digits, value);
  return text;
}

string Commas(double value, int digits) {
  string text = Fixed(value, digits);
  const size_t first = value < 0 ? 1 : 0;
  for (size_t i = std::min(text.size(), text.find('.')); i > first + 3;) text.insert(i -= 3, ",");
  return text;
}

string Percent(double part, double whole) { return whole ? Fixed(100.0 * part / whole, 1) : "-"; }

string Line(const vector<string>& cells) { return "| " + Join(cells, " | ") + " |\n"; }

string Rule(size_t left, size_t right) {
  string out = "|";
  while (left--) out += "---|";
  while (right--) out += "---:|";
  return out + "\n";
}

const string& Run::text(const string& counter) const {
  if (!counters.count(counter)) Fail(bench + ": the record has no counter " + counter);
  return counters.at(counter);
}

int64_t Run::count(const string& counter, int64_t otherwise) const {
  return counters.count(counter) ? (*this)[counter] : otherwise;
}

Results Load(const string& path) {
  Results results;
  results.path = std::filesystem::is_directory(path) ? path + "/results.json" : path;
  const Json file = ReadJson(results.path);
  if (!file.find("meta") || !file.find("runs")) Fail(results.path + " is not from make -C sim perf");
  results.meta = file["meta"];
  if (const Json* failed = file.find("failed")) results.failed = failed->items.size();
  // Fields that came later: older files have no regions with a work, window or baseline.
  auto region = [](const Json* id) { return id ? std::optional(id->integer()) : std::nullopt; };
  auto number = [](const Json* n) { return n ? n->number() : 0; };
  for (const auto& item : file["runs"].items) {
    const Json& j = item.second;
    Run r;
    r.bench = j["bench"].text;
    r.variant = j["variant"].text;
    r.label = j["label"].text;
    r.mem = j["mem"].text;
    r.config = j["config"].text;
    r.testbench = std::filesystem::path(j["tb"].text).filename();
    r.work_unit = j.get("work_unit");
    r.bin_sha256 = j["bin_sha256"].text;
    r.region = j["region"].integer();
    r.rep = j["rep"].integer();
    r.iterations = j["iterations"].integer();
    r.hw_cycles = j["hw_cycles"].integer();
    r.hw_instret = j["hw_instret"].integer();
    r.window = region(j.find("window_region"));
    r.baseline = region(j.find("baseline_region"));
    r.bytes = number(j.find("bytes_per_iteration"));
    r.work = number(j.find("work_per_iteration"));
    for (const auto& metric : j["metrics"].items) r.metrics.push_back(metric.second.text);
    for (const auto& [name, value] : j["counters"].items) r.counters[name] = value.text;
    results.runs.push_back(r);
  }
  return results;
}

int ConfigOrder(const string& config) {
  const vector<string> order = {"default", "inorder", "sky130", "oreg", "fpga"};
  return int(std::find(order.begin(), order.end(), config) - order.begin());
}

vector<Run> FirstRepeats(const Results& results) {
  std::map<std::tuple<string, string, int64_t, int, string>, const Run*> first;
  for (const Run& r : results.runs) {
    const Run*& f = first[{r.bench, r.variant, r.region, ConfigOrder(r.config), r.mem}];
    if (!f || r.rep < f->rep) f = &r;
  }
  vector<Run> runs;
  for (const auto& item : first) runs.push_back(*item.second);
  return runs;
}
