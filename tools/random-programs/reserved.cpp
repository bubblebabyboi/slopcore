// The encodings that the core must refuse: nothing is defined for them, or
// only by an extension that it does not have. Written down from the ISA
// manual and not from the decoder, whose mistakes it is there to find.
#include <cstdio>

#include "programs.h"

namespace {

// What there is, by opcode: all with these bits of funct7, these values of
// funct3 (one bit for each) and these of the rs2 and rs1 fields.
struct Defined {
  uint32_t opcode, mask, funct7, functions, rs2 = ~0u, rs1 = ~0u;
};
const Defined kDefined[] = {
    {0x37, 0, 0, 0xff}, {0x17, 0, 0, 0xff}, {0x6f, 0, 0, 0xff},      // lui, auipc, jal
    {0x03, 0, 0, 0x7f}, {0x23, 0, 0, 0x0f},                          // loads, stores
    {0x63, 0, 0, 0xf3}, {0x67, 0, 0, 0x01}, {0x0f, 0, 0, 0x03},      // branches, jalr, fences
    // Register and immediate, 64 and 32 bits.
    {0x13, 0, 0, 0xdd}, {0x13, 0x7e, 0x00, 0x22}, {0x13, 0x7e, 0x20, 0x20},   // slli, srli, srai
    {0x13, 0x7e, 0x14, 0x02}, {0x13, 0x7e, 0x24, 0x22}, {0x13, 0x7e, 0x34, 0x02},  // bseti, bclri, bexti, binvi
    {0x13, 0x7e, 0x30, 0x20}, {0x13, 0x7f, 0x30, 0x02, 0x37},                 // rori, clz to sext.h
    {0x13, 0x7f, 0x14, 0x20, 1 << 7}, {0x13, 0x7f, 0x34, 0x20, 1 << 7},       // orc.b, brev8
    {0x13, 0x7f, 0x35, 0x20, 1 << 24},                                        // rev8
    {0x13, 0x7f, 0x18, 0x02, 0x07ff0001}, {0x13, 0x7f, 0x08, 0x02, 0xff},     // aes64im, aes64ks1i, sha256, sha512
    {0x1b, 0, 0, 0x01}, {0x1b, 0x7f, 0x00, 0x22}, {0x1b, 0x7f, 0x20, 0x20},   // addiw, slliw, srliw, sraiw
    {0x1b, 0x7e, 0x04, 0x02}, {0x1b, 0x7f, 0x30, 0x20}, {0x1b, 0x7f, 0x30, 0x02, 7},  // slli.uw, roriw, clzw to cpopw
    // Two registers, 64 and 32 bits.
    {0x33, 0x7e, 0x00, 0xff}, {0x33, 0x7f, 0x20, 0xf1}, {0x33, 0x7f, 0x05, 0xfe},  // base and M, sub to andn, clmul to maxu
    {0x33, 0x7f, 0x10, 0x54}, {0x33, 0x7f, 0x30, 0x22}, {0x33, 0x7f, 0x14, 0x16},  // sh1add, rol, bset and xperm
    {0x33, 0x7f, 0x24, 0x22}, {0x33, 0x7f, 0x34, 0x02}, {0x33, 0x7f, 0x04, 0x90},  // bclr, binv, pack
    {0x33, 0x7f, 0x07, 0xa0}, {0x33, 0x79, 0x19, 0x01}, {0x33, 0x7f, 0x3f, 0x01},  // czero, aes64, aes64ks2
    {0x3b, 0x7f, 0x00, 0x23}, {0x3b, 0x7f, 0x20, 0x21}, {0x3b, 0x7f, 0x01, 0xf1},  // base, subw, M
    {0x3b, 0x7f, 0x30, 0x22}, {0x3b, 0x7f, 0x04, 0x11}, {0x3b, 0x7f, 0x10, 0x54},  // rolw, add.uw and packw, sh1add.uw
    // Atomic: all the others, amoswap, sc, lr.
    {0x2f, 0x0c, 0x00, 0x0c}, {0x2f, 0x7c, 0x04, 0x0c}, {0x2f, 0x7c, 0x0c, 0x0c}, {0x2f, 0x7c, 0x08, 0x0c, 1},
    // Floating point; rounding modes 5 and 6 are not there. FMA has one opcode here.
    {0x43, 0x02, 0x00, 0x9f}, {0x53, 0x72, 0x00, 0x9f}, {0x53, 0x7e, 0x2c, 0x9f, 1},  // fadd to fdiv, fsqrt
    {0x53, 0x7e, 0x10, 0x07}, {0x53, 0x7e, 0x14, 0x03}, {0x53, 0x7e, 0x50, 0x07},     // fsgnj, fmin, feq
    {0x53, 0x7f, 0x20, 0x9f, 2}, {0x53, 0x7f, 0x21, 0x9f, 1}, {0x53, 0x76, 0x60, 0x9f, 15},  // fcvt
    {0x53, 0x7e, 0x70, 0x03, 1}, {0x53, 0x7e, 0x78, 0x01, 1},                         // fmv.x and fclass, fmv.f
    // FP and vector loads: unit stride and fault-only-first, indexed, strided, vlm, vl1re to vl8re.
    {0x07, 0, 0, 0x0c}, {0x07, 0x0e, 0x00, 0xe1, 0x10001}, {0x07, 0x0a, 0x02, 0xe1}, {0x07, 0x0e, 0x04, 0xe1},
    {0x07, 0x7f, 0x01, 0x01, 1 << 11}, {0x07, 0x7f, 0x01, 0xe1, 1 << 8}, {0x07, 0x7f, 0x11, 0xe1, 1 << 8},
    {0x07, 0x7f, 0x31, 0xe1, 1 << 8}, {0x07, 0x7f, 0x71, 0xe1, 1 << 8},
    // Stores: vs1r to vs8r have one width only.
    {0x27, 0, 0, 0x0c}, {0x27, 0x0e, 0x00, 0xe1, 1}, {0x27, 0x0a, 0x02, 0xe1}, {0x27, 0x0e, 0x04, 0xe1},
    {0x27, 0x7f, 0x01, 0x01, 1 << 11}, {0x27, 0x7f, 0x01, 0x01, 1 << 8}, {0x27, 0x7f, 0x11, 0x01, 1 << 8},
    {0x27, 0x7f, 0x31, 0x01, 1 << 8}, {0x27, 0x7f, 0x71, 0x01, 1 << 8},
    // vsetvli, vsetivli, vsetvl.
    {0x57, 0x40, 0x00, 0x80}, {0x57, 0x60, 0x60, 0x80}, {0x57, 0x7f, 0x40, 0x80},
    // What kVector has a * for. Always with v0: vadc, vsbc, vmerge. Never with a mask: vmv.v,
    // vmv1r to vmv8r, vmv.x.s and vfmv.f.s, vmv.s.x and vfmv.s.f, vcompress, vmandn to vmxnor.
    {0x57, 0x7f, 0x20, 0x19}, {0x57, 0x7f, 0x24, 0x11}, {0x57, 0x7f, 0x2e, 0x39}, {0x57, 0x7f, 0x2f, 0x39, 1},
    {0x57, 0x7f, 0x4f, 0x08, ~0u, 0x8b}, {0x57, 0x7f, 0x21, 0x06, ~0u, 1}, {0x57, 0x7f, 0x21, 0x60, 1},
    {0x57, 0x7f, 0x2f, 0x04}, {0x57, 0x71, 0x31, 0x04},
    // With one or without: vcpop and vfirst, vzext and vsext, vmsbf to viota, vid, vfcvt, vfsqrt to vfclass.
    {0x57, 0x7e, 0x20, 0x04, ~0u, 3 << 16}, {0x57, 0x7e, 0x24, 0x04, ~0u, 0xfc},
    {0x57, 0x7e, 0x28, 0x04, ~0u, 0x1000e}, {0x57, 0x7e, 0x28, 0x04, 1, 1 << 17},
    {0x57, 0x7e, 0x24, 0x02, ~0u, 0xffdfcf}, {0x57, 0x7e, 0x26, 0x02, ~0u, 0x10031},
    // System: CSRs, ecall and ebreak, sret and wfi, mret, sfence.vma.
    {0x73, 0, 0, 0xee}, {0x73, 0x7f, 0x00, 0x01, 3}, {0x73, 0x7f, 0x08, 0x01, 0x24}, {0x73, 0x7f, 0x18, 0x01, 4},
    {0x73, 0x7f, 0x09, 0x01},
};

// Vector arithmetic by funct3, 0 to 6, and funct6, as in the table at the end of the chapter:
// x there is one, - there is none, * see kDefined. Some of the others are reserved for some
// vtype or registers, which is not looked at here.
const char* const kVector[] = {
    // 000000          010000             100000             110000
    "x-x-xxxx-xxxx-x-" "*x*x---*xxxxxx--" "xxxx-x-xxxxxxxxx" "xx--------------",  // OPIVV
    "xxxxxxxxxxx-----" "*-**----xx-xx---" "x---x---xxxxxxxx" "xxxxx-x-x---xxxx",  // OPFVV
    "xxxxxxxxxxxx----" "*-*-*--*********" "xxxxxxxx-x-x-x-x" "xxxxxxxxx-xxxx-x",  // OPMVV
    "x--x-----xxxx-xx" "*x-----*xx--xxxx" "xx---x-*xxxxxxxx" "----------------",  // OPIVI
    "x-xxxxxx-xxxx-xx" "*x*x---*xxxxxxxx" "xxxx-x-xxxxxxxxx" "----------------",  // OPIVX
    "x-x-x-x-xxx---xx" "*------*xx-xxx-x" "xx--x--xxxxxxxxx" "x-x-x-x-x---xxxx",  // OPFVF
    "--------xxxx--xx" "*---------------" "xxxxxxxx-x-x-x-x" "xxxxxxxxx-xxxxxx",  // OPMVX
};

// One field away from an instruction (#318): at random they would hardly come up. Their vector
// registers begin a group of eight, so that nothing else is wrong with them.
constexpr uint32_t kMask = 1u << 25, kVs2 = 3u << 23, kVd = 3u << 10, kGroups = kVs2 | kVd;
constexpr uint32_t kRs1 = 31u << 15, kRd = 31u << 7;
const ReservedKind kNear[] = {
    {"vsub.vi", 0x08003057, kMask | kGroups | kRs1},   {"vminu.vi", 0x10003057, kMask | kGroups | kRs1},
    {"vmin.vi", 0x14003057, kMask | kGroups | kRs1},   {"vmaxu.vi", 0x18003057, kMask | kGroups | kRs1},
    {"vmax.vi", 0x1c003057, kMask | kGroups | kRs1},   {"vmsltu.vi", 0x68003057, kMask | kGroups | kRs1},
    {"vsbc.vim", 0x48003057, kGroups | kRs1},          {"vmsbc.vi", 0x4e003057, kGroups | kRs1},
    {"vmsbc.vim", 0x4c003057, kGroups | kRs1},         {"vmv1r.v with a mask", 0x9c003057, kGroups},
    {"vmv2r.v with a mask", 0x9c00b057, kGroups},      {"vmv4r.v with a mask", 0x9c01b057, kGroups},
    {"vmv8r.v with a mask", 0x9c03b057, kGroups},      {"vmv.x.s with a mask", 0x40002057, kVs2 | kRd},
    {"vmv.s.x with a mask", 0x40006057, kRs1 | kVd},   {"vfmv.f.s with a mask", 0x40001057, kVs2 | kRd},
    {"vfmv.s.f with a mask", 0x40005057, kRs1 | kVd},
};

bool ReservedShort(uint32_t w) {
  const uint32_t rd = w >> 7 & 31, imm = (w >> 7 & 32) | (w >> 2 & 31);
  switch ((w & 3) << 3 | w >> 13) {
    case 000: return (w & 0x1fe0) == 0;                         // c.addi4spn of 0, and all zeros
    case 004: return w & 0x1000 || (w & 0x0c40) == 0x0c40;      // c.lbu to c.sh
    case 011: return rd == 0;                                   // c.addiw
    case 013: return imm == 0;                                  // c.lui, c.addi16sp
    case 014: return (w & 0x1c60) == 0x1c60 && (w & 0x18) == 0x18;  // behind c.not
    case 022: case 023: return rd == 0;                         // c.lwsp, c.ldsp
    case 024: return (w & 0x1ffc) == 0;                         // c.jr
    default: return false;
  }
}

// The four opcodes of FMA are one.
uint32_t Opcode(uint32_t w) { return (w & 0x73) == 0x43 ? 0x43 : w & 127; }

}  // namespace

bool OfVectors(uint32_t w) {
  const uint32_t opcode = w & 127, function = w >> 12 & 7, csr = w >> 20;
  if (opcode == 0x57) return true;
  if (opcode == 0x07 || opcode == 0x27) return function == 0 || function > 4;
  // vstart, vxsat, vxrm, vcsr; vl, vtype, vlenb
  return opcode == 0x73 && (function & 3) != 0 && ((csr >= 8 && csr <= 10) || csr == 15 || (csr >= 0xc20 && csr <= 0xc22));
}

bool Reserved(uint32_t w) {
  if ((w & 3) != 3) return ReservedShort(w);
  if (!has_vectors && OfVectors(w)) return true;
  const uint32_t funct7 = w >> 25, function = 1u << (w >> 12 & 7);
  const uint32_t rs2 = 1u << (w >> 20 & 31), rs1 = 1u << (w >> 15 & 31);
  // These have no registers; SFENCE.VMA has no rd.
  if ((w & 0x707f) == 0x73 && ((w >> 7 & 31) != 0 || (funct7 != 9 && (w >> 15 & 31) != 0))) return true;
  if ((w & 127) == 0x57 && (w >> 12 & 7) != 7) {
    const char there = kVector[w >> 12 & 7][w >> 26];
    if (there != '*') return there == '-';
  }
  for (const Defined& d : kDefined)
    if (d.opcode == Opcode(w) && (funct7 & d.mask) == d.funct7 && d.functions & function && d.rs2 & rs2 &&
        d.rs1 & rs1)
      return false;
  return true;
}

const std::vector<ReservedKind>& ReservedKinds() {
  static const std::vector<ReservedKind> kinds = [] {
    std::vector<ReservedKind> found;
    auto add = [&](uint32_t opcode, uint32_t function, uint32_t kind, uint32_t open, int shift, uint32_t count) {
      char name[80];
      std::snprintf(name, sizeof name, "reserved encoding, opcode %02x, function %u", opcode, function);
      for (uint32_t rest = 0; rest < count; rest++)
        if (Reserved(kind | rest << shift)) return found.push_back({name, kind, open});
    };
    for (uint32_t function = 0; function < 8; function++) {
      for (uint32_t opcode = 0; opcode < 3; opcode++)
        add(opcode, function, function << 13 | opcode, 0x1ffc, 2, 1 << 11);
      for (uint32_t opcode = 3; opcode < 128; opcode += 4)
        if ((opcode & 31) != 31)  // that is longer than 32 bits
          add(opcode, function, function << 12 | opcode, ~0x707fu, 20, 1 << 12);
    }
    auto near = [&](const std::string& name, uint32_t bits, uint32_t open) {
      found.push_back({"reserved encoding, " + name, bits, open, true});
    };
    if (!has_vectors) return found;
    for (const ReservedKind& kind : kNear) near(kind.name, kind.bits, kind.open);
    for (const uint32_t registers : {1, 2, 4, 8})
      for (const uint32_t width : {5, 6, 7})  // 16, 32, 64 bits
        near("vs" + std::to_string(registers) + "r.v with width " + std::to_string(width),
             0x02800027 | (registers - 1) << 29 | width << 12, kRs1 | kVd);
    return found;
  }();
  return kinds;
}
