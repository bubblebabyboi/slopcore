// Random programs with every instruction, in every mode.
//
// A program is a row of pieces. Before each, M-mode draws what the piece runs
// under: the mode, address translation, page table entries, PMP entries,
// which traps go to S-mode, which interrupts are pending. The piece itself is
// a stream of random instructions from the tables below, and ends with an
// ECALL. Whatever traps on the way, the handlers in M and S skip it.
//
// Only what the ISA defines, or what the core and Spike decide the same way,
// so that both must do the same. docs/VERIFICATION.md lists what is left out.
#include <algorithm>
#include <set>
#include <sstream>

#include "programs.h"
#include "writer.h"

namespace {

using std::string;
using std::to_string;

// ---- the instructions --------------------------------------------------
// Operands, one letter each; everything else stands for itself:
//   d s    integer register written, read    D S  the same, of x8 to x15
//   e +    the same, but never x0            f F  FP register, of f8 to f15
//   ~      rounding mode, or nothing         J    a place a little further on
//   i      -2048 to 2047        z  -32 to 31, not 0       c  -32 to 31
//   6 5    0 to 63, 0 to 31     n  1 to 63                r  0 to 10
//   U u    immediates of LUI and C.LUI
//   y a    sp and the immediate of C.ADDI4SPN, C.ADDI16SP (taken back at once)
//   1 2 4 8  memory operand of that size
//   b h w x  the same for C.LBU, C.LHU, C.LW and C.LD    p q  with sp
//   W X    an address in a register, of 4 or 8 bytes
struct Form {
  const char *operands, *names;
};
const Form kInteger[] = {
    {"d, s, s",
     "add sub sll slt sltu xor srl sra or and addw subw sllw srlw sraw mul mulh mulhsu mulhu div divu rem remu "
     "mulw divw divuw remw remuw sh1add sh2add sh3add add.uw sh1add.uw sh2add.uw sh3add.uw andn orn xnor max maxu "
     "min minu rol ror rolw rorw bset bclr binv bext clmul clmulh clmulr pack packh packw xperm4 xperm8 aes64es "
     "aes64esm aes64ds aes64dsm aes64ks2 czero.eqz czero.nez"},
    {"d, s",
     "clz ctz cpop clzw ctzw cpopw rev8 orc.b brev8 sext.b sext.h zext.h aes64im sha256sig0 sha256sig1 sha256sum0 "
     "sha256sum1 sha512sig0 sha512sig1 sha512sum0 sha512sum1"},
    {"d, s, i", "addi slti sltiu xori ori andi addiw"},
    {"d, s, 6", "slli srli srai rori bseti bclri binvi bexti slli.uw"},
    {"d, s, 5", "slliw srliw sraiw roriw"},
    {"d, s, r", "aes64ks1i"},
    {"d, U", "lui auipc"},
    {"d, 1", "lb lbu"},
    {"d, 2", "lh lhu"},
    {"d, 4", "lw lwu"},
    {"d, 8", "ld"},
    {"s, 1", "sb"},
    {"s, 2", "sh"},
    {"s, 4", "sw"},
    {"s, 8", "sd"},
    {"s, s, J", "beq bne blt bge bltu bgeu"},
    {"d, J", "jal"},
};
const Form kCompressed[] = {
    {"D, S", "c.and c.or c.xor c.sub c.addw c.subw c.mul"},
    {"D", "c.zext.b c.sext.b c.zext.h c.sext.h c.zext.w c.not"},
    {"D, n", "c.srli c.srai"},
    {"D, c", "c.andi"},
    {"D, y", "c.addi4spn"},
    {"e, +", "c.mv c.add"},
    {"e, z", "c.addi"},
    {"e, c", "c.addiw c.li"},
    {"e, n", "c.slli"},
    {"e, u", "c.lui"},
    {"D, b", "c.lbu"},
    {"D, h", "c.lhu c.lh"},
    {"D, w", "c.lw"},
    {"D, x", "c.ld"},
    {"S, b", "c.sb"},
    {"S, h", "c.sh"},
    {"S, w", "c.sw"},
    {"S, x", "c.sd"},
    {"e, p", "c.lwsp"},
    {"e, q", "c.ldsp"},
    {"s, p", "c.swsp"},
    {"s, q", "c.sdsp"},
    {"F, x", "c.fld c.fsd"},
    {"f, q", "c.fldsp c.fsdsp"},
    {"S, J", "c.beqz c.bnez"},
    {"J", "c.j"},
    {"", "c.nop"},
    {"a", "c.addi16sp"},
};
const Form kFloat[] = {
    {"f, f, f~", "fadd.s fsub.s fmul.s fdiv.s fadd.d fsub.d fmul.d fdiv.d"},
    {"f, f, f, f~", "fmadd.s fmsub.s fnmsub.s fnmadd.s fmadd.d fmsub.d fnmsub.d fnmadd.d"},
    {"f, f~", "fsqrt.s fsqrt.d fcvt.s.d"},
    {"f, f", "fcvt.d.s"},
    {"f, f, f",
     "fsgnj.s fsgnjn.s fsgnjx.s fmin.s fmax.s fsgnj.d fsgnjn.d fsgnjx.d fmin.d fmax.d"},
    {"d, f, f", "feq.s flt.s fle.s feq.d flt.d fle.d"},
    {"d, f", "fclass.s fclass.d fmv.x.w fmv.x.d"},
    {"f, s", "fmv.w.x fmv.d.x fcvt.d.w fcvt.d.wu"},
    {"d, f~", "fcvt.w.s fcvt.wu.s fcvt.l.s fcvt.lu.s fcvt.w.d fcvt.wu.d fcvt.l.d fcvt.lu.d"},
    {"f, s~", "fcvt.s.w fcvt.s.wu fcvt.s.l fcvt.s.lu fcvt.d.l fcvt.d.lu"},
    {"f, 4", "flw fsw"},
    {"f, 8", "fld fsd"},
};
const Form kAtomic[] = {
    {"d, s, W",
     "amoadd.w amoswap.w amoxor.w amoand.w amoor.w amomin.w amomax.w amominu.w amomaxu.w "
     "amoadd.w.aq amoswap.w.aq amoxor.w.aq amoand.w.aq amoor.w.aq amomin.w.aq amomax.w.aq amominu.w.aq amomaxu.w.aq "
     "amoadd.w.rl amoswap.w.rl amoxor.w.rl amoand.w.rl amoor.w.rl amomin.w.rl amomax.w.rl amominu.w.rl amomaxu.w.rl "
     "amoadd.w.aqrl amoswap.w.aqrl amoxor.w.aqrl amoand.w.aqrl amoor.w.aqrl amomin.w.aqrl amomax.w.aqrl "
     "amominu.w.aqrl amomaxu.w.aqrl"},
    {"d, s, X",
     "amoadd.d amoswap.d amoxor.d amoand.d amoor.d amomin.d amomax.d amominu.d amomaxu.d "
     "amoadd.d.aq amoswap.d.aq amoxor.d.aq amoand.d.aq amoor.d.aq amomin.d.aq amomax.d.aq amominu.d.aq amomaxu.d.aq "
     "amoadd.d.rl amoswap.d.rl amoxor.d.rl amoand.d.rl amoor.d.rl amomin.d.rl amomax.d.rl amominu.d.rl amomaxu.d.rl "
     "amoadd.d.aqrl amoswap.d.aqrl amoxor.d.aqrl amoand.d.aqrl amoor.d.aqrl amomin.d.aqrl amomax.d.aqrl "
     "amominu.d.aqrl amomaxu.d.aqrl"},
};
// Written by hand further down, or a part of every program.
const char kOthers[] =
    "lr.w lr.w.aq lr.w.rl lr.w.aqrl lr.d lr.d.aq lr.d.rl lr.d.aqrl "
    "sc.w sc.w.aq sc.w.rl sc.w.aqrl sc.d sc.d.aq sc.d.rl sc.d.aqrl "
    "csrrw csrrs csrrc csrrwi csrrsi csrrci fence fence.tso fence.i sfence.vma mret sret wfi jalr c.jr c.jalr "
    "vsetvli vsetivli vsetvl";

// Vector instructions. Register groups by the size of their elements:
//   v  as in vtype     w  twice     h q e  a half, a quarter, an eighth
//   g  as v: numbers of elements        G  the same, 16 bits each
//   m  a mask      0  the mask v0       t  one register, one element
//   T  the same, twice as wide          1 2 4 8  so many registers
//   d s f F  scalar registers, i 5 immediates, k  a small number in a register
//   ?  under a mask or not              !  vd may not overlap a source
// Memory: U unit stride, Z with a stride, I J K L with indices of 8 to 64
// bits; the name says the size of the elements. E, S, X: the same operand,
// but as a store may use it.
struct VectorForm {
  int lowest, highest;  // SEW it works with: 0 is 8 bits, 3 is 64
  const char *operands, *names;
};
const VectorForm kVector[] = {
    {0, 3, "v, v, v?",
     "vadd.vv vsub.vv vand.vv vor.vv vxor.vv vsll.vv vsrl.vv vsra.vv vminu.vv vmin.vv vmaxu.vv vmax.vv vmul.vv "
     "vmulh.vv vmulhu.vv vmulhsu.vv vdivu.vv vdiv.vv vremu.vv vrem.vv vsaddu.vv vsadd.vv vssubu.vv vssub.vv "
     "vaaddu.vv vaadd.vv vasubu.vv vasub.vv vsmul.vv vssrl.vv vssra.vv vmacc.vv vnmsac.vv vmadd.vv vnmsub.vv"},
    {0, 3, "v, v, s?",
     "vadd.vx vsub.vx vrsub.vx vand.vx vor.vx vxor.vx vsll.vx vsrl.vx vsra.vx vminu.vx vmin.vx vmaxu.vx vmax.vx "
     "vmul.vx vmulh.vx vmulhu.vx vmulhsu.vx vdivu.vx vdiv.vx vremu.vx vrem.vx vsaddu.vx vsadd.vx vssubu.vx vssub.vx "
     "vaaddu.vx vaadd.vx vasubu.vx vasub.vx vsmul.vx vssrl.vx vssra.vx vslide1down.vx"},
    {0, 3, "v, v, i?", "vadd.vi vrsub.vi vand.vi vor.vi vxor.vi vsaddu.vi vsadd.vi"},
    {0, 3, "v, v, 5?", "vsll.vi vsrl.vi vsra.vi vssrl.vi vssra.vi vslidedown.vi"},
    {0, 3, "v, s, v?", "vmacc.vx vnmsac.vx vmadd.vx vnmsub.vx"},
    {0, 3, "v, v, v, 0", "vadc.vvm vsbc.vvm vmerge.vvm"},
    {0, 3, "v, v, s, 0", "vadc.vxm vsbc.vxm vmerge.vxm"},
    {0, 3, "v, v, i, 0", "vadc.vim vmerge.vim"},
    {0, 3, "m, v, v, 0", "vmadc.vvm vmsbc.vvm"},
    {0, 3, "m, v, s, 0", "vmadc.vxm vmsbc.vxm"},
    {0, 3, "m, v, i, 0", "vmadc.vim"},
    {0, 3, "m, v, v", "vmadc.vv vmsbc.vv"},
    {0, 3, "m, v, s", "vmadc.vx vmsbc.vx"},
    {0, 3, "m, v, i", "vmadc.vi"},
    {0, 3, "v, v", "vmv.v.v"},
    {0, 3, "v, s", "vmv.v.x"},
    {0, 3, "v, i", "vmv.v.i"},
    {0, 3, "m, v, v?", "vmseq.vv vmsne.vv vmsltu.vv vmslt.vv vmsleu.vv vmsle.vv"},
    {0, 3, "m, v, s?", "vmseq.vx vmsne.vx vmsltu.vx vmslt.vx vmsleu.vx vmsle.vx vmsgtu.vx vmsgt.vx"},
    {0, 3, "m, v, i?", "vmseq.vi vmsne.vi vmsleu.vi vmsle.vi vmsgtu.vi vmsgt.vi"},
    {1, 3, "v, h?", "vzext.vf2 vsext.vf2"},
    {2, 3, "v, q?", "vzext.vf4 vsext.vf4"},
    {3, 3, "v, e?", "vzext.vf8 vsext.vf8"},
    {0, 2, "w, v, v?",
     "vwaddu.vv vwadd.vv vwsubu.vv vwsub.vv vwmul.vv vwmulu.vv vwmulsu.vv vwmaccu.vv vwmacc.vv vwmaccsu.vv"},
    {0, 2, "w, v, s?", "vwaddu.vx vwadd.vx vwsubu.vx vwsub.vx vwmul.vx vwmulu.vx vwmulsu.vx"},
    {0, 2, "w, s, v?", "vwmaccu.vx vwmacc.vx vwmaccsu.vx vwmaccus.vx"},
    {0, 2, "w, w, v?", "vwaddu.wv vwadd.wv vwsubu.wv vwsub.wv"},
    {0, 2, "w, w, s?", "vwaddu.wx vwadd.wx vwsubu.wx vwsub.wx"},
    {0, 2, "v, w, v?", "vnsrl.wv vnsra.wv vnclipu.wv vnclip.wv"},
    {0, 2, "v, w, s?", "vnsrl.wx vnsra.wx vnclipu.wx vnclip.wx"},
    {0, 2, "v, w, 5?", "vnsrl.wi vnsra.wi vnclipu.wi vnclip.wi"},
    {0, 3, "m, m, m", "vmand.mm vmnand.mm vmandn.mm vmxor.mm vmor.mm vmnor.mm vmorn.mm vmxnor.mm"},
    {0, 3, "d, m?", "vcpop.m vfirst.m"},
    {0, 3, "!m, m?", "vmsbf.m vmsif.m vmsof.m"},
    {0, 3, "!v, m?", "viota.m"},
    {0, 3, "v?", "vid.v"},
    {0, 3, "!v, v, k?", "vslideup.vx vrgather.vx"},
    {0, 3, "!v, v, s?", "vslide1up.vx"},
    {0, 3, "v, v, k?", "vslidedown.vx"},
    {0, 3, "!v, v, 5?", "vslideup.vi vrgather.vi"},
    {0, 3, "!v, v, g?", "vrgather.vv"},
    {0, 3, "!v, v, G?", "vrgatherei16.vv"},
    {0, 3, "!v, v, m", "vcompress.vm"},
    {0, 3, "d, t", "vmv.x.s"},
    {0, 3, "t, s", "vmv.s.x"},
    {0, 3, "1, 1", "vmv1r.v"},
    {0, 3, "2, 2", "vmv2r.v"},
    {0, 3, "4, 4", "vmv4r.v"},
    {0, 3, "8, 8", "vmv8r.v"},
    {0, 3, "t, v, t?",
     "vredsum.vs vredmaxu.vs vredmax.vs vredminu.vs vredmin.vs vredand.vs vredor.vs vredxor.vs"},
    {0, 2, "T, v, T?", "vwredsumu.vs vwredsum.vs"},
    // Floating point: 32 and 64 bits; whole numbers next to it also 16.
    {2, 3, "v, v, v?",
     "vfadd.vv vfsub.vv vfmul.vv vfdiv.vv vfmin.vv vfmax.vv vfsgnj.vv vfsgnjn.vv vfsgnjx.vv vfmacc.vv vfnmacc.vv "
     "vfmsac.vv vfnmsac.vv vfmadd.vv vfnmadd.vv vfmsub.vv vfnmsub.vv"},
    {2, 3, "v, v, f?",
     "vfadd.vf vfsub.vf vfrsub.vf vfmul.vf vfdiv.vf vfrdiv.vf vfmin.vf vfmax.vf vfsgnj.vf vfsgnjn.vf vfsgnjx.vf "
     "vfslide1down.vf"},
    {2, 3, "v, f, v?",
     "vfmacc.vf vfnmacc.vf vfmsac.vf vfnmsac.vf vfmadd.vf vfnmadd.vf vfmsub.vf vfnmsub.vf"},
    {2, 3, "v, v?",
     "vfsqrt.v vfrsqrt7.v vfrec7.v vfclass.v vfcvt.xu.f.v vfcvt.x.f.v vfcvt.rtz.xu.f.v vfcvt.rtz.x.f.v "
     "vfcvt.f.xu.v vfcvt.f.x.v"},
    {2, 3, "m, v, v?", "vmfeq.vv vmfne.vv vmflt.vv vmfle.vv"},
    {2, 3, "m, v, f?", "vmfeq.vf vmfne.vf vmflt.vf vmfle.vf vmfgt.vf vmfge.vf"},
    {2, 3, "v, v, f, 0", "vfmerge.vfm"},
    {2, 3, "v, f", "vfmv.v.f"},
    {2, 3, "f, t", "vfmv.f.s"},
    {2, 3, "t, f", "vfmv.s.f"},
    {2, 3, "!v, v, f?", "vfslide1up.vf"},
    {2, 3, "t, v, t?", "vfredosum.vs vfredmax.vs vfredmin.vs"},
    {2, 2, "T, v, T?", "vfwredosum.vs"},
    {2, 2, "w, v, v?", "vfwadd.vv vfwsub.vv vfwmul.vv vfwmacc.vv vfwnmacc.vv vfwmsac.vv vfwnmsac.vv"},
    {2, 2, "w, v, f?", "vfwadd.vf vfwsub.vf vfwmul.vf"},
    {2, 2, "w, f, v?", "vfwmacc.vf vfwnmacc.vf vfwmsac.vf vfwnmsac.vf"},
    {2, 2, "w, w, v?", "vfwadd.wv vfwsub.wv"},
    {2, 2, "w, w, f?", "vfwadd.wf vfwsub.wf"},
    {2, 2, "w, v?", "vfwcvt.xu.f.v vfwcvt.x.f.v vfwcvt.rtz.xu.f.v vfwcvt.rtz.x.f.v vfwcvt.f.f.v"},
    {1, 2, "w, v?", "vfwcvt.f.xu.v vfwcvt.f.x.v"},
    {2, 2, "v, w?", "vfncvt.f.xu.w vfncvt.f.x.w vfncvt.f.f.w vfncvt.rod.f.f.w"},
    {1, 2, "v, w?", "vfncvt.xu.f.w vfncvt.x.f.w vfncvt.rtz.xu.f.w vfncvt.rtz.x.f.w"},
    // Memory. The rest is in VectorMemory().
    {0, 3, "m, U", "vlm.v vsm.v"},
};

Words Split(const string& text) {
  std::istringstream in(text);
  Words words;
  for (string word; in >> word;) words.push_back(word);
  return words;
}

struct Instruction {
  string name, operands;
  int sew = -1;           // vector: the one to use it with
  int eew = 0, nf = 1;    // vector memory: size of the elements, fields
};

// Loads and stores of 1 to 8 fields, all sizes, all ways to address memory.
std::vector<Instruction> VectorMemory() {
  std::vector<Instruction> all;
  for (int eew = 0; eew < 4; eew++) {
    const string bits = to_string(8 << eew);
    for (int nf = 1; nf <= 8; nf++) {
      const string seg = nf > 1 ? "seg" + to_string(nf) : "", e = seg.empty() ? bits : seg + "e" + bits;
      auto add = [&](const string& name, const string& operands) { all.push_back({name, operands, -1, eew, nf}); };
      add("vl" + (nf > 1 ? e : "e" + e) + ".v", "v, U?");
      add("vl" + (nf > 1 ? e : "e" + e) + "ff.v", "v, U?");
      add("vs" + (nf > 1 ? e : "e" + e) + ".v", "v, U?");
      add("vls" + (nf > 1 ? e : "e" + e) + ".v", "v, Z?");
      add("vss" + (nf > 1 ? e : "e" + e) + ".v", "v, E?");
      // Here the name says the size of the indices, and SEW that of the data.
      const string index = seg + "ei" + bits + ".v", with(1, "IJKL"[eew]);
      add("vlux" + index, "v, " + with + "?");
      add("vlox" + index, "v, " + with + "?");
      add("vsux" + index, "s, " + with + "?");  // s: all elements the same
      add("vsox" + index, "v, " + with + "?");
      if (nf == 1 || nf == 2 || nf == 4 || nf == 8)
        add("vl" + to_string(nf) + "re" + bits + ".v", to_string(nf) + ", U");
    }
  }
  for (int nf : {1, 2, 4, 8}) all.push_back({"vs" + to_string(nf) + "r.v", to_string(nf) + ", U", -1, 0, 1});
  return all;
}

// A row of instructions that is gone through from start to end, so that none
// is forgotten.
struct Deck {
  std::vector<Instruction> cards;
  size_t next = 0;

  template <size_t kN>
  explicit Deck(const Form (&forms)[kN]) {
    for (const Form& form : forms)
      for (const string& name : Split(form.names)) cards.push_back({name, form.operands});
  }
  Deck() = default;
  const Instruction& draw() { return cards[next++ % cards.size()]; }
};

// ---- the machine around them -------------------------------------------
// Memory that no program contains; M-mode fills it.
constexpr uint64_t kTables = 0x80400000;                 // root page table, 4 KiB
constexpr uint64_t kPmpArea = kTables + 0x8000;          // the rest: PMP entries lie here
constexpr uint64_t kLevel1 = kPmpArea, kLevel0 = kPmpArea + 0x1000;
constexpr uint64_t kBacking = kPmpArea + 0x2000;         // four pages of data, two of code
constexpr int kPmpBytes = 0x8000;
constexpr uint64_t kNapotPages = 0x80500000;             // 64 KiB
constexpr uint64_t kBigPage = 0x80600000;                // 2 MiB
// Where the program sees them: pages of 4 KiB (or 64 KiB) and one of 2 MiB.
// In both the first six pages are data, and the next ones code that returns
// at once. It sees itself where it is, in S-mode, and 1 GiB lower in U-mode.
constexpr uint64_t kSmall = 0xC0000000, kBig = 0xC0200000;
constexpr int kDataPages = 6;
constexpr uint64_t kUserOffset = 0x40000000;

enum : uint64_t { kV = 1, kR = 2, kW = 4, kX = 8, kU = 16, kG = 32, kA = 64, kD = 128 };
uint64_t Pte(uint64_t address, uint64_t flags) { return address >> 12 << 10 | flags; }

// CSRs, and the bits of them that a program may change at any time.
struct Csr {
  const char* name;
  int mode;         // lowest that may use it
  uint64_t bits;
  char how;         // s: only set and clear, w: only write, a: any
};
const Csr kCsrs[] = {
    {"fflags", 0, 31, 'a'},
    {"frm", 0, 7, 'w'},
    {"fcsr", 0, 255, 'w'},
    {"vxsat", 0, 1, 'a'},
    {"vxrm", 0, 3, 'a'},
    {"vcsr", 0, 7, 'a'},
    {"vstart", 0, 0, 'a'},
    {"vl", 0, 0, 'a'},
    {"vtype", 0, 0, 'a'},
    {"vlenb", 0, 0, 'a'},
    {"sstatus", 1, 0xc0122, 's'},
    {"sie", 1, 0x222, 'a'},
    {"stvec", 1, 0, 'a'},
    {"scounteren", 1, 0, 'a'},
    {"senvcfg", 1, 1, 'a'},
    {"sscratch", 1, ~UINT64_C(0), 'a'},
    {"sepc", 1, ~UINT64_C(0), 'a'},
    {"scause", 1, UINT64_C(1) << 63 | 15, 'a'},
    {"stval", 1, ~UINT64_C(0), 'a'},
    {"sip", 1, 2, 'a'},
    {"satp", 1, 0, 'a'},
    {"mstatus", 3, 0x7c01aa, 's'},
    {"misa", 3, 0, 'a'},
    {"medeleg", 3, 0xb15c, 'a'},
    {"mideleg", 3, 0x222, 'a'},
    {"mie", 3, 0x222, 'a'},
    {"mtvec", 3, 0, 'a'},
    {"mcounteren", 3, 0, 'a'},
    {"menvcfg", 3, 0, 'a'},
    {"mscratch", 3, ~UINT64_C(0), 'a'},
    {"mepc", 3, ~UINT64_C(0), 'a'},
    {"mcause", 3, UINT64_C(1) << 63 | 15, 'a'},
    {"mtval", 3, ~UINT64_C(0), 'a'},
    {"mip", 3, 0x222, 'a'},
    {"pmpcfg0", 3, 0, 'a'},
    {"pmpaddr0", 3, 0, 'a'},
    {"mhartid", 3, 0, 'a'},
};
const Words kModes = {"rne", "rtz", "rdn", "rup", "rmm"};

string At(int offset, const string& base) { return to_string(offset) + "(" + base + ")"; }
string X(int n) { return "x" + to_string(n); }
string L(int label) { return "L" + to_string(label); }

struct Generator : Writer {
  // Registers. The handlers have two each. m1 is also the sign that a piece
  // is over. base (x8 to x15) and sp point into the data.
  string m0, m1, s0, s1, base;
  std::vector<int> pool;  // all others
  Deck integer{kInteger}, compressed{kCompressed}, floating{kFloat}, atomic{kAtomic}, vector;
  std::vector<ReservedKind> reserved = ReservedKinds();
  size_t next_reserved = 0;

  // This piece:
  int mode = 3;             // U, S, M: 0, 1, 3
  bool translated = false;  // loads and stores go through page tables
  uint64_t protected_at = kBacking;  // where a PMP entry begins or ends
  uint64_t behind[kDataPages] = {};  // memory of the pages at kSmall
  bool one_group = false;   // these pages are one of 64 KiB
  bool rvc = true;
  bool vector_fp = true;    // may use vector FP instructions
  bool vector_on = true;    // none of them traps
  int weights[8] = {};
  // vtype. frozen: it must stay, because a branch may jump over the change.
  int sew = 0, lmul = 0, frozen = 0;
  string agnostic = "ta, ma";

  // ---- registers and numbers ----
  int pick() { return pool[size_t(from(0, int(pool.size())))]; }
  string reg() { return X(pick()); }
  string low() {  // of x8 to x15
    int r;
    do r = pick(); while (r < 8 || r > 15);
    return X(r);
  }
  // Taken: nothing else writes it until it is given back. Not x1, which the
  // calls of test pages write.
  int take() {
    int r;
    do r = pick(); while (r == 1);
    pool.erase(std::find(pool.begin(), pool.end(), r));
    return r;
  }
  void li(const string& rd, uint64_t value) { put({"li", rd, to_string(int64_t(value))}); }

  // Most results are small numbers or NaN, and soon all registers hold such.
  // So new numbers come from both ends of the data, which scalar stores leave
  // alone, and the instructions behind like to read them.
  int fresh = 0, fresh_f = 0;
  void refresh() { put({"ld", X(fresh = pick()), At(8 * from(128, 256), base)}); }
  void refresh_f() {
    const string f = "f" + to_string(fresh_f = from(0, 32));
    if (chance(85)) {
      put({one({"fld", "flw"}), f, At(8 * from(-256, -128), base)});
    } else {
      const string size = one({"s", "d"});
      put({size == "s" ? "fmv.w.x" : "fmv.d.x", f, "x0"});
      if (chance(30)) put({"fdiv." + size, "f" + number(0, 32), "f" + number(0, 32), f});
    }
  }
  string source() { return X(chance(50) ? fresh : from(0, 32)); }
  // Where a result goes. Now and then to x0, which must stay 0 for the
  // instructions behind, too: step() adds some that read it.
  bool dropped = false;
  string result(int percent = 5) {
    const bool zero = chance(percent);
    dropped |= zero;
    return zero ? "x0" : reg();
  }
  string source_f() { return "f" + to_string(chance(50) ? fresh_f : from(0, 32)); }

  // A division whose quotient does not fit (the lowest number by -1), or by 0.
  // The upper halves mean nothing to the ones of 32 bits.
  void divide() {
    const string name = one({"div", "divu", "rem", "remu"}), a = reg(), b = reg();
    const bool half = chance(50);
    const uint64_t upper = half ? random() << 32 : 0;
    li(a, half ? upper | UINT64_C(1) << 31 : UINT64_C(1) << 63);
    li(b, upper | (chance(30) ? 0 : half ? UINT64_C(0xffffffff) : ~UINT64_C(0)));
    put({name + (half ? "w" : ""), reg(), a, b});
  }
  // A result that lies half way between two numbers, which it hardly ever does
  // with random ones.
  void tie() {
    const bool wide = chance(50);
    const string size = wide ? "d" : "s", mode = one(kModes), r = reg();
    const int digits = wide ? 52 : 23, exponent = from(0, 20);
    const uint64_t fraction = random() >> (64 - digits);
    auto value = [&](int e, uint64_t f) {
      const string rd = "f" + number(0, 32);
      li(r, uint64_t((wide ? 1023 : 127) + e) << digits | f);
      put({wide ? "fmv.d.x" : "fmv.w.x", rd, r});
      return rd;
    };
    // All of the fraction from this bit on: 1, then zeros.
    auto cut = [&](int bit) { return (fraction >> bit | 1) << bit; };
    const int kind = from(0, wide ? 3 : 2);
    if (kind == 0) {
      const string a = value(exponent, fraction), b = value(exponent - digits - 1, 0);
      put({one({"fadd.", "fsub."}) + size, "f" + number(0, 32), a, b, mode});
    } else if (kind == 1) {
      const string a = value(exponent, cut(digits - exponent - 1));
      put({one({"fcvt.w.", "fcvt.wu.", "fcvt.l.", "fcvt.lu."}) + size, reg(), a, mode});
    } else {
      put({"fcvt.s.d", "f" + number(0, 32), value(exponent, cut(28)), mode});
    }
  }

  // An address in the test pages, or in the memory behind them where nothing
  // is translated. far: up to a page around it is used too.
  uint64_t page_address(int size, bool far = false) {
    uint64_t offset = uint64_t(from(0, 4096 / size) * size);
    if (chance(25)) {  // where a PMP entry begins or ends
      const uint64_t place = protected_at & ~uint64_t(size - 1);
      offset = place & 0xfff;
      if (!far && !translated) return place;
      const int start = from(0, kDataPages);
      for (int i = start; !far && i < start + kDataPages; i++)
        if (behind[i % kDataPages] == place - offset) return kSmall + uint64_t(i % kDataPages) * 4096 + offset;
    }
    if (far && chance(50)) offset = 4096 - uint64_t(8 * from(1, 24));
    if (!translated) return kBacking + uint64_t(far ? from(1, 3) : from(0, 4)) * 4096 + offset;
    if (chance(4)) return (chance(50) ? UINT64_C(1) << 38 : uint64_t(0)) + offset;  // not mapped at all
    const uint64_t page = chance(25) ? kBig : kSmall;
    return page + uint64_t(from(0, kDataPages - far)) * 4096 + offset;
  }
  // "offset(register)", now and then misaligned.
  string memory(int size) {
    if (chance(weights[7])) {
      const string r = reg();
      li(r, page_address(size));
      return At(0, r);
    }
    int offset = from(-1024 / size, 1024 / size) * size;
    // Without vectors, whose elements are misaligned now and then, more often.
    if (size > 1 && chance(has_vectors ? 6 : 15)) offset += from(1, size);
    if (chance(60)) return At(offset, base);
    const string r = reg();
    const int part = from(-64, 64);
    put({"addi", r, base, to_string(offset - part)});
    return At(part, r);
  }

  // ---- operands ----
  // Writes one instruction. What it needs before goes before it, and behind
  // a jump go some instructions that it may skip.
  void emit(const Instruction& e) {
    string text;
    int target = 0, moved = 0;
    for (const char c : e.operands) {
      switch (c) {
        case 'd': text += result(e.operands.find_first_of("1248WX") != string::npos ? 20 : 5); break;
        case 'e': text += reg(); break;
        case 's': text += source(); break;
        case '+': text += X(from(1, 32)); break;
        case 'D': text += low(); break;
        case 'S': text += X(from(8, 16)); break;
        case 'f': text += source_f(); break;
        case 'F': text += "f" + number(8, 16); break;
        case '~': if (chance(50)) text += ", " + one(kModes); break;
        case 'J': text += L(target = label()); break;
        case 'i': text += number(-2048, 2048); break;
        case 'c': text += number(-32, 32); break;
        case 'z': { const int n = from(-32, 31); text += to_string(n < 0 ? n : n + 1); break; }
        case '6': text += number(0, 64); break;
        case '5': text += number(0, 32); break;
        case 'n': text += number(1, 64); break;
        case 'r': text += number(0, 11); break;
        case 'U': text += number(0, 1 << 20); break;
        case 'u': { const int n = from(1, 63); text += to_string(n < 32 ? n : n - 63 + 0xfffff); break; }
        case 'y': text += "sp, " + to_string(4 * from(1, 256)); break;
        case 'a': text += "sp, " + to_string(moved = 16 * from(1, 32)); break;
        case '1': case '2': case '4': case '8': text += memory(c - '0'); break;
        case 'b': text += At(from(0, 4), base); break;
        case 'h': text += At(2 * from(0, 2), base); break;
        case 'w': text += At(4 * from(0, 32), base); break;
        case 'x': text += At(8 * from(0, 32), base); break;
        case 'p': text += At(4 * from(0, 64), "sp"); break;
        case 'q': text += At(8 * from(0, 64), "sp"); break;
        case 'W': case 'X': {
          const int size = c == 'W' ? 4 : 8;
          const string r = reg();
          if (chance(weights[7])) li(r, page_address(size));
          else put({"addi", r, base, to_string(from(-1024 / size, 1024 / size) * size)});
          text += "(" + r + ")";
          break;
        }
        default: text += c;
      }
    }
    out += "\t" + e.name + " " + text + "\n";
    if (moved != 0) put({e.name, "sp", to_string(-moved)});
    if (target == 0) return;
    for (int n = from(0, 4); n > 0; n--) plain();
    place(target);
  }
  // Several accesses of one test page in a row. What the first ones leave in
  // the TLB and in the page table decides about the next.
  void visit() {
    const int r = take();
    li(X(r), page_address(256));
    for (int n = from(2, 6); n > 0; n--) {
      const int offset = chance(40) ? int(protected_at & 0xf8) : 8 * from(0, 32);
      put({one({"ld", "lwu", "lb", "sd", "sw", "sh"}), reg(), At(offset, X(r))});
    }
    pool.push_back(r);
  }
  // One or two short instructions that may stand anywhere.
  void plain() {
    static const Words kSome = {"add", "xor", "sub", "sltu", "mulw", "rol", "max", "sh2add", "divu"};
    const string rd = reg(), a = X(from(0, 32));
    if (rvc && chance(30)) put({one({"c.addi", "c.li", "c.addiw"}), rd, number(1, 32)});
    else if (chance(20)) put({one({"ld", "lwu"}), rd, At(8 * from(-32, 32), base)});
    else put({one(kSome), rd, a, X(from(0, 32))});
  }

  // ---- vector ----
  bool legal(const Instruction& e, int sew, int lmul) const {
    auto group = [&](int size, int fields = 1) {  // log2 of the element's bytes
      const int emul = lmul + size - sew;
      return size >= 0 && size <= 3 && emul >= -3 && emul <= 3 && (fields << std::max(emul, 0)) <= 8;
    };
    if (lmul < sew - 3) return false;  // the core allows it, Spike does not
    const bool memory = e.operands.find_first_of("UZEIJKL") != string::npos;
    const bool indexed = e.operands.find_first_of("IJKL") != string::npos;
    if (indexed && !group(e.eew)) return false;
    for (const char c : e.operands) {
      if (c == 'w' && !group(sew + 1)) return false;
      if ((c == 'h' && !group(sew - 1)) || (c == 'q' && !group(sew - 2)) || (c == 'e' && !group(sew - 3))) return false;
      if (c == 'G' && !group(1)) return false;
      if (memory && c == 'v' && !group(indexed ? sew : e.eew, e.nf)) return false;
      if (memory && c == 's' && !group(sew, e.nf)) return false;
    }
    return true;
  }
  static string Vtype(int sew, int lmul) {
    return "e" + to_string(8 << sew) + ", " + (lmul < 0 ? "mf" : "m") + to_string(1 << std::abs(lmul));
  }
  int vlmax() const { return lmul < 0 ? (64 >> sew) >> -lmul : (64 >> sew) << lmul; }

  // Changes vtype to one that e works with, and vl.
  void set_vtype(const Instruction& e) {
    sew = e.sew;
    do lmul = from(-3, 4); while (!legal(e, sew, lmul));
    agnostic = one({"ta", "tu"}) + string(", ");
    agnostic += one({"ma", "mu"});
    const string vtype = Vtype(sew, lmul) + ", " + agnostic, rd = X(chance(50) ? 0 : pick());
    const int kind = from(0, 10);
    if (kind < 1) {
      put({"vsetivli", rd, number(0, 32), vtype});
    } else if (kind < 3) {
      put({"vsetvli", reg(), "x0", vtype});  // as many as possible
    } else if (kind < 4) {
      put({"vsetvli", rd, X(pick()), vtype});  // any number
    } else {
      const string count = reg(), type = reg();
      const int most = vlmax();
      li(count, uint64_t(chance(70) ? from(0, most + 1) : from(std::max(0, most - 2), most + 2)));
      if (chance(70) || type == count) {
        put({"vsetvli", rd, count, vtype});
      } else {
        li(type, uint64_t((lmul & 7) | sew << 3 | (agnostic[1] == 'a') << 6 | (agnostic[5] == 'a') << 7));
        put({"vsetvl", rd, count, type});
      }
    }
  }

  // Register groups of the instruction being written.
  struct Group {
    char kind;
    int first, size;
  };
  // A place for a group that goes together with the others: groups of
  // different kinds do not overlap, and only masks use v0 under a mask.
  int place_group(std::vector<Group>* groups, char kind, int emul, int fields, bool masked, bool apart) {
    const int align = 1 << std::max(emul, 0), size = align * fields;
    for (;;) {
      const int first = from(0, 32 / align) * align;
      if (first + size > 32) continue;
      if (masked && first == 0 && (kind != 'm' || apart)) continue;
      bool fits = true;
      for (const Group& g : *groups)
        fits &= (g.kind == kind && !(apart && &g == &groups->front())) || first >= g.first + g.size ||
                g.first >= first + size;
      if (!fits) continue;
      groups->push_back({kind, first, size});
      return first;
    }
  }
  // Limits the elements of a group to small numbers: for a moment vtype gets
  // other elements, but the same vl.
  void limit(int first, int size, uint64_t mask) {
    const string r = reg(), v = "v" + to_string(first);
    li(r, mask);
    if (size != sew) put({"vsetvli", "x0", "x0", Vtype(size, lmul + size - sew), agnostic});
    put({"vand.vx", v, v, r});
    if (size != sew) put({"vsetvli", "x0", "x0", Vtype(sew, lmul), agnostic});
  }
  // The trace does not show what a vector store writes. The test pages of
  // 4 KiB are read back at the end, of the big ones only those listed here.
  std::set<uint64_t> written;
  void stored(uint64_t place) {
    const bool big = place >= kBig;
    if (place < kSmall || place >> 38 || (!big && !one_group)) return;
    const uint64_t offset = place - (big ? kBig : kSmall), page = offset / 4096;
    for (uint64_t p = page == 0 ? 0 : page - 1; p < std::min<uint64_t>(page + 2, kDataPages); p++)
      written.insert((big ? kBigPage : kNapotPages) + p * 4096);
  }
  void emit_vector(const Instruction& e) {
    string text;
    std::vector<Group> groups;
    const bool may = e.operands.back() == '?', must = e.operands.back() == '0', masked = must || (may && chance(50));
    const bool apart = e.operands[0] == '!';
    auto v = [&](char kind, int emul, int fields = 1) {
      return place_group(&groups, kind, emul, fields, masked, apart);
    };
    auto name = [](int first) { return "v" + to_string(first); };
    const bool indexed = e.operands.find_first_of("IJKL") != string::npos;
    const bool memory = indexed || e.operands.find_first_of("UZE") != string::npos;
    const int data = memory && !indexed ? e.eew : sew;  // log2 of the element's bytes
    // An address in the data, or in the test pages. A fault in the middle of
    // a segment or of a whole register may leave different elements behind.
    auto address = [&](bool whole) {
      const string r = reg();
      if (!whole && e.nf == 1 && chance(weights[7] * 2)) {
        const uint64_t place = page_address(8, true);
        li(r, place);
        if (e.name[1] == 's') stored(place);
      } else {
        const bool misaligned = !whole && data > 0 && chance(3);
        put({"addi", r, base, to_string(from(-128, 128) * 8 + misaligned)});
      }
      return r;
    };
    for (const char c : e.operands) {
      switch (c) {
        case 'v': text += name(v('v', memory ? lmul + data - sew : lmul, e.nf)); break;
        case 'w': text += name(v('w', lmul + 1)); break;
        case 'h': text += name(v('h', lmul - 1)); break;
        case 'q': text += name(v('q', lmul - 2)); break;
        case 'e': text += name(v('e', lmul - 3)); break;
        case 'm': text += name(v('m', 0)); break;
        case 't': text += name(v('t', 0)); break;
        case 'T': text += name(v('T', 0)); break;
        case '1': text += name(v(c, 0)); break;
        case '2': text += name(v(c, 1)); break;
        case '4': text += name(v(c, 2)); break;
        case '8': text += name(v(c, 3)); break;
        case 'g': {  // half of them in the group
          const int first = v('g', lmul);
          if (chance(50)) limit(first, sew, 127);
          text += name(first);
          break;
        }
        case 'G': {
          const int first = v('G', lmul + 1 - sew);
          if (chance(50)) limit(first, 1, 127);
          text += name(first);
          break;
        }
        case 's': {
          if (!memory) { text += source(); break; }
          // An unordered store, which may write a place twice: always the same.
          const int first = v('v', lmul, e.nf);
          const string r = reg();
          for (int i = 0; i < e.nf; i++) put({"vmv.v.x", name(first + (i << std::max(lmul, 0))), r});
          text += name(first);
          break;
        }
        case 'd': text += result(); break;
        case 'f': text += source_f(); break;
        case 'i': text += number(-16, 16); break;
        case '5': text += number(0, 32); break;
        case 'k': {
          const string r = reg();
          if (chance(80)) li(r, uint64_t(from(0, vlmax() + 2)));
          text += r;
          break;
        }
        case 'U': text += "(" + address(e.operands.back() == 'U') + ")"; break;
        case 'Z': case 'E': {  // loads may read a place again, stores not
          const string r = address(false);
          string stride;
          do stride = reg(); while (stride == r);
          int step;
          do step = from(-4, 5); while (c == 'E' && step == 0);
          li(stride, uint64_t(int64_t(step) * e.nf << e.eew));
          text += "(" + r + "), " + stride;
          break;
        }
        case 'I': case 'J': case 'K': case 'L': {
          const int first = v(c, lmul + e.eew - sew);
          limit(first, e.eew, e.eew == 0 ? 0xf8 : 0x7f8);
          text += "(" + address(false) + "), " + name(first);
          break;
        }
        case '0': text += "v0"; break;
        case '?': if (masked) text += ", v0.t"; break;
        case '!': break;
        default: text += c;
      }
    }
    out += "\t" + e.name + " " + text + "\n";
    // What changes on the side: vl if a fault-only-first load met a fault,
    // vxsat if a number was too large.
    if (e.name.find("ff.v") != string::npos) put({"csrr", reg(), "vl"});
    for (const char* saturates : {"vsadd", "vssub", "vsmul", "vnclip"})
      if (e.name.rfind(saturates, 0) == 0) put({"csrrwi", reg(), "vxsat", "0"});
  }
  bool allowed(const string& name) const {
    return vector_fp || (name[1] != 'f' && name.compare(0, 3, "vmf") != 0) || name == "vfirst.m";
  }
  void vectors() {
    // From the deck where each will run. Any other one where some are not
    // allowed, or trap, or where vtype has to stay as it is.
    const bool deck = vector_on && vector_fp && frozen == 0;
    const Instruction* card = &vector.cards[size_t(from(0, int(vector.cards.size())))];
    if (deck) card = &vector.draw();
    const Instruction& e = *card;
    const bool fits = e.sew == sew && legal(e, sew, lmul);
    if (!allowed(e.name) || (frozen > 0 && !fits)) return;
    if (frozen == 0 && (!fits || chance(20))) {
      if (chance(2)) {
        const string r = reg();
        li(r, chance(50) ? UINT64_C(1) << 63 : uint64_t(4 | from(0, 4) << 3));  // no such vtype
        put({"vsetvl", reg(), reg(), r});
        put({"vadd.vv", "v8", "v8", "v16"});
        put({"vle8.v", "v8", "(" + base + ")"});
      }
      set_vtype(e);
    }
    emit_vector(e);
    if (chance(3)) wrong_vector();
    if (sew == 2 && vector_fp && chance(8)) unboxed();
  }
  // Moves, a merge and slides of a number that is not a boxed single, and so
  // counts as NaN. They do not go through the FPU, which would check that.
  void unboxed() {
    const string f = "f" + number(0, 32);
    put({"fld", f, At(8 * from(128, 256), base)});
    switch (from(0, 5)) {
      case 0: put({"vfmv.v.f", "v8", f}); break;
      case 1: put({"vfmv.s.f", "v8", f}); break;
      case 2: put({"vfmerge.vfm", "v8", "v16", f, "v0"}); break;
      case 3: put({"vfslide1up.vf", "v8", "v16", f}); break;
      default: put({"vfslide1down.vf", "v8", "v16", f});
    }
  }
  // Floating point on 8 and 16 bits, twice the width of 64 bits, sixteen
  // registers, a group that starts in the middle of one: must trap.
  void wrong_vector() {
    if (lmul > 0 && chance(30)) {
      put({"vadd.vv", "v9", "v16", "v24"});
      return;
    }
    const Words bad = sew < 2 ? Words{"vfadd.vv", "vfmul.vv", "vfmacc.vv", "vfwadd.vv"}
                              : sew == 3 || lmul == 3 ? Words{"vfwadd.vv", "vfwmul.vv", "vwadd.vv", "vwmul.vv"} : Words{};
    if (bad.empty()) return;
    put({one(bad), "v8", "v16", "v24"});
  }

  // ---- everything else ----
  void reserve() {  // LR and SC of the same size and address
    const string size = one({".w", ".d"}), r = X(take()), old = result();
    put({"addi", r, base, to_string(8 * from(-128, 128))});
    const Words order = {"", ".aq", ".rl", ".aqrl"};
    put({"lr" + size + one(order), old, "(" + r + ")"});
    if (chance(20)) put({"addi", r, r, "8"});  // another address: SC fails
    const string ok = result();
    put({"sc" + size + one(order), ok, X(from(0, 32)), "(" + r + ")"});
    pool.push_back(std::atoi(r.c_str() + 1));
  }
  void jump() {
    const int kind = from(0, 10);
    if (kind < 4) {  // a loop, closed by a branch of any kind
      const int count = take(), other = take(), top = label(), times = from(2, 5);
      const string r = X(count), end = X(other), branch = one({"beqz", "bnez", "bne", "blt", "bge", "bltu", "bgeu"});
      const bool down = branch.back() == 'z', swapped = branch.compare(0, 3, "bge") == 0;
      // From a negative number to a positive one, for the unsigned kinds from
      // below 2^63 to above.
      const uint64_t start = (branch.back() == 'u' ? UINT64_C(1) << 63 : 0) - uint64_t(from(0, times + 1));
      li(r, down ? uint64_t(times) : start);
      li(end, start + uint64_t(times - swapped));
      place(top);
      frozen++;
      for (int n = from(2, 9); n > 0; n--) step();
      frozen--;
      put({"addi", r, r, down ? "-1" : "1"});
      if (branch == "beqz") put({"seqz", end, r});
      if (down) put({branch, branch == "beqz" ? end : r, L(top)});
      else put({branch, swapped ? end : r, swapped ? r : end, L(top)});
      pool.push_back(count);
      pool.push_back(other);
    } else if (kind < 6) {  // jumps back and forth
      std::vector<int> order;
      int places[4], end = label();
      for (int& p : places) p = label(), order.push_back(int(&p - places));
      shuffle(&order);
      put({"jal", result(), L(places[order[0]])});
      for (int i = 0; i < 4; i++) {
        place(places[i]);
        for (int n = from(0, 4); n > 0; n--) plain();
        const size_t at = size_t(std::find(order.begin(), order.end(), i) - order.begin());
        put({"jal", result(), L(at == 3 ? end : places[order[at + 1]])});
      }
      place(end);
    } else {
      const string r = reg();
      const int target = label(), offset = from(-1024, 1024) * 2;
      put({"la", r, L(target)});
      if (rvc && chance(50)) {
        put({one({"c.jr", "c.jalr"}), r});
      } else {
        put({"addi", r, r, to_string(-(offset / 2))});
        put({"addi", r, r, to_string(-(offset - offset / 2))});
        put({"jalr", result(), At(offset, r)});
      }
      for (int n = from(0, 4); n > 0; n--) plain();
      place(target);
    }
  }
  // Calls code in a test page. If that faults, the handlers go on behind the
  // call. The last two bytes of a page and the first two of the next one are
  // one instruction.
  void call_page() {
    const string r = reg();
    const uint64_t offset = chance(20) ? 4094 : chance(20) ? 2 : uint64_t(4 * from(1, 16));
    const uint64_t page = chance(25) ? kBig : kSmall;
    li(r, page + uint64_t(from(kDataPages, kDataPages + 3)) * 4096 + offset);
    put({"jalr", "x1", At(0, r)});
  }
  void csr() {
    const Csr* c;
    do c = &kCsrs[from(0, int(std::size(kCsrs)))]; while (c->mode > mode && chance(80));
    const string name = c->name, rd = X(chance(30) ? 0 : pick());
    if (name == "satp" || name == "misa" || name == "mcounteren") {  // the same again
      const string r = reg();
      put({"csrr", r, name});
      if (mode == 3 || name == "satp") put({"csrrw", X(chance(50) ? 0 : pick()), name, r});
      return;
    }
    if (c->bits == 0) {
      put({one({"csrrs", "csrrc"}), rd, name, "x0"});
      return;
    }
    uint64_t value = random() & c->bits;
    if (name == "frm") value = uint64_t(from(0, 5));  // the others are reserved
    if (name == "fcsr") value = (value & 31) | uint64_t(from(0, 5)) << 5;
    const Words how = c->how == 'w' ? Words{"csrrw"} : c->how == 's' ? Words{"csrrs", "csrrc"} : Words{"csrrw", "csrrs", "csrrc"};
    if (value < 32 && chance(50)) {
      put({one(how) + "i", rd, name, to_string(value)});
    } else {
      const string r = reg();
      li(r, value);
      put({one(how), rd, name, r});
    }
  }
  // Instructions that do not exist, a few in a row. Half of them have few bits
  // set, as most of those that do exist.
  void illegal() {
    for (int n = from(2, 6); n > 0; n--) {
      const ReservedKind& kind = reserved[next_reserved++ % reserved.size()];
      const bool full = (kind.bits & 3) == 3;
      if (!full && !rvc) continue;
      uint32_t w;
      do {
        w = kind.bits | (uint32_t(random()) & kind.open);
        if (chance(50)) w &= uint32_t(random()) | ~kind.open;
      } while (!Reserved(w));
      // A load or store with an address that it could use.
      if ((w & 0x5f) == 0x07 && chance(80)) w = (w & ~(31u << 15)) | uint32_t(std::stoi(base.substr(1))) << 15;
      out += (full ? "\t.4byte " : "\t.2byte ") + to_string(w) + "\n";
    }
  }
  void system() {
    const int kind = from(0, 100);
    if (kind < 20) {
      put({"ecall"});
    } else if (kind < 35) {
      put({rvc && chance(50) ? "c.ebreak" : "ebreak"});
    } else if (kind < 65) {
      illegal();
    } else if (kind < 75) {
      const string a = X(chance(50) ? 0 : pick()), b = X(chance(50) ? 0 : pick());
      put({"sfence.vma", a, b});
    } else if (kind < 80 && mode > 0) {
      put({"wfi"});
    } else if (kind < 83 && mode < 3) {  // M-mode does not allow it
      const string rd = reg();
      put({"csrr", rd, one({"cycle", "time", "instret"})});
    } else if (mode > 0) {  // a return from a trap that was none
      const string r = reg();
      const int target = label();
      const string p = mode == 3 ? "m" : "s";
      put({"la", r, L(target)});
      put({"csrw", p + "epc", r});
      li(r, mode == 3 ? 0x1800 : 0x100);
      put({"csrs", p + "status", r});
      put({p + "ret"});
      for (int n = from(0, 3); n > 0; n--) plain();
      place(target);
    } else {
      put({one({"mret", "sret"})});
    }
  }
  // HINTs, which must do nothing, and fences of every kind.
  void hint() {
    const uint32_t any = uint32_t(random()), sources = any & 0x01ff8000;
    const int kind = from(0, 12);
    uint32_t w = 0;
    if (kind < 2) {
      put({one({"fence.i", "fence.tso", "fence", ".4byte 0x0100000f"})});  // the last: PAUSE
    } else if (kind < 5) {  // rd, rs1 and most values of fm mean nothing
      out += "\t.4byte " + to_string((any & 0x0fff8f80) | (chance(20) ? 0x80000000 : 0) | 0x0f) + "\n";
    } else if (kind < 9 || !rvc) {
      const uint32_t function = uint32_t(from(0, 8)) << 12;
      switch (from(0, 5)) {
        case 0: w = (any & ~0xfffu) | (chance(50) ? 0x37 : 0x17); break;
        case 1:  // immediate; shifts have a function above the amount
          w = (any & 0xfff00000) | (any & 0xf8000) | function | 0x13;
          if (function == 0x1000) w &= 0x03ffffff;
          if (function == 0x5000) w = (w & 0x03ffffff) | (chance(50) ? 0x40000000 : 0);
          break;
        case 2:
          w = sources | function | 0x33 | (chance(50) ? 0x02000000 : 0);
          if ((function == 0 || function == 0x5000) && chance(30)) w = (w & 0x01ffffff) | 0x40000000;
          break;
        case 3:
          w = sources | uint32_t(one({"0", "1", "5"})[0] - '0') << 12 | 0x1b;
          if ((w & 0x7000) == 0x5000 && chance(50)) w |= 0x40000000;
          break;
        default:
          w = sources | uint32_t(one({"0", "1", "4", "5", "6", "7"})[0] - '0') << 12 | 0x3b;
          if (((w & 0x4000) != 0 && (w & 0x7000) != 0x5000) || ((w & 0x7000) != 0x1000 && chance(50))) w |= 0x02000000;  // of M
          else if ((w & 0x7000) != 0x1000 && chance(50)) w |= 0x40000000;
      }
      out += "\t.4byte " + to_string(w) + "\n";
    } else {
      const uint32_t imm = (any & 0x7c) | (any & 0x1000), rs2 = uint32_t(from(1, 32)) << 2, rd = uint32_t(from(1, 32)) << 7;
      const uint32_t nonzero = imm == 0 ? 4 : imm;
      const uint32_t all[] = {0x0001 | nonzero, 0x0001 | rd,           0x4001 | imm,           0x6001 | nonzero,
                              0x8002 | rs2,     0x9002 | rs2,          0x0002 | nonzero,       0x0002 | rd,
                              0x8001 | (any & 0x380), 0x8401 | (any & 0x380)};
      out += "\t.2byte " + to_string(all[from(0, 10)]) + "\n";
    }
  }

  void step() {
    int kind = 0, draw = from(0, 100);
    while (kind < 6 && (draw -= weights[kind]) >= 0) kind++;
    if (kind < 2 && chance(50)) refresh();
    if (kind == 2 && chance(50)) refresh_f();
    if (kind == 4 && chance(20)) chance(50) ? refresh() : refresh_f();
    if (chance(weights[7] / 5)) visit();
    switch (kind) {
      case 0: chance(4) ? divide() : emit(integer.draw()); break;
      case 1: emit((rvc ? compressed : integer).draw()); break;
      case 2: chance(12) ? tie() : emit(floating.draw()); break;
      case 3: chance(20) ? reserve() : emit(atomic.draw()); break;
      case 4: vectors(); break;
      case 5:
        if (frozen < 2) jump();
        break;
      default:
        const int rest = from(0, 100);
        if (rest < 40) csr();
        else if (rest < 65) system();
        else if (rest < 85 || !translated || mode == 3) hint();
        else call_page();
    }
    for (int n = dropped ? from(1, 4) : 0; n > 0; n--) put({one({"add", "xor", "sltu"}), reg(), "x0", source()});
    dropped = false;
  }

  // ---- pieces ----
  // A page that a piece in this mode can mostly use.
  uint64_t leaf_flags() {
    const uint64_t user = chance(mode == 0 ? 80 : 30) ? uint64_t(kU) : 0;
    if (chance(15)) return kA | kV | kX | user;  // for MXR
    uint64_t f = kA | user;
    if (!chance(10)) f |= kV;
    if (chance(75)) f |= kR;
    if (chance(65)) f |= kW;
    if (chance(65)) f |= kX;
    if (chance(20)) f |= kG;
    if (chance(50)) f |= kD;
    return f;
  }
  void page_tables() {
    auto store = [&](uint64_t address, uint64_t entry) {
      if (entry != 0) li(s1, entry);
      put({"sd", entry != 0 ? s1 : "x0", At(int(address & 0xfff), s0)});
    };
    li(s0, kLevel0);
    one_group = chance(20);
    if (one_group) {
      // One page of 64 KiB: 16 entries, all the same. With D: in how many of
      // them the first stores set it is up to the implementation.
      uint64_t e = Pte(kNapotPages | 0x8000, leaf_flags() | kD) | UINT64_C(1) << 63;
      if (chance(10)) e ^= uint64_t(1) << from(10, 14);  // a size there is not
      for (int i = 0; i < 16; i++) store(uint64_t(8 * i), e);
    } else {
      for (int i = 0; i < 16; i++) {
        const int page = i < kDataPages ? from(0, 4) : from(4, 6);
        const uint64_t memory = kBacking + uint64_t(page) * 4096;
        if (i < kDataPages) behind[i] = memory;
        uint64_t e = Pte(memory, leaf_flags());
        if (chance(8)) e |= UINT64_C(1) << from(54, 63);  // reserved bits
        store(uint64_t(8 * i), i < 8 ? e : 0);
      }
    }
    li(s0, kLevel1);
    store(0, Pte(kLevel0, kV));
    uint64_t big = Pte(kBigPage, leaf_flags());
    if (chance(15)) big |= uint64_t(from(1, 512)) << 10;  // not on a 2 MiB boundary
    if (chance(25)) {
      big = Pte(kLevel0, kV);
      static const int kReserved[] = {4, 6, 7, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63};
      if (chance(30)) big |= UINT64_C(1) << kReserved[from(0, 13)];
    }
    store(8, big);
  }
  void pmp() {
    static const int kPermissions[] = {0, 1, 4, 5, 3, 7};
    // Three entries in a row, the first for the page tables. Not if these
    // have a page of 64 KiB: who may read only some of its 16 entries can use
    // all of it, or not, as the implementation likes.
    uint64_t config = 0;
    const int first = from(0, 6);
    for (int i = first; i < first + 3; i++) {
      uint64_t address = kPmpArea + uint64_t(from(0, i == first ? 0x2000 : kPmpBytes));
      if (i == first && chance(20)) address = kLevel0 + uint64_t(from(0, 64));
      if (one_group) address = kBacking + uint64_t(from(0, 0x6000));
      int kind = from(0, 6);  // 0: NA4, 1: TOR, 2, 3: NAPOT, others: off
      if (kind == 1 && i == first) kind = 2;  // the entry before it has any address
      if (kind == 0 && i != first) address = kBacking + uint64_t(from(0, 0x4000));
      if (kind < 4 && address >= kBacking && address < kBacking + 0x4000) protected_at = address;
      uint64_t value = address >> 2;
      if (kind == 2 || kind == 3) {
        const uint64_t size = UINT64_C(8) << (chance(50) ? from(6, 12) : from(0, 12));
        value = (address & ~(size - 1)) >> 2 | (size / 8 - 1);
      }
      li(s0, value);
      put({"csrw", "pmpaddr" + to_string(i), s0});
      if (kind < 4) config |= uint64_t(kPermissions[from(0, 6)] | (kind == 0 ? 2 : kind == 1 ? 1 : 3) << 3) << 8 * i;
    }
    li(s0, config);
    put({"csrw", "pmpcfg0", s0});
  }
  void piece() {
    const int which = from(0, 100), next = label(), begin = label(), end = label();
    mode = which < 25 ? 3 : which < 65 ? 1 : 0;
    const bool mprv = mode == 3 && chance(40), as_user = mode == 0 || (mprv && chance(70));
    translated = mode == 3 ? mprv : chance(80);
    rvc = chance(80);
    out += rvc ? "\t.option push\n" : "\t.option push\n\t.option norvc\n";

    // What to draw, of 100: integer, compressed, floating point, atomic,
    // vector, jumps; the rest is CSRs, traps, fences and calls. The last
    // number is how often a load or store uses a test page.
    static const int kMixes[][8] = {{25, 15, 14, 5, 20, 6, 0, 15},  {45, 25, 0, 5, 0, 10, 0, 15},
                                    {8, 5, 60, 0, 10, 5, 0, 15},    {5, 5, 5, 3, 72, 4, 0, 8},
                                    {30, 10, 10, 15, 10, 5, 0, 70}, {15, 10, 5, 5, 10, 5, 0, 40}};
    std::copy_n(kMixes[from(0, 6)], 8, weights);
    if (!has_vectors) {  // each of them only traps: one in eight stays
      const int less = weights[4] - weights[4] / 8;
      weights[4] -= less;
      weights[0] += less / 2;
      weights[2] += less - less / 2;
    }

    li(s0, 0x6600);
    out += "\tcsrw mstatus, " + s0 + "\n\tcsrw pmpcfg0, x0\n\tcsrw satp, x0\n";
    li(s0, uint64_t(from(0, 5)) << 5);  // no flags
    put({"csrw", "fcsr", s0});
    if (has_vectors) put({"csrwi", "vcsr", number(0, 8)});
    // The entries of the piece before: the walker has set D in some.
    li(s0, kLevel0);
    for (int i = 0; i < 8; i++) put({"ld", s1, At(8 * i, s0)});
    li(s0, kLevel1);
    put({"ld", s1, At(8, s0)});
    page_tables();
    pmp();
    if (translated || (mode == 3 && chance(50))) {
      li(s0, UINT64_C(8) << 60 | kTables >> 12);
      put({"csrw", "satp", s0});
    }
    put({"sfence.vma"});
    // One of TVM, TW and TSR. With TSR the SRET of the handler in S is
    // illegal, and must not come back to it.
    const int traps = chance(12) ? from(20, 23) : 0;
    li(s0, random() & (traps == 22 ? 0xb158 : 0xb15c));
    put({"csrw", "medeleg", s0});
    // Now and then several interrupts at once, and which one comes first.
    const bool several = chance(25);
    li(s0, several ? (chance(50) ? 0x222 : 0) : random() & 0x222);
    put({"csrw", "mideleg", s0});
    li(s0, several ? 0x222 : random() & 0x222);
    put({"csrw", "mie", s0});
    li(s0, 0x222);
    put({"csrc", "mip", s0});
    li(s0, random() & (several ? 0x222 : random() & 0x222));
    put({"csrs", "mip", s0});
    for (const string p : {"m", "s"}) {
      put({"la", s0, p + (chance(50) ? "_table + 1" : "_trap")});
      put({"csrw", p + "tvec", s0});
    }
    put({"la", s0, L(next)});
    put({"la", s1, "next"});
    put({"sd", s0, "0(" + s1 + ")"});

    uint64_t status = random() & 0xc0122;  // MXR, SUM, SPP, SPIE, SIE
    if (traps != 0) status |= UINT64_C(1) << traps;
    if (chance(50)) status |= 0x80;                         // MPIE
    // FS: Off, Dirty, or Initial or Clean to see what makes it Dirty. In the
    // core that is any vector FP instruction, in Spike only one with flags.
    const uint64_t fs = chance(8) ? 0 : chance(80) ? 3 : uint64_t(from(1, 3));
    const uint64_t vs = chance(8) ? 0 : uint64_t(from(1, 4));
    vector_fp = fs == 0 || fs == 3;
    vector_on = vs != 0 && fs != 0;
    status |= fs << 13 | vs << 9;
    if (mode == 3) {
      if (chance(50)) status |= 8;  // MIE
      if (mprv) status |= 1 << 17 | (as_user ? 0 : 1 << 11);
      li(s0, status);
      put({"csrw", "mstatus", s0});
    } else {
      if (chance(30)) status |= 1 << 17;  // MPRV, which MRET clears
      li(s0, status | uint64_t(mode) << 11);
      put({"csrw", "mstatus", s0});
      put({"la", s0, L(begin)});
      if (mode == 0 && translated) {
        li(s1, kUserOffset);
        put({"sub", s0, s0, s1});
      }
      put({"csrw", "mepc", s0});
      put({"mret"});
    }
    place(begin);
    put({"la", base, "data + 4096"});
    put({"la", "sp", "data + " + to_string(4096 - 16 * from(0, 64))});
    if (mprv && as_user) {
      const string r = reg();
      li(r, kUserOffset);
      put({"sub", base, base, r});
      put({"sub", "sp", "sp", r});
    }
    frozen = 0;
    Instruction any;
    any.sew = from(0, 4);
    if (has_vectors) set_vtype(any);  // else a trap here, behind which M has no rights of S any more
    for (int n = from(30, 60); n > 0; n--) step();
    place(end);
    // An interrupt in between resets the sign: then once more.
    li(m1, 1);
    put({"ecall"});
    put({"j", L(end)});
    place(next);
    out += "\t.option pop\n";
  }

  // ---- the program around the pieces ----
  void replace(string text) {  // $m0 and so on: their registers
    const std::pair<const char*, const string*> names[] = {
        {"$m0", &m0}, {"$m1", &m1}, {"$s0", &s0}, {"$s1", &s1}};
    for (const auto& [name, r] : names)
      for (size_t at; (at = text.find(name)) != string::npos;) text.replace(at, string(name).size(), *r);
    out += text;
  }
};

const char kStart[] = R"(	.section .text
	.option norelax
	.globl _start, tohost, fromhost
_start:
	la $s0, m_trap
	csrw mtvec, $s0
	li $s0, 0x2004000	# Spike has a timer that would interrupt
	li $s1, -1
	sd $s1, 0($s0)
	li $s0, 0x2000000000000000
	csrw menvcfg, $s0	# the page walker sets D
	csrw pmpaddr0, x0	# Spike starts with another value
	csrw pmpaddr15, $s1	# everything is open to S and U,
	li $s0, 0x1f00000000000000
	csrw pmpcfg2, $s0	# behind the entries of the pieces
	li $s0, 0x6600
	csrw mstatus, $s0
	csrw fcsr, x0
	# Page tables: the program for U, the same for S, the test pages.
	li $s0, 0x80400000
	li $s1, 0x200000df
	sd $s1, 8($s0)
	li $s1, 0x200000cf
	sd $s1, 16($s0)
	li $s1, 0x20102001
	sd $s1, 24($s0)
	# Values for the vector registers.
	la $s0, data
	row v0, $s0
	addi $s0, $s0, 512
	row v8, $s0
	addi $s0, $s0, 512
	row v16, $s0
	addi $s0, $s0, 512
	row v24, $s0
	# Code at the start of the pages for it: 0, c.jr ra, then ret. The last
	# two bytes of a page are the first half of a ret.
	li $s0, 0x8040e000
	li $m0, 2
	call fill_code
	li $s0, 0x80506000
	li $m0, 10
	call fill_code
	li $s0, 0x80606000
	li $m0, 4
	call fill_code
	fence.i
)";

const char kEnd[] = R"(
	csrw mstatus, x0
	csrw pmpcfg0, x0
	li $s0, 0x600
	csrw mstatus, $s0
	# Read the memory back: the trace does not show what vector stores write.
	la $s0, data
	li $s1, 0x8040a000
	li $m0, 16
1:	row v8, $s0
	row v16, $s1
	addi $s0, $s0, 512
	addi $s1, $s1, 512
	row v24, $s1
	addi $s1, $s1, 512
	addi $m0, $m0, -1
	bnez $m0, 1b
	la $s0, written
2:	ld $s1, 0($s0)
	beqz $s1, 5f
	addi $s0, $s0, 8
	li $m0, 8
4:	row v8, $s1
	addi $s1, $s1, 512
	addi $m0, $m0, -1
	bnez $m0, 4b
	j 2b
5:	li $s0, 1
	la $s1, tohost
	fence
	sd $s0, 0($s1)
3:	j 3b

fill_code:
	li $s1, 0x0000806780820000
	sd $s1, 0($s0)
	li $s1, 0x0000806700008067
	sd $s1, 8($s0)
	sd $s1, 16($s0)
	sd $s1, 24($s0)
	sd $s1, 32($s0)
	sd $s1, 40($s0)
	sd $s1, 48($s0)
	sd $s1, 56($s0)
	li $m1, 4094
	add $m1, $m1, $s0
	sh $s1, 0($m1)
	li $m1, 4096
	add $s0, $s0, $m1
	addi $m0, $m0, -1
	bnez $m0, fill_code
	li $m1, 0
	ret
)";

// The handler of M or S. It reads what a trap leaves behind, then goes on
// behind the instruction, or behind the call if that was a jump to a place
// where there is no code to run.
const char kHandler[] = R"(
	.balign 256
	.option push
	.option norvc
@_table:
	.rept 16
	j @_trap
	.endr
	.option pop
	.balign 4
@_trap:	csrr $0, @cause
	bltz $0, 5f
	bnez $m1, 6f
	csrr $1, @tval
	csrr $1, @status
	addi $0, $0, -1
	beqz $0, 4f
	addi $0, $0, -11
	beqz $0, 4f
	csrr $1, @epc
	slli $1, $1, 34		# where M and S see the program
	srli $1, $1, 34
	li $0, 1
	slli $0, $0, 31
	or $1, $1, $0
	lhu $0, 0($1)
	andi $0, $0, 3
	addi $0, $0, -3
	seqz $0, $0
	slli $0, $0, 1
	addi $0, $0, 2
	csrr $1, @epc
	add $1, $1, $0
	csrw @epc, $1
3:	csrr $0, @status	# a vector access may have stopped half way
	srli $0, $0, 9
	andi $0, $0, 3
	beqz $0, 1f
	csrr $0, vstart
	csrw vstart, x0
1:	li $1, 0
	@ret
	li $m1, 1		# SRET was not allowed: end the piece
	ecall
4:	csrw @epc, x1
	j 3b
)";
const char kMachine[] = R"(5:	li $m1, 1		# an interrupt: no longer pending
	sll $m1, $m1, $m0
	csrc mip, $m1
	li $m1, 0
	mret
6:	li $m1, 0		# the end of a piece
	la $m0, next
	ld $m0, 0($m0)
	jr $m0
)";
const char kSupervisor[] = R"(5:	li $s1, 1		# S can only stop listening to some
	sll $s1, $s1, $s0
	csrc sip, $s1
	csrc sie, $s1
	sret
6:	ecall			# the end of a piece that ran in U
	j 3b
)";

}  // namespace

std::vector<string> IsaInstructions() {
  std::vector<string> names = Split(kOthers);
  for (const Deck& deck : {Deck(kInteger), Deck(kCompressed), Deck(kFloat), Deck(kAtomic)})
    for (const Instruction& e : deck.cards)
      if (e.name != "c.nop") names.push_back(e.name);  // the disassembler calls it c.addi
  for (const VectorForm& form : kVector)
    for (const string& name : Split(form.names)) names.push_back(name);
  for (const Instruction& e : VectorMemory()) names.push_back(e.name);
  for (const Csr& c : kCsrs)
    for (const string how : {"read of ", "write of "})
      if (how[0] == 'r' || c.bits != 0) names.push_back(how + c.name);
  if (!has_vectors)  // their names, and those of their CSRs, begin with v
    names.erase(std::remove_if(names.begin(), names.end(),
                               [](const string& name) { return name[name.find(" of ") == string::npos ? 0 : name.rfind(' ') + 1] == 'v'; }),
                names.end());
  return names;
}

string GenerateIsa(uint64_t seed) {
  constexpr int kPieces = 24, kDecks = 10;
  Generator g;
  g.random.seed(seed);
  // Registers for the roles; x1 stays free for calls, x2 is sp.
  std::vector<int> all;
  for (int i = 3; i < 32; i++) all.push_back(i);
  g.base = X(g.from(8, 16));
  g.shuffle(&all);
  for (string* role : {&g.m0, &g.m1, &g.s0, &g.s1}) {
    size_t i = 0;
    while (all[i] >= 8 && all[i] < 16) i++;
    *role = X(all[i]);
    all.erase(all.begin() + long(i));
  }
  for (int r : all)
    if (X(r) != g.base) g.pool.push_back(r);
  g.pool.push_back(1);

  for (Deck* deck : {&g.integer, &g.compressed, &g.floating, &g.atomic})
    g.shuffle(&deck->cards);
  // Vector instructions once for each size of elements: too many for one
  // program. 10 seeds share them: 1 to 10, 11 to 20 and so on.
  for (const VectorForm& form : kVector)
    for (const string& name : Split(form.names))
      for (int sew = form.lowest; sew <= form.highest; sew++) g.vector.cards.push_back({name, form.operands, sew});
  for (Instruction e : VectorMemory())
    for (e.sew = 0; e.sew < 4; e.sew++) {
      bool any = false;
      for (int lmul = -3; lmul < 4; lmul++) any |= g.legal(e, e.sew, lmul);
      if (any) g.vector.cards.push_back(e);
    }
  Writer shared{std::mt19937_64((seed - 1) / kDecks), {}};
  shared.shuffle(&g.vector.cards);
  shared.shuffle(&g.reserved);
  const size_t share = (seed - 1) % kDecks;
  g.vector.next = share * g.vector.cards.size() / kDecks;
  g.next_reserved = share * g.reserved.size() / kDecks;
  const size_t last = (share + 1) * g.vector.cards.size() / kDecks;

  // 512 bytes of memory, into a group of eight registers or one by one.
  g.replace(has_vectors ? "\t.macro row v, r\n\tvl8re64.v \\v, (\\r)\n\t.endm\n"
                        : "\t.macro row v, r\n\t.set at, 0\n\t.rept 64\n\tld $m1, at(\\r)\n\t.set at, at + 8\n\t.endr\n\t.endm\n");
  g.replace(kStart);
  // Values for all registers, half of them small.
  g.put({"la", g.base, "data"});
  for (int i = 0; i < 32; i++) g.put({"fld", "f" + to_string(i), At(8 * g.from(0, 256), g.base)});
  for (int r : g.pool) g.li(X(r), g.chance(50) ? g.random() : uint64_t(int64_t(g.from(-64, 64))));
  g.li(g.m1, 0);

  for (int i = 0; i < kPieces || (has_vectors && g.vector.next < last); i++) g.piece();
  g.replace(kEnd);
  for (const bool machine : {true, false}) {
    string handler = kHandler;
    const string p = machine ? "m" : "s";
    for (char& c : handler)
      if (c == '@') c = p[0];
    for (const char n : {'0', '1'})
      for (size_t at; (at = handler.find(string("$") + n)) != string::npos;) handler.replace(at, 2, "$" + p + n);
    g.replace(handler);
    g.replace(machine ? kMachine : kSupervisor);
  }

  // Random numbers behind base + 1024 (refresh), one in four of them at an end
  // of its range; floating-point numbers with something special among them
  // everywhere else.
  static const char* const kEnds[] = {"0", "1", "-1", "0x8000000000000000", "0x7fffffffffffffff",
                                      "0x7fffffff", "0x80000000", "0xffffffff80000000", "0xffffffff"};
  static const char* const kSpecial[] = {
      "0", "0x8000000000000000", "0x7ff0000000000000", "0xfff0000000000000", "0x7ff8000000000000",
      "0x7ff0000000000001", "1", "0x3ff0000000000000", "0xbff0000000000000", "0x0010000000000000",
      "0xffffffff00000000", "0xffffffff80000000", "0xffffffff7f800000", "0xffffffffff800000",
      "0xffffffff7fc00000", "0xffffffff7f800001", "0xffffffff00000001", "0xffffffff3f800000",
      "0xffffffff00800000", "0x7f800000ff800000", "0x7fffffffffffffff", "0xffffffffffffffff"};
  g.out += "\t.macro numbers\n";
  for (int i = 0; i < 1024; i++) {
    const bool integer = i >= 640 && i < 768;
    const int kind = integer ? 9 : g.from(0, 10);
    const uint64_t bits = g.random();
    g.out += "\t.dword ";
    if (integer && g.chance(25)) g.out += kEnds[g.from(0, int(std::size(kEnds)))];
    else if (kind < 3) g.out += kSpecial[g.from(0, int(std::size(kSpecial)))];
    else if (kind < 5) g.out += to_string(bits | UINT64_C(0xffffffff) << 32);  // a boxed single
    else if (kind < 7) g.out += to_string((bits & ~(UINT64_C(0x7ff) << 52)) | uint64_t(g.from(1015, 1031)) << 52);  // no huge one
    else g.out += to_string(bits);
    g.out += "\n";
  }
  g.out += "\t.endm\n\t.balign 8\nnext:\t.dword 0\nwritten:\n";
  for (const uint64_t page : g.written) g.out += "\t.dword " + to_string(page) + "\n";
  // Numbers behind the program, and in the test pages (kBacking).
  return g.out + "\t.dword 0\n\t.balign 4096\ndata:\tnumbers\n"
         "\t.balign 4096\ntohost:\t.dword 0\n\t.balign 64\nfromhost:\t.dword 0\n"
         "\t.balign 4096\n\t.section .pages, \"aw\"\n\tnumbers\n\tnumbers\n";
}
