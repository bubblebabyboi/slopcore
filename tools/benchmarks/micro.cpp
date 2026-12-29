// The tables of the micro_* benchmarks (sw/bench/micro_common/README.md):
// cycles, instructions and cache events of one operation, and what the sweeps
// say about the caches. Every region runs exactly `iterations` operations.
#include <algorithm>
#include <functional>
#include <set>

#include "benchmarks.h"

namespace {

using std::string;
using std::vector;

// Configuration and memory model, in the order of the columns.
struct Setup {
  string config, mem;
  bool operator<(const Setup& o) const {
    const int a = ConfigOrder(config), b = ConfigOrder(o.config);
    return a != b ? a < b : mem == "soc" && o.mem != "soc";
  }
  string name() const { return config + "/" + mem; }
};

double PerOperation(const Run& r, const char* counter) { return double(r[counter]) / r.iterations; }

const Run* Find(const vector<Run>& runs, const Setup& setup, const std::function<bool(const Run&)>& wanted) {
  for (const Run& r : runs)
    if (r.config == setup.config && r.mem == setup.mem && wanted(r)) return &r;
  return nullptr;
}
const Run* Find(const vector<Run>& runs, const Setup& setup, const string& label) {
  return Find(runs, setup, [&](const Run& r) { return r.label == label; });
}

// Where the cycles of an operation go, the largest part first.
string Where(const Run& r) {
  vector<std::pair<double, string>> parts;
  for (const auto& counter : r.counters)
    if (counter.first.rfind("stk_", 0) == 0 && counter.first != "stk_sum")
      parts.push_back({PerOperation(r, counter.first.c_str()), counter.first.substr(4)});
  std::sort(parts.rbegin(), parts.rend());
  vector<string> out;
  for (const auto& [cycles, name] : parts)
    if (cycles >= 0.05) out.push_back(name + " " + Fixed(cycles, 2));
  return Join(out, ", ");
}

string Benchmark(const string& name, const Json& bench, const vector<Run>& runs) {
  std::set<Setup> setups;
  std::set<int64_t> regions;
  for (const Run& r : runs) setups.insert({r.config, r.mem}), regions.insert(r.region);
  const Setup first = *setups.begin();
  const Run* empty = Find(runs, first, "empty");

  vector<string> head = {"Region", "One operation"};
  for (const Setup& s : setups) head.push_back("cycles/op " + s.name());
  head.insert(head.end(), {"net of window " + first.name(), "instr/op",
                           "where the cycles go per op (" + first.name() + ")", "I$ miss/op", "D$ miss/op"});
  string rule = Rule(2, setups.size() + 2);
  rule.pop_back();
  string out = "### " + name + "\n\n" + bench.get("description") + "\n\nOperations per region: " +
               Commas(runs[0].iterations) + ". Breakdown and events per operation from " + first.name() + ".\n\n" +
               Line(head) + rule + "---|---:|---:|\n";
  for (const int64_t region : regions) {
    auto same = [&](const Run& r) { return r.region == region; };
    const Run* r = Find(runs, first, same);
    if (!r) continue;
    string operation = bench.find("region_ops") ? bench["region_ops"].get(std::to_string(region)) : "";
    for (size_t i = 0; (i = operation.find('|', i)) != string::npos; i += 2) operation.insert(i, "\\");
    vector<string> cells = {r->label, operation};
    const bool window = r->label == "empty";
    for (const Setup& s : setups) {
      const Run* other = Find(runs, s, same);
      cells.push_back(!other   ? "-"
                      : window ? std::to_string((*other)["cycles"]) + " cycles"
                               : Commas(PerOperation(*other, "cycles"), 3));
    }
    if (window) {
      cells.insert(cells.end(), {"-", std::to_string((*r)["instret"]) + " instr", "(window overhead, not per op)",
                                 std::to_string((*r)["ic_miss"]), std::to_string((*r)["dc_miss"])});
    } else {
      cells.insert(cells.end(),
                   {empty ? Commas(double((*r)["cycles"] - (*empty)["cycles"]) / r->iterations, 3) : "-",
                    Fixed(PerOperation(*r, "instret"), 3), Where(*r), Fixed(PerOperation(*r, "ic_miss"), 4),
                    Fixed(PerOperation(*r, "dc_miss"), 4)});
    }
    out += Line(cells);
  }
  return out + "\n";
}

// The largest size of a sweep (labels like ifoot_12k) that still hits.
string Largest(const vector<Run>& runs, const Setup& setup, const string& sweep, const char* misses, double limit) {
  int largest = 0;
  for (const Run& r : runs)
    if (r.config == setup.config && r.mem == setup.mem && r.label.rfind(sweep, 0) == 0 && r.label.back() == 'k' &&
        PerOperation(r, misses) < limit)
      largest = std::max(largest, std::stoi(r.label.substr(sweep.size())));
  return largest ? std::to_string(largest) + " KiB" : "-";
}

string Caches(const vector<Run>& runs) {
  string out = "### Derived cache parameters\n\n" +
               Line({"Config", "Memory", "D$ miss penalty (cycles, chase 256 KiB)",
                     "D$ load miss cost (cycles/op, chase 256 KiB - chase 1 KiB)",
                     "largest chase that hits (miss/op < 0.01)", "I$ miss penalty (cycles, footprint 96 KiB)",
                     "largest footprint that hits (I$ miss/instr < 0.001)"}) +
               Rule(2, 5);
  std::set<Setup> setups;
  for (const Run& r : runs) setups.insert({r.config, r.mem});
  for (const Setup& s : setups) {
    auto penalty = [](const Run* r, const char* cycles, const char* misses) {
      return r && (*r)[misses] ? Commas(double((*r)[cycles]) / (*r)[misses], 1) : "-";
    };
    const Run *big = Find(runs, s, "chase_rand_256k"), *small = Find(runs, s, "chase_rand_1k");
    const vector<string> cells = {
        penalty(big, "dc_miss_cyc", "dc_miss"),
        big && small ? Commas(PerOperation(*big, "cycles") - PerOperation(*small, "cycles"), 2) : "-",
        Largest(runs, s, "chase_rand_", "dc_miss", 0.01),
        penalty(Find(runs, s, "ifoot_96k"), "ic_miss_cyc", "ic_miss"),
        Largest(runs, s, "ifoot_", "ic_miss", 0.001)};
    if (std::count(cells.begin(), cells.end(), "-") < 5)
      out += Line({s.config, s.mem, cells[0], cells[1], cells[2], cells[3], cells[4]});
  }
  return out + "\n";
}

}  // namespace

string Micro(const Results& results) {
  std::map<string, vector<Run>> benches;
  vector<Run> all;
  for (const Run& r : FirstRepeats(results)) {
    if (r.bench.rfind("micro_", 0) != 0) continue;
    benches[r.bench].push_back(r);
    all.push_back(r);
  }
  if (all.empty()) Fail("no valid micro_* runs in " + results.path);
  const Json& meta = results.meta;
  const Json* same = meta.find("deterministic");
  vector<string> mems;
  for (const auto& [mem, args] : meta["mem_args"].items) mems.push_back("`" + mem + "` " + args.text);
  string out = "# Micro benchmarks: cycles per operation\n\n- Date (UTC): " + meta["date_utc"].text + "; commit `" +
               meta["git_head"].text + "` (" + meta["git_branch"].text +
               (meta["git_dirty"].is_true() ? ", uncommitted changes" : "") + "); rtl/ tree `" +
               meta["rtl_tree"].text.substr(0, 12) + "`\n- Simulator: " + meta["verilator"].text + "; compiler: " +
               meta["compiler"].text + "\n- Repeats: " + meta["repeat"].text + "; deterministic: " +
               (!same ? "-" : same->is_true() ? "yes" : "NO") + "\n- Memory models: " + Join(mems, "; ") + "\n\n";
  if (results.failed)
    out += "**" + std::to_string(results.failed) + " run(s) failed validation and are not tabulated.**\n\n";
  for (const auto& [name, runs] : benches) {
    const Json* bench = meta["benches"].find(name);
    out += Benchmark(name, bench ? *bench : Json(), runs);
  }
  return out + Caches(all);
}
