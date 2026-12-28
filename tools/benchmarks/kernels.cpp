// The table of the kernels benchmark (sw/bench/kernels/README.md). A kernel k
// has a region for each version of it: 10 k in C, 10 k + 1 with vector
// intrinsics (RVV), and some 10 k + 2 with vectors of bytes (RVV-e8). Its work
// is in the list "kernels" of bench.json. An iteration is a call.
#include <algorithm>
#include <cstdio>
#include <set>
#include <tuple>

#include "benchmarks.h"

namespace {

using std::string;
using std::vector;

const vector<string> kVersions = {"C", "RVV", "RVV-e8"};

// Variant, memory model and configuration.
using Setup = std::tuple<string, string, string>;

struct Row {
  string kernel, unit;
  int64_t units;  // of work in a call
  std::map<string, double> numbers;

  string text(const string& number, int digits) const {  // empty: this version was not measured
    return numbers.count(number) ? Commas(numbers.at(number), digits) : "";
  }
};

Row Measure(const Json& kernel, const std::map<int64_t, Run>& regions) {
  Row row = {kernel["name"].text, kernel["unit"].text, kernel["units"].integer(), {}};
  for (size_t version = 0; version < kVersions.size(); version++) {
    const auto it = regions.find(10 * kernel["id"].integer() + int64_t(version));
    if (it == regions.end()) continue;
    const Run& r = it->second;
    const double cycles = r["cycles"], calls = r.iterations;
    auto set = [&](const char* name, double value) { row.numbers[kVersions[version] + name] = value; };
    set("_cycles_per_call", cycles / calls);
    set("_units_per_cycle", row.units * calls / cycles);
    set("_ipc", r["instret"] / cycles);
    set("_instret_per_call", r["instret"] / calls);
    for (const string unit : {"vls", "vec", "fpu"})  // the out-of-order core has no stk_vls
      if (r.counters.count("stk_" + unit)) set(("_" + unit + "_pct").c_str(), 100.0 * r["stk_" + unit] / cycles);
    // Each element of a vector is one access to the data cache. The few
    // accesses of scalar code count too, so the cost is a little more than this.
    const int64_t accesses = r.count("dc_load") + r.count("dc_store");
    if (accesses && r.counters.count("stk_vls")) set("_vls_cyc_per_access", double(r.count("stk_vls")) / accesses);
    if (version > 0 && row.numbers.count("C_cycles_per_call"))
      set("_speedup", row.numbers["C_cycles_per_call"] / (cycles / calls));
  }
  return row;
}

string Comparison(const vector<Row>& rows) {
  string out = Line({"Kernel", "Work/call", "C cyc/call", "C units/cyc", "C IPC", "RVV cyc/call", "RVV units/cyc",
                     "RVV speedup", "RVV: vector LS %", "RVV: vector unit %", "RVV: LS cyc/access"}) +
               Rule(2, 9);
  for (const Row& r : rows) {
    const string work = Commas(double(r.units)) + " " + r.unit;
    auto vector_cells = [&](const string& v) {
      return Line({r.text(v + "_cycles_per_call", 1), r.text(v + "_units_per_cycle", 4),
                   r.text(v + "_speedup", 2) + "x", r.text(v + "_vls_pct", 1), r.text(v + "_vec_pct", 1),
                   r.text(v + "_vls_cyc_per_access", 2)});
    };
    out += "| " + r.kernel + " | " + work + " | " + r.text("C_cycles_per_call", 1) + " | " +
           r.text("C_units_per_cycle", 4) + " | " + r.text("C_ipc", 3) + " " + vector_cells("RVV");
    if (r.numbers.count("RVV-e8_cycles_per_call"))
      out += "| " + r.kernel + " (RVV-e8) | " + work + " | | | " + vector_cells("RVV-e8");
  }
  return out + "\n";
}

string Cycles(const std::map<int64_t, Run>& regions) {
  std::set<string> counters;
  for (const auto& [region, r] : regions)
    for (const auto& counter : r.counters)
      if (counter.first.rfind("stk_", 0) == 0 && counter.first != "stk_sum" && r[counter.first])
        counters.insert(counter.first);
  vector<string> head = {"Region"};
  for (const string& counter : counters) head.push_back(counter.substr(4));
  string out = Line(head) + Rule(1, counters.size());
  for (const auto& [region, r] : regions) {
    vector<string> cells = {std::to_string(region) + " " + r.label};
    for (const string& counter : counters) cells.push_back(Percent(r.count(counter), r["cycles"]));
    out += Line(cells);
  }
  return out + "\n";
}

string Csv(const std::map<Setup, vector<Row>>& tables) {
  std::set<string> numbers;
  for (const auto& table : tables)
    for (const Row& r : table.second)
      for (const auto& number : r.numbers) numbers.insert(number.first);
  vector<string> head = {"config", "kernel", "mem", "unit", "units_per_call", "variant"};
  head.insert(head.end(), numbers.begin(), numbers.end());
  string out = Join(head, ",") + "\r\n";
  for (const auto& [setup, rows] : tables) {
    const auto& [variant, mem, config] = setup;
    for (const Row& r : rows) {
      vector<string> cells = {config, r.kernel, mem, r.unit, std::to_string(r.units), variant};
      for (const string& number : numbers) {
        char value[32] = "";
        if (r.numbers.count(number)) std::snprintf(value, sizeof value, "%.6g", r.numbers.at(number));
        cells.push_back(value);
      }
      out += Join(cells, ",") + "\r\n";
    }
  }
  return out;
}

}  // namespace

string Kernels(const Results& results, string* csv) {
  const Json& meta = results.meta;
  const Json* bench = meta["benches"].find("kernels");
  std::map<Setup, std::map<int64_t, Run>> runs;
  std::set<int64_t> calls;
  for (const Run& r : FirstRepeats(results))
    if (r.bench == "kernels") runs[{r.variant, r.mem, r.config}][r.region] = r, calls.insert(r.iterations);
  if (!bench || runs.empty()) Fail("no valid runs of kernels in " + results.path);

  std::map<Setup, vector<Row>> tables;
  for (const auto& [setup, regions] : runs)
    for (const auto& kernel : (*bench)["kernels"].items) {
      const Row row = Measure(kernel.second, regions);
      if (!row.numbers.empty()) tables[setup].push_back(row);
    }

  vector<string> counts;
  for (const int64_t n : calls) counts.push_back(std::to_string(n));
  string out = "# Kernels: C vs RVV\n\n- Date (UTC): " + meta["date_utc"].text + "; commit `" + meta["git_head"].text +
               "`; rtl/ tree `" + meta["rtl_tree"].text.substr(0, 12) + "`\n- " + meta["verilator"].text + "; " +
               meta["compiler"].text + "\n- " + Join(counts, "/") +
               " calls per region; cycles are the simulation window (= mcycle delta)\n"
               "- Work units: elem = output element (dot products: element pair), byte, mac = multiply-accumulate\n\n";
  std::set<string> variants;
  for (const auto& run : runs) variants.insert(std::get<0>(run.first));
  for (const string& v : variants) out += "- Variant `" + v + "`: " + (*bench)["variants"][v].get("description") + "\n";
  out += "\n";
  for (const auto& [setup, rows] : tables) {
    const auto& [variant, mem, config] = setup;
    out += "## " + variant + " / " + config + " / " + mem + "\n\n" + Comparison(rows);
  }
  for (const auto& [setup, regions] : runs) {
    const auto& [variant, mem, config] = setup;
    out += "## Where the cycles go: " + variant + " / " + config + " / " + mem + " (% of region cycles)\n\n" +
           Cycles(regions);
  }

  // What GCC makes of the C code when it may use vectors (variant autovec).
  for (const auto& [setup, vectorized] : tables) {
    const auto& [variant, mem, config] = setup;
    const auto scalar = tables.find({"scalar", mem, config});
    if (variant != "autovec" || scalar == tables.end()) continue;
    out += "## GCC auto-vectorization vs intrinsics / " + config + " / " + mem + "\n\n" +
           Line({"Kernel", "scalar C cyc/call", "autovec C cyc/call", "autovec speedup", "RVV intrinsics speedup"}) +
           Rule(1, 4);
    for (const Row& s : scalar->second)
      for (const Row& v : vectorized) {
        if (s.kernel != v.kernel) continue;
        const double speedup = s.numbers.at("C_cycles_per_call") / v.numbers.at("C_cycles_per_call");
        out += Line({s.kernel, s.text("C_cycles_per_call", 1), v.text("C_cycles_per_call", 1), Commas(speedup, 2) + "x",
                     s.text("RVV_speedup", 2) + "x"});
      }
    out += "\n";
  }
  out.pop_back();  // no empty line at the end
  *csv = Csv(tables);
  return out;
}
