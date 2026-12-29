// Counts what a program reached, from its trace alone: which instructions,
// and which situations. For that it follows the registers, the page tables
// and the PMP entries that the trace shows being written.
#include <algorithm>
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>

#include "../core-model/trace.h"
#include "csr_names.h"
#include "programs.h"

namespace {

using std::string;
using std::to_string;

enum Kind { kFetch, kRead, kWrite };
const char* const kKinds[] = {"fetch", "load", "store"};
const char* const kModes[] = {"U", "S", "?", "M"};

struct State {
  uint64_t x[32] = {}, f[32] = {};
  std::map<int, uint64_t> csr;            // as last written
  std::map<uint64_t, uint64_t> memory;    // what scalar stores of 8 bytes wrote
  int mpp = 0;
  int vtype = -1;                         // -1: none, or not legal
  uint64_t vl = 0;

  bool bit(int number, int n) { return csr[number] >> n & 1; }
};

int64_t Extend(uint64_t v, int bits) { return int64_t(v << (64 - bits)) >> (64 - bits); }

// Which PMP entry stops an access, in words; empty if none does.
string Protected(State* s, uint64_t address, uint64_t size, Kind kind, int priv) {
  uint64_t below = 0;
  for (int i = 0; i < 16; i++) {
    const uint64_t top = s->csr[0x3b0 + i] << 2;
    const int config = int(s->csr[i < 8 ? 0x3a0 : 0x3a2] >> (i % 8 * 8) & 255), mode = config >> 3 & 3;
    uint64_t from = below, to = top;  // TOR
    below = top;
    if (mode == 0) continue;
    if (mode == 2) from = top, to = top + 4;
    if (mode == 3) {
      const uint64_t span = UINT64_C(8) << __builtin_ctzll(~(top >> 2));
      from = top & ~(span - 1);
      to = from + span;
      if (span == 0) from = 0, to = ~UINT64_C(0);  // all of memory
    }
    if (address + size <= from || address >= to) continue;
    static const char* const kNames[] = {"", "TOR", "NA4", "NAPOT"};
    if (address < from || address + size > to) return string(kNames[mode]) + " entry around a part of it";
    const bool allowed = config >> (kind == kFetch ? 2 : kind == kRead ? 0 : 1) & 1;
    if (allowed || (priv == 3 && !(config & 128))) return "";
    return string(kNames[mode]) + " entry";
  }
  return priv == 3 ? "" : "no entry";
}

// What the page tables say about an access.
struct Walk {
  string page;    // the size of the page, or what is wrong
  bool fault = false;
  string on_the_side;
  uint64_t address = 0;
};
Walk Translate(State* s, uint64_t va, Kind kind, int priv) {
  Walk w;
  w.address = va;
  auto wrong = [&](const string& why) {
    w.page = why;
    w.fault = true;
    return w;
  };
  if (int64_t(va) != Extend(va, 39)) return wrong("no address of Sv39");
  uint64_t table = (s->csr[0x180] & ((UINT64_C(1) << 44) - 1)) << 12;
  for (int level = 2; level >= 0; level--) {
    const int shift = 12 + 9 * level;
    const uint64_t at = table + (va >> shift & 511) * 8;
    const string stopped = Protected(s, at, 8, kRead, 1);
    if (!stopped.empty()) return wrong("page table behind a " + stopped);
    const uint64_t pte = s->memory[at], page = (pte >> 10 & ((UINT64_C(1) << 44) - 1)) << 12;
    const bool r = pte & 2, wr = pte & 4, x = pte & 8, user = pte & 16, napot = pte >> 63;
    if (!(pte & 1)) return wrong("entry not valid");
    if (pte >> 54 & 511) return wrong("reserved bits");
    if (!r && wr) return wrong("write without read");
    if (!r && !x) {
      if (level == 0) return wrong("no page at the last level");
      if (napot || (pte & 0xd0)) return wrong("reserved bits of a pointer");
      table = page;
      continue;
    }
    if (napot && (level > 0 || (page >> 12 & 15) != 8)) return wrong("reserved size");
    const uint64_t offset = napot ? 0xffff : (UINT64_C(1) << shift) - 1;
    if (!napot && (page & offset)) return wrong("page not on its boundary");
    if (priv == 0 && !user) return wrong("page of S from U");
    if (priv == 1 && user && kind == kFetch) return wrong("code of U from S");
    if (priv == 1 && user && !s->bit(0x300, 18)) return wrong("page of U from S");
    if (priv == 1 && user) w.on_the_side = "page of U from S, with SUM";
    if (kind == kFetch ? !x : kind == kWrite ? !wr : !r && !(x && s->bit(0x300, 19))) return wrong("not allowed");
    if (kind == kRead && !r) w.on_the_side = "page only for code, with MXR";
    if (kind == kWrite && !(pte & 128)) {
      w.on_the_side = "first store to a page sets D";
      s->memory[at] |= 128;
    }
    w.page = napot ? "64 KiB" : level == 2 ? "1 GiB" : level == 1 ? "2 MiB" : "4 KiB";
    w.address = (page & ~offset) | (va & offset);
    return w;
  }
  return w;
}

const char* Cause(uint64_t cause) {
  static const std::map<uint64_t, const char*> kNames = {
      {1, "fetch access fault"},      {2, "illegal instruction"},     {3, "breakpoint"},
      {4, "misaligned load"},         {5, "load access fault"},       {6, "misaligned store"},
      {7, "store access fault"},      {8, "ecall"},                   {9, "ecall"},
      {11, "ecall"},                  {12, "fetch page fault"},       {13, "load page fault"},
      {15, "store page fault"},       {1 | UINT64_C(1) << 63, "software interrupt"},
      {5 | UINT64_C(1) << 63, "timer interrupt"}, {9 | UINT64_C(1) << 63, "external interrupt"}};
  const auto it = kNames.find(cause);
  return it == kNames.end() ? "other trap" : it->second;
}

string Vtype(int vtype) {
  const int lmul = int(Extend(uint64_t(vtype) & 7, 3));
  return "e" + to_string(8 << (vtype >> 3 & 7)) + (lmul < 0 ? " mf" : " m") + to_string(1 << std::abs(lmul));
}
uint64_t Vlmax(int vtype) {
  const int lmul = int(Extend(uint64_t(vtype) & 7, 3)), all = 64 >> (vtype >> 3 & 7);
  return uint64_t(lmul < 0 ? all >> -lmul : all << lmul);
}

bool Boxed(uint64_t v) { return v >> 32 == 0xffffffff; }

// Conditional branches, by funct3.
const char* const kBranches[] = {"beq", "bne", "", "", "blt", "bge", "bltu", "bgeu"};

// By the lower bits of funct3.
const char* const kDivisions[] = {"div", "divu", "rem", "remu"};

// Units whose integer results come late or from the side, so that they have a
// way of their own to the next instruction.
const std::map<int, const char*> kUnits = {
    {kBext, "bit manipulation"}, {kMul, "MUL"}, {kMulh, "MULH"}, {kDiv, "division"}, {kLoad, "load"},
    {kAmo, "AMO"}, {kJal, "JAL"}, {kJalr, "JALR"}, {kFp, "FP instruction"}, {kCsr, "CSR instruction"}};

const char* const kRounding[] = {"to nearest, even", "to zero", "down", "up", "to nearest, away"};

}  // namespace

void Cover(const Run& run, Coverage* coverage) {
  State s;
  Counts& n = coverage->situations;
  uint64_t fetched = 1;  // page of the last instruction, with the mode
  for (size_t i = 0; i < run.size(); i++) {
    const Step& r = run[i];
    const int priv = r.priv, to = i + 1 < run.size() ? run[i + 1].priv : 3;
    const bool sv39 = s.csr[0x180] >> 60 == 8;
    // Loads and stores of M can have the rights of another mode.
    const int as = priv == 3 && s.bit(0x300, 17) ? s.mpp : priv;

    if (r.trap) {
      n[Cause(r.cause) + string(", ") + kModes[priv] + " to " + kModes[to]]++;
      if (!has_vectors && r.cause == 2 && OfVectors(uint32_t(r.tval)))
        n[string((r.tval & 127) == 0x73 ? "vector CSR" : "vector instruction") + " that is not there, in " + kModes[priv]]++;
      if (r.cause == 2 && Reserved(uint32_t(r.tval))) {
        // Those near a vector instruction only where that would run.
        const bool vector = s.vtype >= 0 && (s.csr[0x300] & 0x600) != 0 && (s.csr[0x300] & 0x6000) != 0;
        for (const ReservedKind& kind : ReservedKinds())
          if ((uint32_t(r.tval) & ~kind.open) == kind.bits && (vector || !kind.near)) n[kind.name]++;
      }
      if (r.cause >> 63) {
        if (s.bit(to == 3 ? 0x305 : 0x105, 0)) n[string("interrupt through the table of ") + kModes[to]]++;
        const uint64_t mine = to == 3 ? ~s.csr[0x303] : s.csr[0x303], ready = s.csr[0x344] & s.csr[0x304] & mine;
        if (ready & (ready - 1)) n[string("the first of several interrupts, to ") + kModes[to]]++;
      }
      const Kind kind = r.cause == 1 || r.cause == 12 ? kFetch : r.cause == 5 || r.cause == 13 ? kRead : kWrite;
      const int who = kind == kFetch ? priv : as;
      const bool page_fault = r.cause == 12 || r.cause == 13 || r.cause == 15;
      if (page_fault || r.cause == 1 || r.cause == 5 || r.cause == 7) {
        Walk w;
        w.address = r.tval;
        if (sv39 && who < 3) w = Translate(&s, r.tval, kind, who);
        // An AMO or a split access can fail at another address than tval.
        const string why = w.fault ? w.page : Protected(&s, w.address, 8, kind, who);
        n[string(page_fault ? "page fault: " : "access fault: ") + (why.empty() ? "other" : why)]++;
        if (page_fault && kind == kFetch && r.tval != r.pc) n["page fault in the second half of an instruction"]++;
      }
      if (to == 3) s.mpp = priv;
      continue;
    }

    // The instruction itself, for a vector one with vtype.
    const uint32_t w = r.insn, op = (w & 3) == 3 ? w & 127 : 0, f3 = w >> 12 & 7;
    const int rd = int(w >> 7 & 31), rs1 = int(w >> 15 & 31), rs2 = int(w >> 20 & 31);
    const bool vset = op == 0x57 && f3 == 7;
    const bool vector = (op == 0x57 && !vset) || ((op == 7 || op == 0x27) && (f3 == 0 || f3 > 4));
    coverage->words[w | (vector ? uint64_t(s.vtype + 2) << 32 : 0)]++;

    // Where it runs.
    n[string("instructions in ") + kModes[priv] + (priv == 3 ? "" : sv39 ? ", Sv39" : ", no translation")]++;
    const uint64_t page = r.pc >> 12 << 2 | uint64_t(priv);
    if (sv39 && priv < 3 && page != fetched) n["fetch, " + Translate(&s, r.pc, kFetch, priv).page + " page"]++;
    fetched = page;

    const Inst x = Decode(r.pc, w);
    const bool memory = x.cls == kLoad || x.cls == kStore || x.cls == kAmo;
    const bool lr = op == 0x2f && w >> 27 == 2, sc = op == 0x2f && w >> 27 == 3;
    if (memory && as < 3) {
      const Kind kind = x.cls == kLoad || lr ? kRead : kWrite;
      const string who = priv == 3 ? string(", M as ") + kModes[as] : "";
      if (priv == 3) n[string("load or store of M with the rights of ") + kModes[as]]++;
      if (sv39) {
        const Walk t = Translate(&s, s.x[x.rs1] + uint64_t(ImmOf(w)), kind, as);
        if (!t.fault) n[string(kKinds[kind]) + ", " + t.page + " page"]++;
        if (!t.fault && !t.on_the_side.empty()) n[t.on_the_side]++;
      }
    }
    if (sc) n[r.stores.empty() ? "SC fails" : "SC succeeds"]++;
    if (x.cls == kDiv) {
      const int bits = op == 0x3b ? 32 : 64;
      const int64_t a = Extend(s.x[rs1], bits), b = Extend(s.x[rs2], bits);
      const string name = kDivisions[f3 & 3] + string(bits == 32 ? "w" : "");
      if (b == 0) n[name + " by 0"]++;
      if (!(f3 & 1) && b == -1 && a == Extend(UINT64_C(1) << (bits - 1), bits)) n[name + " overflows"]++;
    }
    if (x.cls == kBranch && i + 1 < run.size()) {
      const uint64_t next = run[i + 1].pc;
      n[(op != 0 ? kBranches[f3] : w >> 13 & 1 ? "c.bnez" : "c.beqz") +
        string(next == r.pc + x.len ? ", not taken" : next < r.pc ? ", taken backwards" : ", taken forwards")]++;
    }
    // vmv.x.s, vcpop.m, vfirst.m
    if (op == 0x57 && f3 == 2 && w >> 26 == 0x10 && rd == 0) n["rd = x0, vector instruction"]++;
    else if (x.rd == 0 && kUnits.count(x.cls)) n[string("rd = x0, ") + (lr ? "LR" : sc ? "SC" : kUnits.at(x.cls))]++;

    if (op == 0x73 && f3 != 0) {
      const int number = int(w >> 20);
      const string name = kCsrNames.count(number) ? kCsrNames.at(number) : "csr " + to_string(number);
      if ((f3 & 3) != 1 || rd != 0) n["read of " + name]++;
      if ((f3 & 3) == 1 || rs1 != 0) n["write of " + name]++;
    }
    if (op == 0x0f && f3 == 0 && w >> 20 != 0xff) n["FENCE of some kinds of accesses only"]++;
    if ((op == 0x13 || op == 0x33 || op == 0x1b || op == 0x3b || op == 0x37 || op == 0x17) && rd == 0 && w != 0x13)
      n["HINT of 32 bits"]++;
    if (op == 0 && x.cls != kSystem) {
      const int c = int(w & 3) << 3 | int(w >> 13), c_rd = int(w >> 7 & 31);
      const bool zero = (w & 0x107c) == 0;  // the immediate
      if ((c == 010 && (c_rd == 0) != zero) || ((c == 012 || c == 013) && c_rd == 0) || (c == 020 && (c_rd == 0 || zero)) ||
          (c == 014 && (w >> 11 & 1) == 0 && zero) || (c == 024 && c_rd == 0 && (w >> 2 & 31) != 0))
        n["HINT of 16 bits"]++;
    }

    // Scalar floating point.
    const bool fma = op == 0x43 || op == 0x47 || op == 0x4b || op == 0x4f;
    if (op == 0x53 || fma) {
      const int f5 = int(w >> 27);
      const bool single = (w >> 25 & 3) == 0;
      const bool rounds = fma || f5 < 4 || f5 == 8 || f5 == 11 || f5 == 24 || f5 == 26;
      if (rounds) n[string("scalar FP rounds ") + kRounding[f3 == 7 ? s.csr[2] % 5 : f3 % 5] + (f3 == 7 ? ", from frm" : "")]++;
      const bool from_f = f5 != 26 && f5 != 30 && !(f5 == 28 && f3 == 0) && f5 != 8;
      const bool two = f5 < 8 || f5 == 20;
      if (single && from_f && (!Boxed(s.f[rs1]) || (two && !Boxed(s.f[rs2])))) n["single not NaN-boxed"]++;
    }
    if (r.csr.count(1)) {
      static const char* const kFlags[] = {"inexact", "underflow", "overflow", "division by zero", "invalid"};
      for (int k = 0; k < 5; k++)
        if ((r.csr.at(1) & ~s.csr[1]) >> k & 1 && op != 0x73) n[string(vector ? "vector" : "scalar") + " FP raises " + kFlags[k]]++;
    }

    // Vector: vtype and vl.
    if (vector) {
      const bool whole = op != 0x57 && (w >> 26 & 3) == 0 && rs2 == 8;
      if (s.vtype >= 0 && !whole) {
        n["vector, " + Vtype(s.vtype)]++;
        n[s.vtype & 64 ? "vector, tail agnostic" : "vector, tail undisturbed"]++;
        if (!(w >> 25 & 1)) n[s.vtype & 128 ? "vector, mask agnostic" : "vector, mask undisturbed"]++;
        n[s.vl == 0 ? "vector, vl 0" : s.vl == Vlmax(s.vtype) ? "vector, vl as large as it can be" : "vector, vl between"]++;
      }
      if (op == 0x57 && (f3 == 1 || f3 == 5) && s.vtype >= 0) {
        if (f3 == 5 && (s.vtype >> 3 & 7) == 2 && !Boxed(s.f[rs1]))
          n["vector, single from an f register not NaN-boxed"]++;
        n[string("vector FP rounds ") + kRounding[s.csr[2] % 5]]++;
      }
      if (op == 0x57 && (f3 == 0 || f3 == 2 || f3 == 4 || f3 == 6)) {  // vaadd, vsmul, vssrl and the like
        const int f6 = int(w >> 26);
        const bool wide = f3 == 0 || f3 == 4;
        if (wide ? f6 == 0x27 || (f6 >= 0x2a && f6 <= 0x2f && f6 != 0x2c && f6 != 0x2d) : f6 >= 8 && f6 <= 11)
          n["fixed point rounds as vxrm " + to_string(s.csr[10])]++;
      }

    }
    if (vset) {
      const bool immediate = w >> 30 == 3, from_register = w >> 30 == 2;
      const uint64_t vtype = from_register ? s.x[rs2] : w >> 20 & (immediate ? 0x3ff : 0x7ff);
      const int lmul = int(Extend(vtype & 7, 3)), sew = int(vtype >> 3 & 7);
      const bool legal = vtype < 256 && lmul != -4 && sew < 4 && lmul >= sew - 3;
      s.vtype = legal ? int(vtype) : -1;
      const uint64_t most = legal ? Vlmax(s.vtype) : 0;
      const uint64_t want = immediate ? uint64_t(rs1) : rs1 != 0 ? s.x[rs1] : rd != 0 ? ~UINT64_C(0) : s.vl;
      if (!legal) n["vtype that is not legal"]++;
      s.vl = std::min(want, most);
    }
    if (op == 0x73 && w >> 20 == 0xc20 && rd != 0) {  // vl, read behind a fault-only-first load
      if (r.x.at(rd) < s.vl) n["fault-only-first load cut short"]++;
      s.vl = r.x.at(rd);
    }
    if (op == 0x73 && (w >> 20 == 9 || w >> 20 == 15) && rd != 0) {  // vxsat or vcsr
      if ((r.x.at(rd) & 1) && !s.csr[9]) n["fixed point saturates"]++;
      s.csr[9] = r.x.at(rd) & 1;
    }
    if (op == 0x73 && w >> 20 == 8 && rd != 0 && r.x.at(rd) != 0) n["vector access stopped half way"]++;

    // What it leaves behind.
    if (w == 0x30200073) {  // mret
      if (s.mpp != 3) s.csr[0x300] &= ~UINT64_C(0x20000);
      s.mpp = 0;
    }
    for (const auto& [reg, value] : r.x) s.x[reg] = value;
    for (const auto& [reg, value] : r.f) s.f[reg] = value;
    for (const auto& [number, value] : r.csr) {
      s.csr[number] = value;
      constexpr uint64_t kBoth = 0xc0000;  // SUM and MXR
      if (number == 0x100) s.csr[0x300] = (s.csr[0x300] & ~kBoth) | (value & kBoth);
      if (number == 0x300) s.mpp = int(value >> 11 & 3);
      if (number == 0x104 || number == 0x144) {  // sie and sip are parts of mie and mip
        uint64_t& all = s.csr[number + 0x200];
        all = (all & ~s.csr[0x303]) | (value & s.csr[0x303]);
      }
    }
    for (const auto& store : r.stores)
      if (store[1] == 8) s.memory[store[0]] = store[2];
  }
}

void Add(const Coverage& from, Coverage* to) {
  for (const auto& [word, count] : from.words) to->words[word] += count;
  for (const auto& [what, count] : from.situations) to->situations[what] += count;
}

Counts Name(const Coverage& coverage, const string& gcc, const string& files) {
  {
    std::ofstream out(files + ".S");
    for (const auto& [word, count] : coverage.words)
      out << ((word & 3) == 3 ? ".insn 4, " : ".insn 2, ") << uint32_t(word) << "\n";
  }
  const string objdump = gcc.substr(0, gcc.rfind("gcc")) + "objdump";
  const string command = gcc + kMarch + " -c " + files + ".S -o " + files + ".o && " + objdump +
                         " -dz -M no-aliases " + files + ".o > " + files + ".txt";
  if (coverage.words.empty() || std::system(command.c_str()) != 0) return {};
  // "   4:	00c58533          	add	a0,a1,a2", one line for each word
  Counts n = coverage.situations;
  std::ifstream in(files + ".txt");
  auto word = coverage.words.begin();
  for (string line; std::getline(in, line) && word != coverage.words.end();) {
    const size_t colon = line.find(":\t");
    if (colon == string::npos) continue;
    std::istringstream fields(line.substr(colon + 2));
    string bits, name;
    fields >> bits >> name;
    const auto [w, count] = *word++;
    if (std::strtoul(bits.c_str(), nullptr, 16) != uint32_t(w)) return {};  // lost count
    n[name] += count;
    if (w >> 32 == 0) continue;
    const bool masked = !(w >> 25 & 1);
    n[name + (masked ? ", masked" : ", not masked")] += count;
    if (w >> 32 > 1) n[name + ", e" + to_string(8 << (((w >> 32) - 2) >> 3 & 7))] += count;
  }
  for (const char* end : {".S", ".o", ".txt"}) std::remove((files + end).c_str());
  return n;
}

std::vector<string> MustHappen() {
  std::vector<string> all = {
      "ecall, M to M", "ecall, S to M", "ecall, U to M", "ecall, U to S",
      "fetch access fault, S to M", "fetch access fault, U to M", "load access fault, M to M",
      "load access fault, S to M", "load access fault, U to M", "store access fault, M to M",
      "store access fault, S to M", "store access fault, U to M",
      "interrupt through the table of M", "interrupt through the table of S",
      "the first of several interrupts, to M", "the first of several interrupts, to S",
      "access fault: NAPOT entry", "access fault: TOR entry", "access fault: page table behind a NAPOT entry",
      "access fault: page table behind a TOR entry", "access fault: NA4 entry around a part of it",
      "access fault: TOR entry around a part of it", "page fault: no address of Sv39", "page fault: entry not valid",
      "page fault: reserved bits", "page fault: write without read", "page fault: no page at the last level",
      "page fault: reserved bits of a pointer", "page fault: reserved size", "page fault: page not on its boundary",
      "page fault: page of S from U", "page fault: page of U from S", "page fault: code of U from S",
      "page fault: not allowed", "page fault in the second half of an instruction", "page of U from S, with SUM",
      "page only for code, with MXR", "first store to a page sets D", "instructions in M",
      "instructions in S, no translation", "instructions in S, Sv39", "instructions in U, no translation",
      "instructions in U, Sv39", "load or store of M with the rights of S", "load or store of M with the rights of U",
      "SC succeeds", "SC fails", "rd = x0, LR", "rd = x0, SC",
      "FENCE of some kinds of accesses only", "HINT of 16 bits", "HINT of 32 bits",
      "single not NaN-boxed"};
  const std::vector<string> with_unit = {
      "rd = x0, vector instruction", "vector, single from an f register not NaN-boxed", "fixed point saturates",
      "vector, tail agnostic", "vector, tail undisturbed", "vector, mask agnostic", "vector, mask undisturbed",
      "vector, vl 0", "vector, vl between", "vector, vl as large as it can be", "vtype that is not legal",
      "fault-only-first load cut short", "vector access stopped half way"};
  if (has_vectors) all.insert(all.end(), with_unit.begin(), with_unit.end());
  else
    for (const string what : {"vector instruction", "vector CSR"})
      for (const string mode : {"U", "S", "M"}) all.push_back(what + " that is not there, in " + mode);
  for (const string way : {"M to M", "S to M", "S to S", "U to M", "U to S"}) {
    for (const string what : {"illegal instruction", "breakpoint", "misaligned load", "misaligned store",
                              "fetch page fault", "load page fault", "store page fault", "software interrupt",
                              "timer interrupt", "external interrupt"})
      if (what != "fetch page fault" || way[0] != 'M') all.push_back(what + ", " + way);
  }
  for (const auto& [unit, name] : kUnits) all.push_back(string("rd = x0, ") + name);
  for (const string half : {"", "w"}) {
    for (const string name : kDivisions) all.push_back(name + half + " by 0");
    for (const string name : {"div", "rem"}) all.push_back(name + half + " overflows");
  }
  for (const string branch : {"beq", "bne", "blt", "bge", "bltu", "bgeu", "c.beqz", "c.bnez"})
    for (const string way : {", not taken", ", taken backwards", ", taken forwards"}) all.push_back(branch + way);
  for (const ReservedKind& kind : ReservedKinds()) all.push_back(kind.name);
  for (const string kind : kKinds)
    for (const string page : {"4 KiB", "64 KiB", "2 MiB", "1 GiB"}) all.push_back(kind + ", " + page + " page");
  for (const string& unit : has_vectors ? std::vector<string>{"scalar", "vector"} : std::vector<string>{"scalar"}) {
    for (const string flag : {"inexact", "underflow", "overflow", "division by zero", "invalid"})
      all.push_back(unit + " FP raises " + flag);
    for (const string mode : kRounding) all.push_back(unit + " FP rounds " + mode);
  }
  for (const string mode : kRounding) all.push_back("scalar FP rounds " + mode + ", from frm");
  if (!has_vectors) return all;
  for (int vxrm = 0; vxrm < 4; vxrm++) all.push_back("fixed point rounds as vxrm " + to_string(vxrm));
  for (int sew = 0; sew < 4; sew++)
    for (int lmul = sew - 3; lmul < 4; lmul++) all.push_back("vector, " + Vtype(sew << 3 | (lmul & 7)));
  return all;
}
