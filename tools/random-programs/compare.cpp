// Reads what the core and Spike log for each instruction, and compares it.
// Formats and rules: docs/VERIFICATION.md, "Comparison rules".
#include <cctype>
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>

#include "programs.h"

namespace {

using std::string;

constexpr uint32_t kEnd = 0xa001, kLongEnd = 0x6f;  // a jump to itself: the program is over
constexpr uint32_t kMret = 0x30200073;
constexpr uint64_t kTimer = UINT64_C(1) << 63 | 7;
constexpr int kFflags = 1, kFrm = 2, kFcsr = 3, kVxsat = 9, kVxrm = 10, kVcsr = 15;
constexpr int kSstatus = 0x100, kSie = 0x104, kSip = 0x144;
constexpr int kMstatus = 0x300, kMideleg = 0x303, kMie = 0x304, kMip = 0x344;
constexpr uint64_t kSstatusBits = 0x80000003000de762;  // the part of mstatus in sstatus

uint64_t Hex(const string& s) { return std::strtoull(s.c_str(), nullptr, 16); }

// Spike's names of the exceptions.
int SpikeCause(const string& name) {
  static const std::map<string, int> kCauses = {
      {"trap_instruction_access_fault", 1}, {"trap_illegal_instruction", 2},
      {"trap_breakpoint", 3},               {"trap_load_address_misaligned", 4},
      {"trap_load_access_fault", 5},        {"trap_store_address_misaligned", 6},
      {"trap_store_access_fault", 7},       {"trap_user_ecall", 8},
      {"trap_supervisor_ecall", 9},         {"trap_machine_ecall", 11},
      {"trap_instruction_page_fault", 12},  {"trap_load_page_fault", 13},
      {"trap_store_page_fault", 15}};
  const auto it = kCauses.find(name);
  return it == kCauses.end() ? -1 : it->second;
}

bool IsVectorMemory(uint32_t insn) {
  const uint32_t width = insn >> 12 & 7;
  return (insn & 0x5f) == 7 && (width == 0 || width >= 5);
}

// The core logs the whole fcsr and vcsr, Spike their parts.
void AddCsr(Step* r, int n, uint64_t value) {
  if (n == kFcsr) {
    r->csr[kFflags] = value & 31;
    r->csr[kFrm] = value >> 5 & 7;
  } else if (n == kVcsr) {
    r->csr[kVxsat] = value & 1;
    r->csr[kVxrm] = value >> 1 & 3;
  } else {
    r->csr[n] = value;
  }
}

string Show(const char* what, const std::map<int, uint64_t>& values) {
  string out;
  char b[48];
  for (const auto& [n, value] : values) {
    std::snprintf(b, sizeof b, what[0] == 'c' ? " %s%03x=%" PRIx64 : " %s%d=%" PRIx64, what, n, value);
    out += b;
  }
  return out;
}

string Show(const Step& r) {
  char b[96];
  if (r.trap) {
    std::snprintf(b, sizeof b, "trap priv %d cause %" PRIx64 " at %" PRIx64 " tval %" PRIx64,
                  r.priv, r.cause, r.pc, r.tval);
    return b;
  }
  std::snprintf(b, sizeof b, "priv %d pc %" PRIx64 " insn %08x", r.priv, r.pc, r.insn);
  string out = b + Show("x", r.x) + Show("f", r.f) + Show("csr", r.csr);
  for (const auto& [n, value] : r.v) out += "\n      v" + std::to_string(n) + "=" + value;
  for (const auto& s : r.stores) {
    std::snprintf(b, sizeof b, " m%" PRIx64 ":%d=%" PRIx64, s[0], int(s[1]), s[2]);
    out += b;
  }
  return out;
}

// Spike logs a write of sstatus, sie or sip as one of the whole register.
int Whole(int n) { return n == kSstatus ? kMstatus : n == kSie ? kMie : n == kSip ? kMip : n; }

// mideleg: the bits of mie and mip that sie and sip show.
bool Same(const Step& a, const Step& b, bool spike, uint64_t mideleg) {
  if (a.trap != b.trap || a.pc != b.pc) return false;
  if (a.trap) return (spike || a.priv == b.priv) && a.cause == b.cause && a.tval == b.tval;
  if (a.priv != b.priv || a.insn != b.insn || a.x != b.x || a.f != b.f) return false;
  if (!spike) return a.csr == b.csr && a.stores == b.stores && a.v == b.v;
  // The core does not log what a vector store writes. The programs read the
  // memory back.
  if (a.stores != b.stores && !IsVectorMemory(a.insn)) return false;
  // Both log fflags whenever it changes. Of the other CSRs that change on
  // the side, only Spike logs some.
  if (a.csr.count(kFflags) != b.csr.count(kFflags)) return false;
  for (const auto& [n, value] : a.csr) {
    const auto it = b.csr.find(Whole(n));
    const uint64_t part = n == Whole(n) ? ~UINT64_C(0) : n == kSstatus ? kSstatusBits : mideleg;
    if (it != b.csr.end() && (it->second & part) != value) return false;
  }
  // The CSR that an instruction names must be there if Spike wrote it.
  if ((a.insn & 127) != 0x73 || (a.insn >> 12 & 3) == 0) return true;
  int n = int(a.insn >> 20);
  if (n == kFcsr) n = kFrm;
  if (n == kVcsr) n = kVxrm;
  return b.csr.count(Whole(n)) == 0 || a.csr.count(n) != 0;
}

}  // namespace

Run ReadCore(const string& path, bool timer, bool* ended, bool keep_end) {
  std::ifstream in(path);
  Run run;
  *ended = false;
  bool in_timer = false;
  for (string line; std::getline(in, line);) {
    std::istringstream words(line);
    string kind, cycle, priv, pc, word;
    words >> kind >> cycle >> priv >> pc >> word;
    Step r;
    r.priv = std::atoi(priv.c_str());
    r.pc = Hex(pc);
    if (kind == "E") {
      r.trap = true;
      r.cause = Hex(word);
      words >> word;
      r.tval = Hex(word);
      if (timer && r.cause == kTimer) in_timer = true;
      if (!in_timer) run.push_back(r);
      continue;
    }
    r.insn = uint32_t(Hex(word));
    if (in_timer) {
      in_timer = r.insn != kMret;
      continue;
    }
    if (r.insn == kEnd || r.insn == kLongEnd) {
      *ended = true;
      if (!keep_end) break;
    }
    while (words >> word) {
      const size_t equal = word.find('=');
      const int n = std::atoi(word.c_str() + 1);
      if (word[0] == 'v') {
        r.v[n] = word.substr(equal + 1);
        continue;
      }
      const uint64_t value = Hex(word.substr(equal + 1));
      if (word[0] == 'x' || word[0] == 'f') {
        (word[0] == 'x' ? r.x : r.f)[n] = value;
      } else if (word[0] == 'm') {
        const uint64_t bytes = std::strtoull(word.c_str() + word.find(':') + 1, nullptr, 10);
        r.stores.push_back({Hex(word.substr(1)), bytes, bytes < 8 ? value & ((UINT64_C(1) << 8 * bytes) - 1) : value});
      } else if (word[0] == 'c') {
        const int csr = int(Hex(word.substr(1, 3)));
        if (!timer || csr != kMip) AddCsr(&r, csr, value);  // mip shows the timer's line
      }
    }
    run.push_back(r);
    if (*ended) break;
  }
  return run;
}

Run ReadSpike(const string& path, bool* ended, bool keep_end) {
  std::ifstream in(path);
  Run run;
  *ended = false;
  bool started = false;
  for (string line; std::getline(in, line);) {
    // core   0: 3 0x0000000080000000 (0x00000297) x5  0x0000000080000000
    // core   0: 3 0x0000000080000abc (0x02058407) e32 m1 l16 v8  0x0000...
    // core   0: exception trap_illegal_instruction, epc 0x0000000080000abc
    // core   0:           tval 0x0000000000000000
    const size_t colon = line.find(':');
    if (colon == string::npos) continue;
    std::istringstream words(line.substr(colon + 1));
    string first, word;
    words >> first;
    if (first == "exception") {
      Step r;
      r.trap = true;
      words >> word;
      if (word == "interrupt" || word == "trap") {
        string number;
        words >> number;
        r.cause = std::strtoull(number.c_str() + 1, nullptr, 10) | uint64_t(word == "interrupt") << 63;
      } else {
        r.cause = uint64_t(SpikeCause(word.substr(0, word.find(','))));
      }
      words >> word >> word;
      r.pc = Hex(word);
      // A vector access that faults half way: Spike logs the elements before
      // the fault as if it had retired. The core logs only the trap: it must
      // hold them when it logs the register again.
      if (!run.empty() && !run.back().trap && run.back().pc == r.pc && r.cause >> 63 == 0 &&
          IsVectorMemory(run.back().insn)) {
        r.v = run.back().v;
        run.pop_back();
      }
      if (started) run.push_back(r);
      continue;
    }
    if (first == "tval" && !run.empty() && run.back().trap) {
      words >> word;
      run.back().tval = Hex(word);
    }
    if (first.size() != 1) continue;  // the disassembly
    Step r;
    r.priv = first[0] - '0';
    words >> word;
    r.pc = Hex(word);
    started |= r.pc == 0x80000000;  // before: Spike's boot code
    words >> word;
    r.insn = uint32_t(Hex(word.substr(1)));
    if (!started) continue;
    if (r.insn == kEnd || r.insn == kLongEnd) {
      *ended = true;
      if (!keep_end) break;
    }
    while (words >> word) {
      string value;
      if (word == "mem") {
        words >> word;
        const std::streampos here = words.tellg();
        if (words >> value && value.compare(0, 2, "0x") == 0) r.stores.push_back({Hex(word), value.size() / 2 - 1, Hex(value)});
        else words.clear(), words.seekg(here);
        continue;
      }
      // Of a vector instruction, "e32 m1 l16" comes first.
      if (std::strchr("xfvc", word[0]) == nullptr || !std::isdigit(word[1])) continue;
      if (!(words >> value)) break;
      const int n = std::atoi(word.c_str() + 1);
      if (word[0] == 'x' && n != 0) r.x[n] = Hex(value);
      if (word[0] == 'f') r.f[n] = Hex(value);
      if (word[0] == 'v') r.v[n] = value.substr(2);
      if (word[0] == 'c') AddCsr(&r, n, n == kMip ? Hex(value) & ~UINT64_C(0x80) : Hex(value));  // Spike's own timer
    }
    run.push_back(r);
    if (*ended) break;
  }
  return run;
}

// These cases all take and handle exceptions before writing the HTIF verdict.
// Two empty or prematurely terminated traces must never count as agreement.
string CheckDirected(const Run& run, uint64_t tohost, const std::vector<TrapCount>& traps, bool spike) {
  if (run.size() < 3 || run.front().trap || run.front().priv != 3 || run.front().pc != 0x80000000)
    return "missing entry at 0x80000000";
  const Step& last = run[run.size() - 2];
  const Step& loop = run.back();
  if (loop.trap || (loop.insn != kEnd && loop.insn != kLongEnd) || loop.pc != last.pc + 4 ||
      loop.priv != last.priv || !loop.x.empty() || !loop.f.empty() || !loop.csr.empty() ||
      !loop.v.empty() || !loop.stores.empty())
    return "missing or invalid exit loop after tohost";
  if (traps.empty()) return "missing trap expectations";
  std::map<std::pair<int, uint64_t>, unsigned> remaining;
  for (const auto& t : traps)
    remaining[{spike ? -1 : t.priv, t.cause}] += t.count + (has_vectors ? t.extra_vector : 0);
  for (const Step& step : run) {
    if (step.trap) {
      auto& left = remaining[{step.priv, step.cause}];
      if (!left) return "unexpected " + Show(step);
      --left;
    }
    if (&step != &last)
      for (const auto& store : step.stores)
        if (store[0] == tohost) return "instruction after tohost store";
  }
  for (const auto& [key, count] : remaining) {
    if (count)
      return "missing " + std::to_string(count) + " trap(s) with cause " + std::to_string(key.second) +
             (spike ? "" : " in privilege " + std::to_string(key.first));
  }
  if (last.trap || (last.insn & 0x707f) != 0x3023 || last.stores.size() != 1 ||
      last.stores[0] != std::array<uint64_t, 3>{tohost, 8, 1})
    return "missing final sd of 1 to tohost";
  return "";
}

string Compare(const Run& want, const Run& got, bool spike) {
  // The vector registers so far. One that only one side logs must hold the
  // same value on the other: a write may leave it as it was.
  std::vector<string> want_v(32, string(128, '0')), got_v = want_v;
  uint64_t mideleg = 0;
  for (size_t i = 0; i < want.size() && i < got.size(); i++) {
    for (const auto* v : {&want[i].v, &got[i].v})
      if (!v->empty() && (v->begin()->first < 0 || v->rbegin()->first >= 32))
        return "invalid vector register at instruction " + std::to_string(i);
    bool same = Same(want[i], got[i], spike, mideleg);
    if (want[i].csr.count(kMideleg)) mideleg = want[i].csr.at(kMideleg);
    for (const auto& [n, value] : want[i].v) want_v[size_t(n)] = value;
    for (const auto& [n, value] : got[i].v) got_v[size_t(n)] = value;
    if (want[i].trap) want_v = got_v;  // elements before the fault, of which the core logs none
    for (const auto* v : {&want[i].v, &got[i].v})
      for (const auto& [n, value] : *v) same &= want_v[size_t(n)] == got_v[size_t(n)];
    if (same) continue;
    string out = "instruction " + std::to_string(i) + "\n";
    for (size_t k = i < 4 ? 0 : i - 4; k < i; k++) out += "      both " + Show(want[k]) + "\n";
    return out + "    wanted " + Show(want[i]) + "\n       got " + Show(got[i]);
  }
  if (want.size() == got.size()) return "";
  return std::to_string(got.size()) + " instructions instead of " + std::to_string(want.size());
}
