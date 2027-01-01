// Command line of the core model, see docs/CORE_MODEL.md.
#include <cinttypes>
#include <cmath>
#include <cstdlib>
#include <utility>

#include "accuracy.h"
#include "config.h"

namespace {

enum Kind { kInteger, kFloat, kWithVector };

Kind KindOf(const Trace& t, const Region& g) {
  size_t fp = 0;
  for (size_t i = g.first; i < g.last; i++) {
    if (t.insts[i].cls == kVector) return kWithVector;
    fp += t.insts[i].cls == kFp;
  }
  return fp * 20 > g.last - g.first ? kFloat : kInteger;
}

// One column of the table: a region, or many regions of a trace with more
// than eight (the C kernels). Floating-point and vector code have their own
// columns and are not part of the mean.
struct Column {
  std::string name;
  size_t trace;
  std::vector<size_t> regions;
};

// Classifying a region walks all its instructions. Do it once, preserving
// the historical column order and the integer-only geometric mean.
std::vector<Column> Columns(const std::vector<Trace>& traces, size_t* in_mean) {
  std::vector<Column> groups[3];
  for (size_t k = 0; k < traces.size(); k++) {
    const Trace& t = traces[k];
    Column all[] = {{t.name, k, {}}, {t.name + ".fp", k, {}}, {t.name + ".vec", k, {}}};
    for (size_t g = 0; g < t.regions.size(); g++) {
      const Kind kind = KindOf(t, t.regions[g]);
      if (kind != kInteger || t.regions.size() > 8) all[kind].regions.push_back(g);
      else groups[kInteger].push_back({t.regions[g].name, k, {g}});
    }
    for (Kind kind : {kInteger, kFloat, kWithVector})
      if (!all[kind].regions.empty()) groups[kind].push_back(all[kind]);
  }
  *in_mean = groups[kInteger].size();
  for (Kind kind : {kFloat, kWithVector})
    groups[kInteger].insert(groups[kInteger].end(), groups[kind].begin(), groups[kind].end());
  return std::move(groups[kInteger]);
}

struct Sum {
  uint64_t cycles = 0, rtl = 0, insts = 0;
};

Sum Total(const Column& c, const Result& r) {
  Sum s;
  for (size_t g : c.regions) {
    s.cycles += r.cycles[g];
    s.rtl += r.rtl[g];
    s.insts += r.insts[g];
  }
  return s;
}

// Compares the model with the cycles of the RTL in the trace.
int CompareRtl(const std::vector<Trace>& traces, const Config& c) {
  std::printf("%-14s %-18s %12s %12s %12s %8s\n", "trace", "region", "instructions",
              "RTL cycles", "model", "diff");
  for (const Trace& t : traces) {
    const Result r = Run(t, c);
    for (size_t g = 0; g < t.regions.size(); g++) {
      if (!r.rtl[g]) Fail(t.name + " has no RTL cycles, it was recorded in QEMU");
      std::printf("%-14s %-18s %12" PRIu64 " %12" PRIu64 " %12" PRIu64 " %+7.2f%%\n",
                  t.name.c_str(), t.regions[g].name.c_str(), r.insts[g], r.rtl[g], r.cycles[g],
                  100.0 * double(r.cycles[g]) / double(r.rtl[g]) - 100);
    }
  }
  return 0;
}

// Keep raw counts so regions can be combined without averaging percentages.
int Predictions(const std::vector<Trace>& traces, const std::vector<Config>& configs) {
  for (const Config& c : configs)
    if (!c.ooo) Fail("predictions requires an out-of-order preset");
  std::printf("configuration\ttrace\tregion\tinstructions\tcycles\tbranches\tdirection_misses"
              "\tindirect\tindirect_misses\treturns\treturn_misses\tbefore_trap\tmisses_before_trap"
              "\tbtb_lookups\tbtb_misses\n");
  for (const Config& c : configs) {
    for (const Trace& t : traces) {
      const Result r = Run(t, c);
      for (size_t g = 0; g < t.regions.size(); g++) {
        const PredictionCounts& p = r.predictions[g];
        std::printf("%s\t%s\t%s\t%" PRIu64 "\t%" PRIu64, c.label.c_str(), t.name.c_str(),
                    t.regions[g].name.c_str(), r.insts[g], r.cycles[g]);
        for (const auto& e : {p.direction, p.indirect, p.returns, p.before_trap, p.btb})
          std::printf("\t%" PRIu64 "\t%" PRIu64, e.total, e.misses);
        std::printf("\n");
      }
    }
  }
  return 0;
}

// Event samples span all marked intervals of one trace. Keep exact totals
// for combining windows of different lengths without rounding IPC or MPKI.
int MemoryCounts(const std::vector<Trace>& traces, const std::vector<Config>& configs) {
  for (const Config& c : configs)
    if (!c.ooo) Fail("memory requires an out-of-order preset");
  std::printf("configuration\ttrace\tinstructions\tcycles\ticache_misses\tdcache_misses"
              "\tl2_hits\tl2_misses\tdirty_l1_evictions\twalks\n");
  for (const Config& c : configs) {
    for (const Trace& t : traces) {
      const Result r = Run(t, c);
      uint64_t insts = 0, cycles = 0;
      for (uint64_t n : r.insts) insts += n;
      for (uint64_t n : r.cycles) cycles += n;
      std::printf("%s\t%s", c.label.c_str(), t.name.c_str());
      for (uint64_t n : {insts, cycles, r.imiss, r.dmiss, r.l2_hits, r.l2_misses,
                         r.dirty_evictions, r.walks})
        std::printf("\t%" PRIu64, n);
      std::printf("\n");
    }
  }
  return 0;
}

// Instructions per cycle of every configuration on every program, and the
// mean speed (geometric) against the first configuration.
int Table(const std::vector<Trace>& traces, const std::vector<Config>& configs, bool csv,
          bool gain) {
  size_t in_mean;
  const std::vector<Column> columns = Columns(traces, &in_mean);
  std::vector<std::vector<size_t>> by_trace(traces.size());
  for (size_t k = 0; k < columns.size(); ++k) by_trace[columns[k].trace].push_back(k);
  std::printf(csv ? "configuration" : "%-30s", "configuration");
  for (const Column& c : columns) std::printf(csv ? ",%s" : " %10.10s", c.name.c_str());
  std::printf(csv ? ",mean,wrong,imiss,dmiss\n" : " %8s %6s %6s %6s\n", "mean", "wrong",
              "imiss", "dmiss");
  std::vector<double> first(columns.size());
  for (const Config& c : configs) {
    // Keep only the column totals. A result also owns several per-instruction
    // arrays that would otherwise be copied and kept until the last trace.
    std::vector<Sum> totals(columns.size());
    double events[3] = {0, 0, 0}, insts = 0;
    for (size_t i = 0; i < traces.size(); i++) {
      const Result r = Run(traces[i], c);
      events[0] += double(r.wrong);
      events[1] += double(r.imiss);
      events[2] += double(r.dmiss);
      for (uint64_t n : r.insts) insts += double(n);
      for (size_t k : by_trace[i]) totals[k] = Total(columns[k], r);
    }
    std::printf(csv ? "%s" : "%-30s", c.label.c_str());
    double log_sum = 0;
    for (size_t k = 0; k < columns.size(); k++) {
      const Sum& s = totals[k];
      const double cycles = double(s.cycles);
      if (&c == &configs[0]) first[k] = cycles;
      if (k < in_mean) log_sum += std::log(first[k] / cycles);
      if (gain) std::printf(csv ? ",%.2f" : " %+9.1f%%", 100 * first[k] / cycles - 100);
      else std::printf(csv ? ",%.4f" : " %10.3f", double(s.insts) / cycles);
    }
    std::printf(csv ? ",%.4f" : " %7.3fx", std::exp(log_sum / double(in_mean)));
    // Events per 1,000 instructions, all programs together.
    for (double e : events) std::printf(csv ? ",%.2f" : " %6.2f", 1000 * e / insts);
    std::printf("\n");
    std::fflush(stdout);
  }
  return 0;
}

// Did the RTL go on from where QEMU stopped (restore.S)? The same instructions
// with the same addresses must follow in both traces until an interrupt comes,
// which is at another time in each, or until something depends on the time.
int CompareRestored(const std::string& rtl_path, const std::string& qemu_path) {
  constexpr uint64_t kRestore = 0x8003c000, kRestoreEnd = 0x8003e000;
  TraceFile rtl = OpenTrace(rtl_path), qemu = OpenTrace(qemu_path);
  Record a, b;
  const auto next_rtl = [&] {  // without restore.S
    bool ok, trap = false;
    while ((ok = Read(&rtl, &a)) && a.pc >= kRestore && a.pc < kRestoreEnd) trap |= a.info & kTrapRecord;
    if (trap) a.info |= kTrapRecord;
    return ok;
  };
  const auto next_qemu = [&] {
    bool ok;
    while ((ok = Read(&qemu, &b)) && b.info & kPageRecord) {}
    return ok;
  };
  bool ok = Read(&rtl, &a);
  while (ok && (a.pc < kRestore || a.pc >= kRestoreEnd)) ok = Read(&rtl, &a);  // the boot ROM
  ok = ok && next_rtl() && next_qemu() && next_qemu();  // QEMU's first one only tells satp
  uint64_t n = 0;
  bool time = false;
  while (ok && a.pc == b.pc && a.insn == b.insn) {
    const Inst x = Decode(a.pc, a.insn);
    const bool mem = x.cls == kLoad || x.cls == kStore || x.cls == kAmo;
    if (mem && a.aux != b.aux) break;
    time |= x.cls == kCsr && a.insn >> 20 == 0xc01;
    n++;
    ok = next_rtl() && next_qemu();
  }
  const bool interrupt = (a.info ^ b.info) & kTrapRecord;
  std::printf("%s: %" PRIu64 " instructions are the same in the RTL and in QEMU, then %s\n",
              rtl_path.c_str(), n,
              !ok ? "a trace ends" : interrupt ? "one has an interrupt"
              : time ? "they differ, after they read the time" : "THEY DIFFER");
  if (ok && !interrupt)
    std::printf("  RTL  pc %" PRIx64 " insn %x address %" PRIx64 "\n  QEMU pc %" PRIx64
                " insn %x address %" PRIx64 "\n", a.pc, a.insn, a.aux, b.pc, b.insn, b.aux);
  Close(&rtl);
  Close(&qemu);
  return n > 1000 && (!ok || interrupt || time) ? 0 : 1;
}

int Usage() {
  std::printf(
      "core-model run [csv] [gain] CONFIG [+ CONFIG]... : TRACE...  instructions per cycle\n"
      "core-model predictions CONFIG [+ CONFIG]... : TRACE...       out-of-order misses by region (TSV)\n"
      "core-model memory CONFIG [+ CONFIG]... : TRACE...            out-of-order cache totals per trace (TSV)\n"
      "core-model rtl [CONFIG] : TRACE...                          model (today) against RTL\n"
      "core-model accuracy CONFIG : PREFIX...                      compare OOO .trc.gz and .log (TSV)\n"
      "core-model compare-l2 ROOT NAME...                          align F2 bypass and enabled windows\n"
      "core-model config PRESET                                    print effective model options\n"
      "core-model check : TRACE...                                  self-check\n"
      "core-model restored RTL_TRACE QEMU_TRACE                     does the RTL go on like QEMU?\n"
      "core-model cut REGION SKIP COUNT : TRACE > OUT               a part of a region\n"
      "core-model pack [names=A,B..] [skip=N] [count=N] < +slop_trace text > TRACE\n\n"
      "CONFIG: PRESET [key=value[,value]...]...  every combination is one line\n");
  for (const Preset& p : kPresets) std::printf("  %-6s %s\n", p.name, p.what);
  for (const char* name : {"today", "ooo2"}) {
    Config c = FromPreset(name);
    std::printf("options of %s: pred=%s", name, (c.ooo ? c.out : OooConfig()).pred.direction.c_str());
    for (const auto& o : Options(&c)) std::printf(" %s=%d", o.first.c_str(), *o.second.value);
    std::printf("\n");
  }
  return 2;
}

}  // namespace

int main(int argc, char** argv) {
  const std::vector<std::string> args(argv + 1, argv + argc);
  if (args.empty()) return Usage();
  if (args[0] == "config" && args.size() == 2) return ShowPreset(args[1]);
  if (args[0] == "compare-l2") {
    if (args.size() < 3) return Usage();
    return CompareL2(args[1], {args.begin() + 2, args.end()});
  }

  if (args[0] == "pack") {
    std::string names;
    uint64_t skip = 0, count = 0;
    for (size_t i = 1; i < args.size(); i++) {
      const std::string value = args[i].substr(args[i].find('=') + 1);
      if (args[i].rfind("names=", 0) == 0) names = value;
      else if (args[i].rfind("skip=", 0) == 0) skip = std::strtoull(value.c_str(), nullptr, 10);
      else if (args[i].rfind("count=", 0) == 0) count = std::strtoull(value.c_str(), nullptr, 10);
      else return Usage();
    }
    for (char& c : names)
      if (c == ',') c = ' ';
    const uint64_t kept = Pack(stdin, stdout, names, skip, count);
    std::fprintf(stderr, "pack: %" PRIu64 " instructions kept\n", kept);
    return kept ? 0 : 1;
  }

  if (args[0] == "restored")
    return args.size() == 3 ? CompareRestored(args[1], args[2]) : Usage();

  if (args[0] == "cut") {
    if (args.size() != 6 || args[4] != ":") return Usage();
    const Trace t = LoadTrace(args[5]);
    const uint64_t skip = std::strtoull(args[2].c_str(), nullptr, 10);
    for (const Region& g : t.regions)
      if (g.name == args[1]) {
        SaveTrace(t, g.first + 1 + skip, std::strtoull(args[3].c_str(), nullptr, 10), stdout);
        return 0;
      }
    Fail("no region " + args[1]);
  }

  bool csv = false, gain = false, in_traces = false;
  const bool accuracy = args[0] == "accuracy";
  std::vector<std::string> prefixes;
  std::vector<Trace> traces;
  std::vector<Config> configs, group;
  // The label of a line: what was given, or if some options have several
  // values, only those.
  auto close_group = [&] {
    for (Config& c : group) {
      if (args[0] != "predictions" && args[0] != "memory" && !c.varied.empty())
        c.label = c.label.substr(0, c.label.find(' ')) + c.varied;
      configs.push_back(c);
    }
    group.clear();
  };
  if (args[0] == "rtl") group = {FromPreset("today")};
  for (size_t i = 1; i < args.size(); i++) {
    const std::string& a = args[i];
    if (in_traces) {
      if (accuracy) prefixes.push_back(a);
      else traces.push_back(LoadTrace(a));
    } else if (a == ":") {
      in_traces = true;
    } else if (a == "csv") {
      csv = true;
    } else if (a == "gain") {
      gain = true;
    } else if (a == "+") {
      if (accuracy) Fail("accuracy accepts only one configuration");
      close_group();
    } else if (a.find('=') == std::string::npos) {
      if (accuracy && !group.empty()) Fail("accuracy accepts only one preset");
      group = {FromPreset(a)};
    } else {
      if (accuracy && group.empty()) Fail("specify the preset before its options");
      const std::string key = a.substr(0, a.find('='));
      const std::vector<std::string> values = Split(a.substr(key.size() + 1), ',');
      std::vector<Config> more;
      for (const Config& c : group)
        for (const std::string& value : values) {
          more.push_back(c);
          Set(&more.back(), key, value);
          more.back().label += " " + key + "=" + value;
          if (values.size() > 1) more.back().varied += " " + key + "=" + value;
        }
      group = more;
    }
  }
  close_group();
  if (accuracy) {
    if (prefixes.empty() || configs.size() != 1 || csv || gain)
      Fail("usage: core-model accuracy CONFIG : PREFIX...");
    return Accuracy(configs.front(), prefixes);
  }
  if (traces.empty()) return Usage();
  if (args[0] == "check") return Check(traces) ? 1 : 0;
  if (configs.empty()) return Usage();
  if (args[0] == "rtl") return CompareRtl(traces, configs[0]);
  if (args[0] == "run") return Table(traces, configs, csv, gain);
  if (args[0] == "predictions" && !csv && !gain) return Predictions(traces, configs);
  if (args[0] == "memory" && !csv && !gain) return MemoryCounts(traces, configs);
  return Usage();
}
