// Compare the model and the RTL on the same retired instruction stream.
// One restore.S replay per pair. Result aggregates cache counts over regions.
#include "accuracy.h"

#include <charconv>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <map>
#include <set>
#include <sstream>
#include <string_view>

namespace {

using Fields = std::map<std::string, std::string>;

// Parse the testbench's full lines, including their suffixes. A truncated
// success banner or a partial L2 summary cannot identify a finished run.
bool Take(std::string_view& line, std::string_view token) {
  if (line.substr(0, token.size()) != token) return false;
  line.remove_prefix(token.size());
  return true;
}

uint64_t Number(std::string_view& line, const std::string& path) {
  uint64_t n;
  const auto read = std::from_chars(line.data(), line.data() + line.size(), n);
  if (read.ec != std::errc()) Fail("missing or invalid count in " + path);
  line.remove_prefix(read.ptr - line.data());
  return n;
}

Fields ReadLog(const std::string& path, bool expect_l2) {
  std::ifstream log(path);
  if (!log) Fail("cannot open " + path);
  bool perf = false, passed = false, reboots = false, l2 = false, complete = false;
  Fields fields;
  for (std::string line; std::getline(log, line);) {
    std::string_view rest(line);
    if (complete) Fail("extra output after completion in " + path);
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
      if (!perf || passed || !Take(rest, "FPGA TOP TB PASS run 0 (finisher at ") ||
          !Number(rest, path) || rest != " cycles after reset release)")
        Fail("unexpected finisher in " + path);
      passed = true;
    } else if (Take(rest, "reboots:")) {
      if (!passed || reboots || rest != " 0") Fail("unexpected reboot in " + path);
      reboots = true;
    } else if (Take(rest, "L2: ")) {
      if (!reboots || l2) Fail("unexpected L2 summary in " + path);
      const uint64_t hits = Number(rest, path);
      if (!Take(rest, " hits, ")) Fail("invalid L2 hits in " + path);
      const uint64_t misses = Number(rest, path);
      if ((!hits && !misses) || !Take(rest, " misses, ")) Fail("invalid L2 misses in " + path);
      Number(rest, path);
      if (rest != " write-backs") Fail("invalid L2 write-backs in " + path);
      l2 = true;
    } else if (line == "core-model complete") {
      if (!reboots || !fields.count("preset")) Fail("unexpected completion in " + path);
      complete = true;
    } else if (line.find("FPGA TOP TB FAIL") != std::string::npos ||
               line.find("Kernel panic") != std::string::npos) {
      Fail("failed run in " + path);
    }
  }
  if (!log.eof() || !reboots || (fields.count("preset") && !complete))
    Fail("incomplete replay log " + path);
  if (l2 != expect_l2) Fail("L2 activity differs from configuration in " + path);
  return fields;
}

std::string Geometry(int kib, int ways) {
  if (kib <= 0 || kib * 16 % ways != 0) Fail("invalid L1 size for replay");
  return std::to_string(kib * 16 / ways) + "x" + std::to_string(ways) + "x64";
}

struct Window {
  uint64_t warmup, instructions, rtl, model, interrupts, exceptions, alternate;
};

Window Compare(const Config& c, const std::string& prefix, std::ostream& out,
               const Config* alternate = nullptr) {
  const Fields log = ReadLog(prefix + ".log", c.out.mem.l2 != 0);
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
      counter("ret_vec") != 0 || counter("ret_vls") != 0 || counter("ret_vset") != 0)
    Fail(prefix + ": expected one scalar region with matching L1 caches");
  const bool tagged = log.count("preset");
  if (alternate && !tagged) Fail(prefix + ": paired runs need tagged logs");
  if (tagged && get("preset") != c.label) Fail(prefix + ": replay preset mismatch");
  if (c.label.rfind("f2-v1", 0) == 0 &&
      (counter("cfg_sram_oreg") != 0 || counter("cfg_vrf_oreg") != 1))
    Fail(prefix + ": F2 memory output registers differ");
  const uint64_t rtl = counter("cycles"), n = counter("instret");
  if (!rtl || !n || rtl != counter("mcycle_delta") || rtl != counter("stk_sum") ||
      n != counter("minstret_delta"))
    Fail(prefix + ": inconsistent RTL counters");

  const Trace t = LoadTrace(prefix + ".trc.gz", true);
  const Region& g = t.regions.front();
  if (t.name != g.name || g.last - g.first != n || t.insts[g.last].rtl - t.insts[g.first].rtl != rtl)
    Fail(prefix + ": workload, instruction count or RTL cycles differ from the log");
  // For a pair, also switch the modeled L2 on this exact retired stream.
  // Release the alternate result before running the recorded configuration.
  const uint64_t other = alternate ? Run(t, *alternate).cycles.front() : 0;
  if (alternate && !other) Fail(prefix + ": empty alternate interval");
  const Result r = Run(t, c);
  const auto& p = r.predictions.front();
  const uint64_t predicted = r.cycles.front();
  if (!predicted) Fail(prefix + ": empty model interval");
  const double error = 100 * (double(predicted) / rtl - 1);
  const auto mpki = [n](uint64_t misses) { return 1000.0 * misses / n; };
  const uint64_t br = counter("br_miss"), ic = counter("ic_miss"), dc = counter("dc_miss");
  const Window window{g.first, n, rtl, predicted, counter("trap_irq"), counter("trap_exc"), other};
  const uint64_t tlb2 = counter("tlb2_hit");
  if (alternate) return window;
  // Only direction misses compare to br_miss. Keep indirect jumps, returns
  // and guesses whose next PC is masked by a trap out of that column.
  out << c.label << '\t' << t.name << '\t' << (tagged ? "tagged" : "legacy") << '\t'
      << n << '\t' << rtl << '\t' << predicted << '\t' << double(n) / rtl << '\t'
      << double(n) / predicted << '\t' << error << '\t' << std::abs(error) << '\t'
      << br << '\t' << p.direction.misses << '\t' << p.before_trap.total << '\t'
      << ic << '\t' << r.imiss << '\t' << dc << '\t' << r.dmiss << '\t'
      << mpki(br) << '\t' << mpki(p.direction.misses) << '\t'
      << mpki(ic) << '\t' << mpki(r.imiss) << '\t' << mpki(dc) << '\t' << mpki(r.dmiss) << '\t'
      << window.interrupts << '\t' << window.exceptions << '\t'
      << tlb2 << '\t' << r.walks << '\t' << mpki(r.walks)
      << '\n';
  return window;
}

struct Alignment {
  uint64_t common = 0;
  std::string reason = "same";
  std::string detail = "-";
};

// Read both streams again in constant space, after validating each complete
// trace and its counters. Keep the warm-up separate so an earlier interrupt
// cannot conceal the first discrepancy within the measured instructions.
Alignment Align(TraceFile* a, uint64_t na, TraceFile* b, uint64_t nb) {
  Alignment match;
  for (uint64_t i = 0; i < std::max(na, nb); ++i) {
    Record x{}, y{};
    if ((i < na && !Read(a, &x)) || (i < nb && !Read(b, &y)))
      Fail("trace changed during alignment");
    if (i != match.common) continue;
    if (i >= na || i >= nb) match.reason = "length";
    else if ((x.info ^ y.info) & kTrapRecord) match.reason = "trap";
    else if (x.pc != y.pc) match.reason = "pc";
    else if (x.insn != y.insn) match.reason = "instruction";
    else if ((x.info ^ y.info) >> 24) match.reason = "context";
    else if (x.aux != y.aux) match.reason = "operand";
    else {
      ++match.common;
      continue;
    }
    if (match.reason != "length") {
      std::ostringstream detail;
      detail << std::hex << x.pc << '/' << x.insn << ',' << y.pc << '/' << y.insn;
      match.detail = detail.str();
    }
  }
  return match;
}

}  // namespace

int Accuracy(const Config& c, const std::vector<std::string>& prefixes) {
  if (!c.ooo || c.label.find_first_of("\t\r\n") != std::string::npos)
    Fail("accuracy requires one out-of-order configuration");
  // Stream one large trace at a time, withholding the table until all pass.
  std::ostringstream out;
  out << "configuration\tworkload\tlog\tinstructions\trtl_cycles\tmodel_cycles\trtl_ipc\tmodel_ipc"
         "\tcycle_error_pct\tabs_error_pct\trtl_br_miss\tmodel_direction_misses\tmodel_before_trap"
         "\trtl_ic_miss\tmodel_ic_miss\trtl_dc_miss\tmodel_dc_miss"
         "\trtl_br_mpki\tmodel_direction_mpki\trtl_ic_mpki\tmodel_ic_mpki\trtl_dc_mpki\tmodel_dc_mpki"
         "\trtl_interrupts\trtl_exceptions\trtl_tlb2_hits\tmodel_walks\tmodel_walks_per_ki\n";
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

int CompareL2(const std::string& root, const std::vector<std::string>& names) {
  const Config bypass = FromPreset("f2-v1-bypass"), enabled = FromPreset("f2-v1-l2");
  std::ostringstream out;
  out << "workload\tstream\twarmup_common\twarmup_diff\twarmup_pc_insn\tmeasured_common"
         "\tmeasured_diff\tmeasured_pc_insn\tbypass_inst\tl2_inst\tbypass_irq\tl2_irq"
         "\tbypass_error_pct\tl2_error_pct\trtl_ipc_change_pct\tmodel_ipc_change_pct"
         "\tmodel_fixed_bypass_trace_pct\tmodel_fixed_l2_trace_pct"
         "\tbypass_exceptions\tl2_exceptions\n";
  out << std::fixed << std::setprecision(6);
  std::set<std::string> seen;
  for (const auto& name : names) {
    if (name.empty() || name.find_first_of("/. \r\n\t") != std::string::npos ||
        !seen.insert(name).second) Fail("expected unique workload names without paths");
    const std::string a = root + "/" + bypass.label + "/" + name;
    const std::string b = root + "/" + enabled.label + "/" + name;
    const Window off = Compare(bypass, a, out, &enabled);
    const Window on = Compare(enabled, b, out, &bypass);
    TraceFile x = OpenTrace(a + ".trc.gz"), y = OpenTrace(b + ".trc.gz");
    const Alignment warm = Align(&x, off.warmup, &y, on.warmup);
    Alignment work = Align(&x, off.instructions, &y, on.instructions);
    // The stop marker is outside [first,last), but its PC and trap flag
    // determine the outcome of the last instruction via Link().
    const Alignment stop = Align(&x, 1, &y, 1);
    if (work.reason == "same" && stop.reason != "same") {
      work.reason = "stop-" + stop.reason;
      work.detail = stop.detail;
    }
    Close(&x);
    Close(&y);
    const bool same = warm.reason == "same" && work.reason == "same" &&
                      off.interrupts == on.interrupts && off.exceptions == on.exceptions;
    const auto change = [&](uint64_t before, uint64_t after) {
      return 100 * ((double(on.instructions) / after) / (double(off.instructions) / before) - 1);
    };
    out << name << '\t' << (same ? "matched" : "diverged")
        << '\t' << warm.common << '\t' << warm.reason << '\t' << warm.detail
        << '\t' << work.common << '\t' << work.reason << '\t' << work.detail
        << '\t' << off.instructions << '\t' << on.instructions
        << '\t' << off.interrupts << '\t' << on.interrupts
        << '\t' << 100 * (double(off.model) / off.rtl - 1)
        << '\t' << 100 * (double(on.model) / on.rtl - 1)
        << '\t' << change(off.rtl, on.rtl) << '\t' << change(off.model, on.model)
        << '\t' << 100 * (double(off.model) / off.alternate - 1)
        << '\t' << 100 * (double(on.alternate) / on.model - 1)
        << '\t' << off.exceptions << '\t' << on.exceptions << '\n';
  }
  std::fputs(out.str().c_str(), stdout);
  return 0;
}
