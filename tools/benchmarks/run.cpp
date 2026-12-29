// Builds the benchmarks and runs them on the testbenches (make -C sim perf).
//
// A run counts only if the program checked its own results, printed every
// line that bench.json expects, and the counters of the simulation agree with
// each other and with those the program read. The others are "failed" in
// results.json and in no table.
#include <sys/utsname.h>
#include <sys/wait.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <filesystem>
#include <future>
#include <set>
#include <sstream>
#include <thread>

#include "benchmarks.h"

namespace {

using std::string;
using std::to_string;
using std::vector;
namespace fs = std::filesystem;

struct Region {
  int64_t id;
  Json about;  // from bench.json, for results.json
};
struct Variant {
  string name, description, make;  // make: VAR=value ...
  bool needs_vector;               // VECTOR=1: only for a core with the vector unit
  vector<int64_t> regions;         // that it measures
  vector<string> expect;
};
struct Bench {
  string name, dir;
  Json json;
  int64_t iterations, max_cycles;
  vector<Region> regions;
  vector<Variant> variants;
};
struct Testbench {
  string mem, config, path, arguments;
};
struct Job {
  const Bench* bench;
  const Variant* variant;
  const Testbench* testbench;
  string binary, sha256;
  int64_t rep;
};
struct Result {
  string name, counts;  // counts: the same in every repeat
  Json json;
  vector<string> errors;
};

// ---- the shell ----

string Quote(const string& word) {
  if (!word.empty() && word.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
                                              "@%+=:,./-_") == string::npos)
    return word;
  string out = "'";
  for (const char c : word) out += c == '\'' ? "'\\''" : string(1, c);
  return out + "'";
}

// Runs a command; the log has the command and, from the second line on, what
// it printed.
int Shell(const string& command, const string& log) {
  WriteFile(log, "$ " + command + "\n");
  // Not std::system: on macOS only one thread at a time gets into it.
  FILE* pipe = popen((command + " >> " + Quote(log) + " 2>&1").c_str(), "r");
  const int status = pipe ? pclose(pipe) : -1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
vector<string> Printed(const string& log) {
  std::istringstream in(ReadFile(log));
  vector<string> lines;
  for (string line; std::getline(in, line);) lines.push_back(line);
  lines.erase(lines.begin());
  return lines;
}

// The first line that a command prints, empty if there is none.
string FirstLine(const string& command) {
  string line;
  FILE* pipe = popen((command + " 2> /dev/null").c_str(), "r");
  for (int c; pipe && (c = std::fgetc(pipe)) != EOF && c != '\n';) line += char(c);
  if (pipe) pclose(pipe);
  return line;
}

// ---- bench.json ----

int64_t Positive(const string& text, const string& name) {
  char* end;
  const int64_t value = std::strtoll(text.c_str(), &end, 10);
  if (*end || value < 1) Fail(name + " must be a positive integer, not \"" + text + "\"");
  return value;
}

// Reads and checks it: a mistake there would end in a wrong table.
Bench ReadBench(const fs::path& dir) {
  const string path = dir / "bench.json";
  auto check = [&](bool good, const string& message) {
    if (!good) Fail(path + ": " + message);
  };
  auto strings = [&](const Json& in, const string& name) {
    vector<string> out;
    const Json* list = in.find(name);
    check(!list || list->kind == Json::kList, "\"" + name + "\" must be a list");
    if (list)
      for (const auto& item : list->items) out.push_back(item.second.text);
    return out;
  };

  const Json json = ReadJson(path);
  Bench b = {dir.filename(), dir, json, Positive(json.get("iterations"), path + ": \"iterations\""), 200000000, {}, {}};
  check(json.get("name") == b.name, "\"name\" must be the name of the directory");
  if (json.find("max_cycles")) b.max_cycles = Positive(json.get("max_cycles"), path + ": \"max_cycles\"");
  const vector<string> expect = strings(json, "expect"), metrics = strings(json, "metrics");
  const bool needs_bytes = std::count(metrics.begin(), metrics.end(), "bytes_per_cycle");

  const Json regions = json.find("regions") ? json["regions"] : Object({{"0", "main"}});
  check(regions.kind == Json::kObject && !regions.items.empty(), "\"regions\" must be an object with a region");
  auto region = [&](const Json& in, const string& name) {  // the number of another region, or null
    const Json* id = in.find(name);
    check(!id || regions.find(id->text), "\"" + name + "\" is not one of \"regions\"");
    return id ? *id : Json();
  };
  const Json window = region(json, "window_region");
  for (const auto& [id, value] : regions.items) {
    const string in = " (region " + id + ")";
    check(!id.empty() && id.size() < 4 && id.find_first_not_of("0123456789") == string::npos && std::stoi(id) < 256,
          "a region must be a number from 0 to 255" + in);
    const Json r = value.kind == Json::kString ? Object({{"label", value}}) : value;
    check(r.find("label") && r["label"].kind == Json::kString, "no \"label\"" + in);
    auto number = [&](const Json& from, const string& name) {
      const Json* n = from.find(name);
      check(!n || (n->kind == Json::kNumber && n->number() > 0), "\"" + name + "\" must be a positive number" + in);
      return n ? *n : Json(0);
    };
    const Json bytes = number(r.find("bytes_per_iteration") ? r : json, "bytes_per_iteration");
    check(!needs_bytes || bytes.number() > 0, "bytes_per_cycle needs \"bytes_per_iteration\"" + in);
    check(!r.find("work_per_iteration") || r.find("work_unit"), "no \"work_unit\"" + in);
    b.regions.push_back({std::stoll(id),
                         Object({{"label", r["label"]},
                                 {"bytes_per_iteration", bytes},
                                 {"work_per_iteration", number(r, "work_per_iteration")},
                                 {"work_unit", r.get("work_unit")},
                                 {"baseline_region", region(r, "baseline")},
                                 {"window_region", window}})});
  }
  std::sort(b.regions.begin(), b.regions.end(), [](const Region& x, const Region& y) { return x.id < y.id; });

  const Json variants = json.find("variants") ? json["variants"] : Object({{"default", Object({})}});
  check(variants.kind == Json::kObject && !variants.items.empty(), "\"variants\" must be an object with a variant");
  for (const auto& [name, v] : variants.items) {
    Variant variant = {name, v.get("description"), "", false, {}, expect};
    if (const Json* make = v.find("make"))
      for (const auto& [variable, value] : make->items) variant.make += " " + Quote(variable + "=" + value.text);
    // Said for every program, because make hands its own VECTOR down to the SDK.
    variant.needs_vector = v.find("make") && v["make"].get("VECTOR") == "1";
    if (!variant.needs_vector) variant.make += " VECTOR=0";
    for (const string& line : strings(v, "expect")) variant.expect.push_back(line);
    const vector<string> only = strings(v, "regions");
    check(!v.find("regions") || !only.empty(), "\"regions\" of the variant " + name + " is empty");
    for (const string& id : only)
      check(regions.find(id), "the variant " + name + " measures region " + id + ", which is not in \"regions\"");
    for (const Region& r : b.regions)
      if (only.empty() || std::count(only.begin(), only.end(), to_string(r.id))) variant.regions.push_back(r.id);
    b.variants.push_back(variant);
  }
  return b;
}

// ---- a run ----

// Runs a program once and returns what it measured, a result for each region.
vector<Result> Simulate(const Job& job, int64_t iterations, int64_t max_cycles, const string& out) {
  const Bench& b = *job.bench;
  const Testbench& tb = *job.testbench;
  const string file = out + "/runs/" + b.name + "-" + job.variant->name + "." + tb.mem + "-" + tb.config + ".r" +
                      to_string(job.rep);
  const string log = file + ".log", record = file + ".perf", pass = "SLOP TEST PASS " + b.name;
  fs::remove(record);
  const auto start = std::chrono::steady_clock::now();
  const int status = Shell(Quote(tb.path) + " " + to_string(max_cycles) + " " + tb.arguments + " --load " +
                               Quote("0x80000000=" + job.binary) + " --exit-string " + Quote(pass) +
                               " --fail-string 'SLOP TEST FAIL' " + Quote("+slop_perf=" + record),
                           log);
  Json seconds(0);
  seconds.text = Fixed(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count(), 2);

  vector<string> errors;
  const vector<string> lines = Printed(log);
  auto expect = [&](string text) {
    for (size_t at; (at = text.find("{iterations}")) != string::npos;) text.replace(at, 12, to_string(iterations));
    if (std::none_of(lines.begin(), lines.end(), [&](const string& line) { return line.find(text) != string::npos; }))
      errors.push_back("it did not print \"" + text + "\"");
  };
  if (status != 0) errors.push_back("the testbench ended with " + to_string(status));
  expect(pass);
  for (const string& text : job.variant->expect) expect(text);

  // What the program read from the hardware counters.
  std::map<int64_t, std::pair<int64_t, int64_t>> hardware;
  for (const string& line : lines) {
    const size_t at = line.find("SLOP PERF region=");
    long long region, cycles, instret;
    if (at != string::npos && std::sscanf(line.c_str() + at, "SLOP PERF region=%lld cycles=%lld instret=%lld", &region,
                                          &cycles, &instret) == 3)
      hardware[region] = {cycles, instret};
  }
  // What the simulation counted (rtl/core/slop_perf.svh, slop_perf_ooo.svh).
  std::map<int64_t, vector<Json>> counted;
  std::istringstream records(fs::exists(record) ? ReadFile(record) : "");
  for (string line; std::getline(records, line);) {
    if (line.rfind("SLOP_PERF v1 ", 0) != 0) continue;
    Json counters = Object({});
    for (const string& word : Words(line.substr(13))) {
      const size_t equal = word.find('=');
      Json value(word.substr(equal + 1));
      if (value.text.find_first_not_of("0123456789") == string::npos) value.kind = Json::kNumber;
      counters.items.push_back({word.substr(0, equal), value});
    }
    counted[std::atoll(counters.get("region").c_str())].push_back(counters);
  }
  const vector<int64_t>& regions = job.variant->regions;
  for (const auto& item : counted)
    if (!std::count(regions.begin(), regions.end(), item.first))
      errors.push_back("it measured region " + to_string(item.first) + ", which bench.json does not have");

  vector<Result> results;
  for (const Region& region : b.regions) {
    if (!std::count(regions.begin(), regions.end(), region.id)) continue;
    Result r;
    r.errors = errors;
    const vector<Json>& all = counted[region.id];
    const Json counters = all.empty() ? Object({}) : all[0];
    if (all.size() != 1) r.errors.push_back(to_string(all.size()) + " SLOP_PERF records instead of 1");
    auto same = [&](const char* a, const char* c) {
      if (counters.get(a) != counters.get(c)) r.errors.push_back(string(a) + " and " + c + " differ");
    };
    same("cycles", "mcycle_delta");
    same("instret", "minstret_delta");
    same("cycles", "stk_sum");
    Json hw_cycles, hw_instret;
    if (hardware.count(region.id)) {
      const auto& [cycles, instret] = hardware[region.id];
      hw_cycles = cycles;
      hw_instret = instret;
      // The program reads its counters just inside the marks of the region.
      const int64_t outside = std::atoll(counters.get("cycles").c_str()) - cycles;
      if (outside < 0 || outside >= 1000)
        r.errors.push_back("the program read " + to_string(cycles) + " cycles, the simulation counted \"" +
                           counters.get("cycles") + "\"");
    } else {
      r.errors.push_back("no line \"SLOP PERF region=" + to_string(region.id) + "\"");
    }
    r.name = b.name + "[" + job.variant->name + "] region " + to_string(region.id) + " " + tb.mem + "/" + tb.config;
    r.counts = ToText(counters) + hw_cycles.text + " " + hw_instret.text;
    r.json = Object({{"bench", b.name},
                     {"variant", job.variant->name},
                     {"region", region.id},
                     {"mem", tb.mem},
                     {"config", tb.config},
                     {"rep", job.rep},
                     {"iterations", iterations},
                     {"tb", tb.path},
                     {"log", log},
                     {"perf_file", record},
                     {"bin_sha256", job.sha256},
                     {"wall_s", seconds},
                     {"hw_cycles", hw_cycles},
                     {"hw_instret", hw_instret},
                     {"counters", counters},
                     {"metrics", b.json.find("metrics") ? b.json["metrics"] : List({})}});
    r.json.items.insert(r.json.items.end(), region.about.items.begin(), region.about.items.end());
    results.push_back(r);
  }
  return results;
}

}  // namespace

int RunBenchmarks(const std::map<string, string>& options) {
  auto option = [&](const string& name) { return options.count(name) ? options.at(name) : ""; };
  auto number = [&](const string& name) { return option(name).empty() ? 0 : Positive(option(name), name); };
  const string root = fs::current_path(), out = fs::absolute(option("out")), prefix = option("riscv_prefix");
  const int64_t iterations = number("iterations"), max_cycles = number("max_cycles");
  const int64_t threads = Positive(option("jobs"), "jobs"), repeat = Positive(option("repeat"), "repeat");
  const vector<string> selected = Words(option("variants"));
  const string vector_unit = option("vector");
  if (vector_unit != "0" && vector_unit != "1") Fail("vector must be 0 or 1, not \"" + vector_unit + "\"");
  const vector<double> clocks = Clocks(option("clock_mhz"));
  const Json mem_args = Object({{"soc", option("soc_args")}, {"axi", option("axi_args")}});
  vector<Testbench> testbenches;
  for (const auto& [name, path] : options) {
    const size_t colon = name.find(':');
    if (colon == string::npos) continue;
    const string mem = name.substr(0, colon), config = name.substr(colon + 1);
    if (!mem_args.find(mem) || ConfigOrder(config) == 5) Fail("no such MEM and CONFIG: " + name);
    testbenches.push_back({mem, config, path, mem_args[mem].text});
  }
  if (testbenches.empty()) Fail("no MEM or no CONFIG");

  std::map<string, Bench> found;
  for (const auto& dir : fs::directory_iterator(root + "/sw/bench"))
    if (fs::exists(dir.path() / "bench.json")) found.emplace(dir.path().filename(), ReadBench(dir.path()));
  const vector<string> wanted = Words(option("benches"));
  std::set<string> names(wanted.begin(), wanted.end());
  if (names.empty())
    for (const auto& item : found) names.insert(item.first);
  vector<Bench> benches;
  std::set<string> known;
  for (const string& name : names) {
    if (!found.count(name)) Fail("no benchmark " + name + " in sw/bench");
    Bench b = found.at(name);
    for (const Variant& v : b.variants) known.insert(v.name);
    auto unwanted = [&](const Variant& v) { return !std::count(selected.begin(), selected.end(), v.name); };
    if (!selected.empty())
      b.variants.erase(std::remove_if(b.variants.begin(), b.variants.end(), unwanted), b.variants.end());
    if (b.variants.empty()) std::printf("benchmarks: %s has none of these variants\n", name.c_str());
    else benches.push_back(b);
  }
  for (const string& name : selected)
    if (!known.count(name)) Fail("none of the benchmarks has a variant " + name);

  // The log must show the compiler's command lines, also after make -s.
  if (const char* flags = std::getenv("MAKEFLAGS"); flags && *flags != '-') {
    string f = flags;
    const auto end = std::find(f.begin(), f.end(), ' ');
    f.erase(std::remove(f.begin(), end, 's'), end);
    setenv("MAKEFLAGS", f.c_str(), 1);
  }
  fs::create_directories(out + "/runs");
  vector<Job> jobs;
  Json images = Object({}), about = Object({});
  for (const Bench& b : benches) {
    about.items.push_back({b.name, b.json});
    for (const Variant& v : b.variants) {
      if (v.needs_vector && vector_unit == "0") {
        std::printf("benchmarks: %s[%s] left out: it needs the vector unit (VECTOR=1)\n", b.name.c_str(), v.name.c_str());
        continue;
      }
      const string n = to_string(iterations ? iterations : b.iterations);
      std::printf("benchmarks: build %s[%s], %s iterations\n", b.name.c_str(), v.name.c_str(), n.c_str());
      std::fflush(stdout);
      const string dir = out + "/bin/" + b.name + "-" + v.name, log = dir + "/build.log";
      const string binary = dir + "/" + b.name + ".bin";
      fs::remove_all(dir);
      fs::create_directories(dir);
      const int status = Shell("make -C " + Quote(b.dir) + v.make + " " + Quote("OUT=" + dir) +
                                   " BENCH_ITERATIONS=" + n + " " + Quote("RISCV_PREFIX=" + prefix),
                               log);
      const vector<string> printed = Printed(log);
      if (status != 0 || !fs::exists(binary)) {
        const long first = std::max(0L, long(printed.size()) - 20);
        Fail("cannot build " + b.name + "[" + v.name + "]. The end of " + log + ":\n" +
             Join({printed.begin() + first, printed.end()}, "\n"));
      }
      const string file = Quote(binary);
      const string sha256 = FirstLine("sha256sum " + file + " || shasum -a 256 " + file).substr(0, 64);
      vector<Json> commands;
      for (const string& line : printed) {
        const string word = line.substr(0, line.find(' '));
        if (word.size() >= 3 && word.substr(word.size() - 3) == "gcc") commands.push_back(line);
      }
      images.items.push_back({b.name + "-" + v.name, Object({{"bin", binary},
                                                             {"bin_sha256", sha256},
                                                             {"build_log", log},
                                                             {"cc_commands", List(commands)},
                                                             {"variant_description", v.description}})});
      for (const Testbench& tb : testbenches)
        for (int64_t rep = 0; rep < repeat; rep++) jobs.push_back({&b, &v, &tb, binary, sha256, rep});
    }
  }

  if (jobs.empty()) Fail("nothing to run");
  std::printf("benchmarks: %zu runs, %d at a time\n", jobs.size(), int(threads));
  std::fflush(stdout);
  vector<std::promise<vector<Result>>> done(jobs.size());
  std::atomic<size_t> next{0};
  vector<std::thread> pool;
  for (int64_t i = 0; i < threads; i++)
    pool.emplace_back([&] {
      for (size_t k; (k = next++) < jobs.size();)
        done[k].set_value(Simulate(jobs[k], iterations ? iterations : jobs[k].bench->iterations,
                                   max_cycles ? max_cycles : jobs[k].bench->max_cycles, out));
    });
  vector<Result> results;
  for (auto& d : done)
    for (const Result& r : d.get_future().get()) {
      std::printf("benchmarks: %s rep %s: cycles=%s instret=%s (%s s) %s\n", r.name.c_str(), r.json["rep"].text.c_str(),
                  r.json["counters"].get("cycles").c_str(), r.json["counters"].get("instret").c_str(),
                  r.json["wall_s"].text.c_str(), r.errors.empty() ? "PASS" : ("FAIL: " + Join(r.errors, "; ")).c_str());
      std::fflush(stdout);
      results.push_back(r);
    }
  for (std::thread& t : pool) t.join();

  // Every repeat must give the same counts.
  std::map<string, string> counts;
  std::set<string> differ;
  for (const Result& r : results)
    if (counts.emplace(r.name, r.counts).first->second != r.counts) differ.insert(r.name);
  vector<Json> valid, failed;
  for (Result& r : results) {
    if (differ.count(r.name)) r.errors.push_back("counts differ between repeats");
    r.json.items.push_back({"errors", List({r.errors.begin(), r.errors.end()})});
    (r.errors.empty() ? valid : failed).push_back(r.json);
  }

  const std::time_t now = std::time(nullptr);
  char date[32];
  std::strftime(date, sizeof date, "%Y-%m-%dT%H:%M:%SZ", std::gmtime(&now));
  utsname host;
  uname(&host);
  vector<Json> runs;
  for (const Testbench& tb : testbenches)
    runs.push_back(Object({{"mem", tb.mem}, {"config", tb.config}, {"tb", tb.path}}));
  const Json meta = Object(
      {{"date_utc", date},
       {"git_head", FirstLine("git rev-parse HEAD")},
       {"git_branch", FirstLine("git rev-parse --abbrev-ref HEAD")},
       {"git_dirty", !FirstLine("git status --porcelain --untracked-files=no").empty()},
       {"git_base_main", FirstLine("git merge-base HEAD origin/main")},
       {"rtl_tree", FirstLine("git rev-parse HEAD:rtl")},
       {"verilator", FirstLine("verilator --version")},
       {"compiler", FirstLine(Quote(prefix + "gcc") + " --version")},
       {"host", string(host.nodename) + " " + host.sysname + " " + host.release + " " + host.machine},
       {"repeat", repeat},
       {"jobs", threads},
       {"vector_unit", vector_unit},
       {"iterations_override", iterations ? Json(iterations) : Json()},
       {"max_cycles_override", max_cycles ? Json(max_cycles) : Json()},
       {"variants_selected", selected.empty() ? Json() : List({selected.begin(), selected.end()})},
       {"mem_args", mem_args},
       {"runs", List(runs)},
       {"images", images},
       {"benches", about},
       {"deterministic", repeat > 1 ? Json(differ.empty()) : Json()}});
  WriteFile(out + "/results.json",
            ToText(Object({{"meta", meta}, {"runs", List(valid)}, {"failed", List(failed)}})) + "\n");
  const Results loaded = Load(out);
  WriteFile(out + "/results.csv", ReportCsv(loaded));
  WriteFile(out + "/report.md", Report(loaded, clocks));

  if (repeat > 1)
    std::printf("benchmarks: %d repeats, %s\n", int(repeat),
                differ.empty() ? "identical counts" : "DIFFERENT COUNTS");
  std::printf("benchmarks: %zu valid, %zu failed; %s/report.md\n", valid.size(), failed.size(), out.c_str());
  return failed.empty() ? 0 : 1;
}
