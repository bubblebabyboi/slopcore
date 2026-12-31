// Compare the model and the RTL on the same retired instruction stream.
// One restore.S replay per pair. The cache counts in Result are trace-wide.
#include "accuracy.h"

#include <charconv>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <map>
#include <set>
#include <sstream>

namespace {

using Fields = std::map<std::string, std::string>;

Fields ReadLog(const std::string& path) {
  std::ifstream log(path);
  if (!log) Fail("cannot open " + path);
  bool perf = false, passed = false;
  Fields fields;
  for (std::string line; std::getline(log, line);) {
    if (line.rfind("core-model preset=", 0) == 0) {
      if (perf || !fields.emplace("preset", line.substr(18)).second) Fail("extra preset in " + path);
    } else if (line.rfind("SLOP_PERF ", 0) == 0) {
      if (perf || line.rfind("SLOP_PERF v1 ", 0) != 0) Fail("unexpected performance record in " + path);
      perf = true;
      std::istringstream record(line.substr(13));
      for (std::string item; record >> item;) {
        const size_t eq = item.find('=');
        const std::string key = item.substr(0, eq);
        if (eq == 0 || eq == std::string::npos || key == "preset" ||
            !fields.emplace(key, item.substr(eq + 1)).second)
          Fail("invalid or repeated counter in " + path);
      }
    } else if (line.rfind("FPGA TOP TB PASS", 0) == 0) {
      if (!perf || passed || line.rfind("FPGA TOP TB PASS run 0 (finisher at ", 0) != 0)
        Fail("unexpected finisher in " + path);
      passed = true;
    } else if (line.find("FPGA TOP TB FAIL") != std::string::npos ||
               line.find("Kernel panic") != std::string::npos) {
      Fail("failed run in " + path);
    }
  }
  if (!log.eof() || !passed) Fail("incomplete replay log " + path);
  return fields;
}

std::string Geometry(int kib, int ways) {
  if (kib <= 0 || kib * 16 % ways != 0) Fail("invalid L1 size for replay");
  return std::to_string(kib * 16 / ways) + "x" + std::to_string(ways) + "x64";
}

void Compare(const Config& c, const std::string& prefix, std::ostream& out) {
  const Fields log = ReadLog(prefix + ".log");
  const auto get = [&](const std::string& key) -> const std::string& {
    const auto it = log.find(key);
    if (it == log.end()) Fail(prefix + ": missing " + key);
    return it->second;
  };
  const auto counter = [&](const std::string& key) {
    const auto& s = get(key);
    uint64_t n = 0;
    const auto end = s.data() + s.size();
    const auto read = std::from_chars(s.data(), end, n);
    if (read.ec != std::errc() || read.ptr != end) Fail(prefix + ": invalid " + key);
    return n;
  };

  const auto& m = c.out.mem;
  if (get("cfg_ic") != Geometry(m.icache, m.iways) || get("cfg_dc") != Geometry(m.dcache, m.dways) ||
      counter("cfg_cache_en") != 1 || counter("seq") != 0 || counter("region") != 0 ||
      counter("ret_vec") != 0)
    Fail(prefix + ": expected one scalar region with matching L1 caches");
  const bool tagged = log.count("preset");
  if (tagged && get("preset") != c.label) Fail(prefix + ": replay preset mismatch");
  const uint64_t rtl = counter("cycles"), n = counter("instret");
  if (!rtl || !n || rtl != counter("mcycle_delta") || rtl != counter("stk_sum") ||
      n != counter("minstret_delta"))
    Fail(prefix + ": inconsistent RTL counters");

  const Trace t = LoadTrace(prefix + ".trc.gz", true);
  const Region& g = t.regions.front();
  if (t.name != g.name || g.last - g.first != n || t.insts[g.last].rtl - t.insts[g.first].rtl != rtl)
    Fail(prefix + ": workload, instruction count or RTL cycles differ from the log");
  const Result r = Run(t, c);
  const auto& p = r.predictions.front();
  const uint64_t predicted = r.cycles.front();
  if (!predicted) Fail(prefix + ": empty model interval");
  const double error = 100 * (double(predicted) / rtl - 1);
  // Only direction misses compare to br_miss. Keep indirect jumps, returns
  // and guesses whose next PC is masked by a trap out of that column.
  out << c.label << '\t' << t.name << '\t' << (tagged ? "tagged" : "legacy") << '\t'
      << n << '\t' << rtl << '\t' << predicted << '\t' << double(n) / rtl << '\t'
      << double(n) / predicted << '\t' << error << '\t' << std::abs(error) << '\t'
      << counter("br_miss") << '\t' << p.direction.misses << '\t' << p.before_trap.total << '\t'
      << counter("ic_miss") << '\t' << r.imiss << '\t' << counter("dc_miss") << '\t' << r.dmiss
      << '\n';
}

}  // namespace

int Accuracy(const Config& c, const std::vector<std::string>& prefixes) {
  if (!c.ooo || c.label.find_first_of("\t\r\n") != std::string::npos)
    Fail("accuracy requires one out-of-order configuration");
  // Stream one large trace at a time, withholding the table until all pass.
  std::ostringstream out;
  out << "configuration\tworkload\tlog\tinstructions\trtl_cycles\tmodel_cycles\trtl_ipc\tmodel_ipc"
         "\tcycle_error_pct\tabs_error_pct\trtl_br_miss\tmodel_direction_misses\tmodel_before_trap"
         "\trtl_ic_miss\tmodel_ic_miss\trtl_dc_miss\tmodel_dc_miss\n";
  out << std::fixed << std::setprecision(6);
  std::set<std::string> workloads;
  for (const auto& prefix : prefixes) {
    const std::string name = prefix.substr(prefix.find_last_of('/') + 1);
    if (name.empty() || name.find_first_of(". \r\n\t") != std::string::npos ||
        !workloads.insert(name).second)
      Fail("expected unique workload names without extensions");
    Compare(c, prefix, out);
  }
  std::fputs(out.str().c_str(), stdout);
  return 0;
}
