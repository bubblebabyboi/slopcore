// The report of one set of results, and the comparison of two.
#include <algorithm>
#include <cstdio>
#include <functional>
#include <set>
#include <tuple>

#include "benchmarks.h"

namespace {

using std::string;
using std::vector;

constexpr double kVaxDhrystones = 1757;  // per second, on the VAX 11/780: 1 DMIPS
constexpr size_t kWideRuns = 8;          // with more runs, the wide tables have a row for each

// What every cycle was spent on (slop_perf.svh, slop_perf_ooo.svh), in the order of the report.
const vector<std::pair<string, string>> kCycles = {
    {"stk_retire", "retire (base)"},
    {"stk_fetch_lat", "fetch: I$ hit latency / issue gap"},
    {"stk_fetch_straddle", "fetch: 32-bit instr straddles a word"},
    {"stk_fetch_miss", "fetch: I$ miss"},
    {"stk_fetch_unc", "fetch: uncached"},
    {"stk_fetch_itlb", "fetch: ITLB walk"},
    {"stk_fetch_pmp", "fetch: PMP verdict"},
    {"stk_branch", "squashed: taken branch"},
    {"stk_jal", "squashed: jal"},
    {"stk_jalr", "squashed: jalr"},
    {"stk_serial", "serialize: xRET/FENCE.I/SFENCE"},
    {"stk_loaduse", "load-use interlock"},
    {"stk_muldiv", "EX: M unit (mul/div)"},
    {"stk_crypto", "wait for AES/SHA/clmul/count result"},
    {"stk_fpu", "EX: FPU"},
    {"stk_vec", "EX: vector unit"},
    {"stk_dc_lat", "MEM: D$ hit latency"},
    {"stk_dc_miss", "MEM: D$ miss"},
    {"stk_io", "MEM: uncached device access"},
    {"stk_dc_clean", "MEM: FENCE.I D$ clean"},
    {"stk_dtlb", "MEM: DTLB walk"},
    {"stk_pmp", "MEM: PMP verdict"},
    {"stk_vls", "MEM: vector load/store"},
    {"stk_load", "oldest instruction: load"},
    {"stk_oldest", "oldest instruction: any other"},
    {"stk_flush", "window empty: after a wrong guess or another restart"},
    {"stk_fetch", "window empty: fetch"},
    {"stk_trap", "trap"},
    {"stk_other", "other (reset/halt)"}};
const vector<string> kRetired = {"alu", "load",   "store", "amo", "branch", "jal",  "jalr", "jump",  "mul",
                                 "div", "muldiv", "fp",    "vec", "vls",    "vset", "csr",  "fence", "system"};

std::map<string, double> Metrics(const Run& r) {
  const double cycles = r["cycles"], instret = r["instret"], n = r.iterations;
  auto wants = [&](const char* metric) { return std::count(r.metrics.begin(), r.metrics.end(), metric) > 0; };
  std::map<string, double> m = {{"ipc", instret / cycles}, {"cpi", cycles / instret}, {"cycles_per_iter", cycles / n}};
  if (wants("dmips_per_mhz")) m["dmips_per_mhz"] = n * 1e6 / cycles / kVaxDhrystones;
  if (wants("coremark_per_mhz")) m["coremark_per_mhz"] = n * 1e6 / cycles;
  if (wants("bytes_per_cycle") && r.bytes) m["bytes_per_cycle"] = n * r.bytes / cycles;
  if (r.work) {
    m["work_per_cycle"] = n * r.work / cycles;
    m["cycles_per_work"] = cycles / (n * r.work);
  }
  return m;
}

string MetricText(const Run& r) {
  vector<string> out;
  auto add = [&, m = Metrics(r)](const char* metric, int digits, const string& unit) {
    if (m.count(metric)) out.push_back(Fixed(m.at(metric), digits) + " " + unit);
  };
  add("dmips_per_mhz", 3, "DMIPS/MHz");
  add("coremark_per_mhz", 3, "CoreMark/MHz");
  add("bytes_per_cycle", 4, "B/cycle");
  add("work_per_cycle", 4, r.work_unit + "/cycle");
  return out.empty() ? "-" : Join(out, ", ");
}

// Another region of the same simulation, null if there is none.
const Run* Region(const vector<Run>& runs, const Run& r, std::optional<int64_t> region) {
  if (!region) return nullptr;
  for (const Run& o : runs)
    if (o.region == *region && std::tie(o.bench, o.variant, o.mem, o.config, o.rep) ==
                                   std::tie(r.bench, r.variant, r.mem, r.config, r.rep))
      return &o;
  return nullptr;
}

string LabelOf(const Run& r) { return r.label == "main" ? "" : " " + r.label; }
string Name(const Run& r) { return r.bench + "[" + r.variant + "]" + LabelOf(r) + " " + r.config + "/" + r.mem; }

// A table over the runs: a column for each, or a row if there are many.
struct Row {
  string name, head;  // head: short, above a column
  std::function<string(const Run&)> cell;
};
string Table(const string& corner, const vector<Row>& rows, const vector<Run>& runs) {
  auto line = [](const string& first, const auto& list, auto cell) {
    vector<string> cells = {first};
    for (const auto& x : list) cells.push_back(cell(x));
    return Line(cells);
  };
  string out;
  if (runs.size() <= kWideRuns) {
    out = line(corner, runs, Name) + Rule(1, runs.size());
    for (const Row& row : rows) out += line(row.name, runs, row.cell);
  } else {
    out = line("Run", rows, [](const Row& row) { return row.head; }) + Rule(1, rows.size());
    for (const Run& r : runs) out += line(Name(r), rows, [&](const Row& row) { return row.cell(r); });
    vector<string> names;
    for (const Row& row : rows) names.push_back("`" + row.head + "` = " + row.name);
    out += "\nColumns: " + Join(names, "; ") + ".\n";
  }
  return out + "\n";
}

vector<Row> CycleRows(const vector<Run>& runs) {
  vector<Row> rows;
  for (const auto& [counter, name] : kCycles)
    if (std::any_of(runs.begin(), runs.end(), [&c = counter](const Run& r) { return r.count(c); }))
      rows.push_back({name, counter.substr(4),
                      [c = counter](const Run& r) { return Percent(r.count(c), r["cycles"]); }});
  return rows;
}

vector<Row> EventRows(const vector<Run>& runs) {
  // Each core has counters of its own: "-" is one that this core does not have.
  auto percent = [](const string& part, const string& whole) {
    return [=](const Run& r) { return r.counters.count(part) ? Percent(r[part], r[whole]) : "-"; };
  };
  auto number = [](const string& counter) {
    return [=](const Run& r) { return r.counters.count(counter) ? Commas(r[counter]) : "-"; };
  };
  vector<Row> rows;
  for (const string& type : kRetired)
    if (std::any_of(runs.begin(), runs.end(), [&](const Run& r) { return r.count("ret_" + type); }))
      rows.push_back({"retired " + type + " (% of instret)", type + " %", percent("ret_" + type, "instret")});
  // Records from before the predictor (#57) have no br_miss: there every
  // taken branch was guessed wrong.
  auto wrong = [](const Run& r) { return r[r.counters.count("br_miss") ? "br_miss" : "br_taken"]; };
  const vector<Row> more = {
      {"compressed (RVC, % of instret)", "rvc %", percent("ret_rvc", "instret")},
      {"taken branches (% of branches)", "taken %", percent("br_taken", "ret_branch")},
      {"mispredicted branches (% of branches)", "mispred %",
       [=](const Run& r) { return Percent(wrong(r), r["ret_branch"]); }},
      {"redirects per 1000 instr", "redir/ki",
       [=](const Run& r) {
         const int64_t all = r.counters.count("flush") ? r["flush"]
                                                       : wrong(r) + r["jal_redir"] + r["jalr_redir"] + r["xret_flush"] +
                                                             r["fencei_flush"] + r["sfence_flush"];
         return Fixed(1000.0 * all / r["instret"], 1);
       }},
      {"squashed wrong-path instr", "squashed",
       [](const Run& r) { return r.counters.count("squash_id") ? Commas(r["squash_id"] + r["squash_if"]) : "-"; }},
      {"I$ fetch accesses per instr", "I$ acc/i",
       [](const Run& r) { return Fixed(double(r["ic_access"]) / r["instret"], 3); }},
      {"I$ misses (per 1000 instr)", "I$ miss (/ki)",
       [](const Run& r) {
         return Commas(r["ic_miss"]) + " (" + Fixed(1000.0 * r["ic_miss"] / r["instret"], 3) + ")";
       }},
      // Hits are what is left: an uncached access does not look into the
      // cache, and a lookup that misses is counted once.
      {"I$ hits (% of cacheable fetches)", "I$ hit (%)",
       [](const Run& r) {
         const int64_t all = r["ic_access"] - r["ic_unc"], hits = all - r["ic_miss"];
         return Commas(hits) + " (" + Percent(hits, all) + ")";
       }},
      {"I$ miss-outstanding cycles (% of cycles)", "I$ miss cyc %", percent("ic_miss_cyc", "cycles")},
      {"D$ loads / stores", "D$ ld / st",
       [](const Run& r) { return Commas(r["dc_load"]) + " / " + Commas(r["dc_store"]); }},
      {"D$ misses (% of accesses)", "D$ miss (%)",
       [](const Run& r) {
         return Commas(r["dc_miss"]) + " (" + Percent(r["dc_miss"], r["dc_load"] + r["dc_store"]) + ")";
       }},
      {"D$ hits (% of cacheable accesses)", "D$ hit (%)",
       [](const Run& r) -> string {
         if (!r.counters.count("dc_unc")) return "-";
         const int64_t all = r["dc_load"] + r["dc_store"] - r["dc_unc"], hits = all - r["dc_miss"];
         return Commas(hits) + " (" + Percent(hits, all) + ")";
       }},
      {"D$ miss-outstanding cycles (% of cycles)", "D$ miss cyc %", percent("dc_miss_cyc", "cycles")},
      {"D$ write-backs", "D$ wb", number("bus_dwb")},
      {"uncached D accesses", "D unc", number("dc_unc")},
      {"bus transactions (I fill / D fill / D wb / uncached)", "bus if/df/wb/unc",
       [](const Run& r) {
         return std::to_string(r["bus_ifill"]) + "/" + std::to_string(r["bus_dfill"]) + "/" +
                std::to_string(r["bus_dwb"]) + "/" + std::to_string(r["bus_iunc"] + r["bus_dunc"]);
       }},
      {"bus busy (% of cycles)", "bus %", percent("bus_busy_cyc", "cycles")},
      {"bus waiting on memory (% of cycles)", "bus wait %",
       [](const Run& r) { return Percent(r["bus_rsp_wait"] + r["bus_req_wait"], r["cycles"]); }},
      {"M unit busy (% of cycles)", "M %", percent("muldiv_busy", "cycles")},
      {"FPU busy (% of cycles)", "FPU %", percent("fpu_busy", "cycles")},
      {"vector unit busy (% of cycles)", "vec %", percent("vec_busy", "cycles")},
      {"vector LS in MEM (% of cycles)", "vls %", percent("vls_cyc", "cycles")},
      {"traps (exceptions / interrupts)", "traps",
       [](const Run& r) { return std::to_string(r["trap_exc"]) + " / " + std::to_string(r["trap_irq"]); }}};
  rows.insert(rows.end(), more.begin(), more.end());
  auto unknown = [&](const Row& row) {
    return std::all_of(runs.begin(), runs.end(), [&](const Run& r) { return row.cell(r) == "-"; });
  };
  rows.erase(std::remove_if(rows.begin(), rows.end(), unknown), rows.end());
  return rows;
}

// Where the results come from.
string Origin(const Results& results) {
  const Json& meta = results.meta;
  string out = "- Date (UTC): " + meta["date_utc"].text + "\n- Commit: `" + meta["git_head"].text + "` (" +
               meta["git_branch"].text + (meta["git_dirty"].is_true() ? ", uncommitted changes" : "") +
               "); merge-base with main `" + meta["git_base_main"].text.substr(0, 12) + "`; rtl/ tree `" +
               meta["rtl_tree"].text.substr(0, 12) + "`\n- Simulator: " + meta["verilator"].text +
               "; compiler: " + meta["compiler"].text + "\n- Host: " + meta["host"].text + "\n";
  std::set<string> mems;
  for (const auto& run : meta["runs"].items) mems.insert(run.second["mem"].text);
  for (const auto& [mem, args] : meta["mem_args"].items)
    if (mems.count(mem)) out += "- Memory model `" + mem + "`: `" + args.text + "`\n";
  if (const Json* n = meta.find("iterations_override")) out += "- iterations overridden (ITER): " + n->text + "\n";
  if (const Json* n = meta.find("max_cycles_override"))
    out += "- cycle limit overridden (MAX_CYCLES): " + n->text + "\n";
  if (const Json* selected = meta.find("variants_selected")) {
    vector<string> names;
    for (const auto& name : selected->items) names.push_back(name.second.text);
    out += "- variants selected (VARIANTS): " + Join(names, " ") + "\n";
  }
  out += "- Repeats: " + meta["repeat"].text;
  if (const Json* same = meta.find("deterministic"))
    out += string("; deterministic: ") + (same->is_true() ? "yes (identical counts)" : "NO");
  out += "\n";
  std::map<string, Json> images;
  for (const auto& [name, image] : meta["images"].items) images[name] = image;
  for (const auto& [name, image] : images) {
    const string what = image.get("variant_description");
    out += "- Image `" + name + "`: sha256 `" + image["bin_sha256"].text.substr(0, 16) + "`, " +
           (what.empty() ? "SDK flags" : what) + "\n";
  }
  out += "\n";
  if (results.failed)
    out += "**" + std::to_string(results.failed) + " run(s) failed validation and are not tabulated.**\n\n";
  return out;
}

string Configurations(const vector<Run>& runs) {
  string out = "## Configurations (as reported by the counter records)\n\n" +
               Line({"Config", "Memory", "Testbench", "I$ sets x ways x line", "D$ sets x ways x line", "SRAM_OREG",
                     "VRF_OREG", "L1 on"}) +
               Rule(5, 3);
  std::set<std::pair<string, string>> seen;
  for (const Run& r : runs) {
    if (!seen.insert({r.config, r.mem}).second) continue;
    out += Line({r.config, r.mem, "`" + r.testbench + "`", r.text("cfg_ic"), r.text("cfg_dc"),
                 r.text("cfg_sram_oreg"), r.text("cfg_vrf_oreg"), r.text("cfg_cache_en")});
  }
  return out + "\n";
}

string Summary(const vector<Run>& runs) {
  const bool net = std::any_of(runs.begin(), runs.end(), [](const Run& r) { return r.window.has_value(); });
  vector<string> head = {"Benchmark", "Config", "Memory", "Iterations", "Cycles",
                         "Instret",   "IPC",    "CPI",    "Cycles/iter"};
  if (net) head.push_back("Net cycles/iter");
  string rule = Rule(3, net ? 7 : 6);
  rule.pop_back();
  head.insert(head.end(), {"Metric", "HW-counter cycles"});
  string out = "## Summary\n\n" + Line(head) + rule + "---|---:|\n";
  for (const Run& r : runs) {
    const auto m = Metrics(r);
    vector<string> cells = {r.bench + " [" + r.variant + "]" + LabelOf(r), r.config, r.mem,
                            std::to_string(r.iterations), Commas(r["cycles"]), Commas(r["instret"]),
                            Fixed(m.at("ipc"), 3), Fixed(m.at("cpi"), 3), Commas(m.at("cycles_per_iter"), 2)};
    if (net) {
      const Run* window = Region(runs, r, r.window);
      cells.push_back(!window        ? "-"
                      : window == &r ? "(window)"
                                     : Commas(double(r["cycles"] - (*window)["cycles"]) / r.iterations, 2));
    }
    cells.insert(cells.end(), {MetricText(r), Commas(r.hw_cycles)});
    out += Line(cells);
  }
  out += "\n";
  if (net)
    out += "Net cycles/iter: the region's cycles minus those of the bench's window region (an empty measurement "
           "window, `(window)`) in the same simulation, divided by the iterations.\n\n";
  return out;
}

string Speedups(const vector<Run>& runs) {
  string rows;
  for (const Run& r : runs)
    if (const Run* base = Region(runs, r, r.baseline))
      rows += Line({Name(r), std::to_string(base->region) + " " + base->label, Commas((*base)["cycles"]),
                    Commas(r["cycles"]), Fixed(double((*base)["cycles"]) / r["cycles"], 2) + "x"});
  if (rows.empty()) return "";
  return "## Speedups over the baseline region (same image, configuration and memory)\n\n" +
         Line({"Run", "Baseline region", "Baseline cycles", "Cycles", "Speedup"}) + Rule(2, 3) + rows + "\n";
}

string Projection(const vector<Run>& runs, const vector<double>& clocks) {
  vector<string> iterations = {"Run"}, work;
  for (const double mhz : clocks) {
    char clock[32];
    std::snprintf(clock, sizeof clock, " @ %g MHz", mhz);
    iterations.push_back(string("Iter/s") + clock);
    work.push_back(string("Work/s") + clock);
  }
  iterations.insert(iterations.end(), work.begin(), work.end());
  string out = "## Projected throughput at a given clock (simulation cycles; not a hardware measurement)\n\n" +
               Line(iterations) + Rule(1, 2 * clocks.size());
  for (const Run& r : runs) {
    const auto m = Metrics(r);
    vector<string> cells = {Name(r)};
    for (const double mhz : clocks) cells.push_back(Commas(r.iterations * mhz * 1e6 / r["cycles"], 1));
    for (const double mhz : clocks)
      cells.push_back(m.count("bytes_per_cycle") ? Commas(m.at("bytes_per_cycle") * mhz, 2) + " MB/s"
                      : r.work ? Commas(m.at("work_per_cycle") * mhz * 1e6) + " " + r.work_unit + "/s"
                               : "-");
    out += Line(cells);
  }
  return out + "\n";
}

string CsvCell(const string& text) {
  if (text.find_first_of(",\"\r\n") == string::npos) return text;
  string out = "\"";
  for (const char c : text) out += c == '"' ? "\"\"" : string(1, c);
  return out + "\"";
}

}  // namespace

string Report(const Results& results, const vector<double>& clocks) {
  const vector<Run> runs = FirstRepeats(results);
  const string out = "# Slopcore performance report\n\n" + Origin(results);
  if (runs.empty()) return out;
  return out + Configurations(runs) + Summary(runs) + Speedups(runs) +
         (clocks.empty() ? "" : Projection(runs, clocks)) +
         "## Where the cycles go (% of cycles in the measured region)\n\n" + Table("Category", CycleRows(runs), runs) +
         "## Events\n\n" + Table("Event", EventRows(runs), runs);
}

// A line for every run, repeats included, with every counter.
string ReportCsv(const Results& results) {
  vector<Run> runs = results.runs;
  auto key = [](const Run& r) { return std::tie(r.bench, r.variant, r.region, r.mem, r.config, r.rep); };
  std::sort(runs.begin(), runs.end(), [&](const Run& a, const Run& b) { return key(a) < key(b); });
  std::set<string> metrics, counters;
  for (const Run& r : runs) {
    for (const auto& metric : Metrics(r)) metrics.insert(metric.first);
    for (const auto& counter : r.counters) counters.insert(counter.first);
  }
  string out;
  auto line = [&](vector<string> cells) {
    for (string& cell : cells) cell = CsvCell(cell);
    out += Join(cells, ",") + "\r\n";
  };
  vector<string> head = {"bench", "variant", "region", "label", "config", "mem", "rep", "iterations"};
  head.insert(head.end(), metrics.begin(), metrics.end());
  head.insert(head.end(), {"work_unit", "net_cycles_per_iter", "speedup", "hw_cycles", "hw_instret", "bin_sha256"});
  head.insert(head.end(), counters.begin(), counters.end());
  line(head);
  for (const Run& r : runs) {
    const auto m = Metrics(r);
    const Run *window = Region(runs, r, r.window), *base = Region(runs, r, r.baseline);
    vector<string> cells = {r.bench, r.variant, std::to_string(r.region), r.label, r.config, r.mem,
                            std::to_string(r.rep), std::to_string(r.iterations)};
    for (const string& metric : metrics) cells.push_back(m.count(metric) ? Fixed(m.at(metric), 6) : "");
    cells.insert(cells.end(),
                 {r.work ? r.work_unit : "",
                  window && window != &r ? Fixed(double(r["cycles"] - (*window)["cycles"]) / r.iterations, 6) : "",
                  base ? Fixed(double((*base)["cycles"]) / r["cycles"], 6) : "", std::to_string(r.hw_cycles),
                  std::to_string(r.hw_instret), r.bin_sha256});
    for (const string& counter : counters) cells.push_back(r.counters.count(counter) ? r.counters.at(counter) : "");
    line(cells);
  }
  return out;
}

string Diff(const Results& a, const Results& b) {
  auto key = [](const Run& r) { return std::tie(r.bench, r.variant, r.region, r.mem, r.config); };
  vector<std::pair<Run, Run>> both;
  std::map<std::tuple<string, string, int64_t, string, string>, string> only;
  const vector<Run> runs_a = FirstRepeats(a), runs_b = FirstRepeats(b);
  for (const Run& r : runs_b) only[key(r)] = Name(r) + " (B)";
  for (const Run& r : runs_a) {
    const auto same = std::find_if(runs_b.begin(), runs_b.end(), [&](const Run& o) { return key(o) == key(r); });
    if (same == runs_b.end()) {
      only[key(r)] = Name(r) + " (A)";
    } else {
      both.push_back({r, *same});
      only.erase(key(r));
    }
  }

  auto origin = [](const Results& s) {
    return "`" + s.meta["git_head"].text.substr(0, 12) + "` " + s.meta["date_utc"].text + "\n";
  };
  string out = "# Slopcore performance diff\n\n- A: " + origin(a) + "- B: " + origin(b) + "\n";
  vector<string> names;
  for (const auto& run : only) names.push_back(run.second);
  if (!names.empty()) out += "Runs in only one set: " + Join(names, ", ") + "\n\n";
  if (both.empty()) return out + "No common runs.\n";

  auto sign = [](double value) { return value < 0 ? "" : "+"; };
  out += Line({"Run", "Cycles A", "Cycles B", "Change", "IPC A", "IPC B", "Metric A", "Metric B"}) +
         "|---|---:|---:|---:|---:|---:|---|---|\n";
  for (const auto& [x, y] : both) {
    const double change = 100.0 * (y["cycles"] - x["cycles"]) / x["cycles"];
    out += Line({Name(x), Commas(x["cycles"]), Commas(y["cycles"]), sign(change) + Fixed(change, 2) + "%",
                 Fixed(Metrics(x)["ipc"], 3), Fixed(Metrics(y)["ipc"], 3), MetricText(x), MetricText(y)});
  }
  out += "\n## Accounting categories that moved (cycles B - A, and share of A's cycles)\n\n";
  for (const auto& [x, y] : both) {
    vector<string> moved;
    for (const auto& [counter, name] : kCycles) {
      const double change = y.count(counter) - x.count(counter), share = 100.0 * change / x["cycles"];
      if (change)
        moved.push_back(name + " " + sign(change) + Commas(change) + " (" + sign(share) + Fixed(share, 1) + " pp)");
    }
    out += "- " + Name(x) + ": " + (moved.empty() ? "no change" : Join(moved, ", ")) + "\n";
  }
  return out + "\n";
}
