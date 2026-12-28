// Testbench of decode (rtl/ooo/slop_ooo_decode.sv). The reference is a
// list of all instructions, typed by hand in the way the RISC-V manual prints
// them: the bits of each one, what it reads and writes and where
// docs/OOO_DESIGN.md wants it to run. An instruction that is not in the list
// must trap; the reserved ones that slop_decoder takes have a list of their own.
// Nothing else here comes from slop_decoder or slop_rvc.
//
// First every encoding goes through both lanes: all short ones, and all long
// ones as far as opcode, funct3, funct7 and rs2 go, with registers that are x0
// and registers that are not; for vector instructions, where rs1 is part of
// the operation, all of rs1, too. Then random programs run against a list of
// what waits, with rename taking 0, 1 or 2, wrong guesses, flushes and faults.
#include <algorithm>
#include <deque>
#include <functional>
#include <set>
#include <string>
#include <vector>

#include "Vslop_ooo_decode_top.h"
#include "ooo_tb.h"

// ---- slop_ooo_pkg ----
constexpr int kLanes = 2;
enum Unit { kAlu, kBranch, kSlow, kLoad, kStore, kHead, kStop, kNone };
enum Stop { kInsn, kPageFault, kAccessFault };
enum Op {
  ADD, SUB, ADDW, SUBW, ADD_UW, SH1ADD, SH2ADD, SH3ADD, SH1ADD_UW, SH2ADD_UW, SH3ADD_UW, SLT, SLTU,
  MIN, MINU, MAX, MAXU, AND, OR, XOR, ANDN, ORN, XNOR, COPY_B, SLL, SRL, SRA, ROL, ROR, SLL_UW, BEXT,
  SLLW, SRLW, SRAW, ROLW, RORW, BSET, BCLR, BINV, SEXT_B, SEXT_H, ORC_B, REV8, BREV8, CZERO_EQZ,
  CZERO_NEZ, PACK, PACKH, PACKW
};
// Slow: {0, word, funct3}, or {1, BOP_*} of slop_bext_pkg.
constexpr int kWord = 8, kBop = 64;
// slower_t, the last field first. Its first one, bet, is not for decode.
enum Slower { sHead = 1, sSlow = 2, sBranch = 4, sAlu = 8, sFp = 16, sStore = 32, sLoad = 64 };
// The fields of dec_t, the first one in the highest bits.
enum Dec { dValid, dUnit, dOp, dBars, dSafe, dAlu, dUses1, dUses2, dUses3, dFp1, dFp2, dWrites, dFpd, dRs1, dRs2,
           dRs3, dRd, dUseKonst, dKonst, dOffset, dTarget, dTaken, dBranch, dPc, dHalf, dInsn, kDecFields };
constexpr int kDecBits[kDecFields] = {1, 3, 7, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 5, 5, 5, 5, 1, 64, 12, 64, 1, 4, 64, 1, 32};
constexpr int DecLsb(int field) {
  int lsb = 0;
  for (int f = field + 1; f < kDecFields; f++) lsb += kDecBits[f];
  return lsb;
}
constexpr int kCtrl = 59, kCtrlValid = 18;  // slop_pkg::ctrl_t, and its field valid

// ---- The list, 32 bits ----
// bits: 0, 1, or - for any. has: what the instruction has.
//   d D      writes x[rd], f[rd]
//   1 2      reads x[rs1], x[rs2]
//   a b c    reads f[rs1], f[rs2], f[rs3]
//   i u p n  second operand: I immediate, U immediate, pc + U immediate, address
//            behind the instruction
//   o s z    offset: I immediate, S immediate, 0
//   m        an access that younger loads wait for, if the head does it
//   r        funct3 is a rounding mode: 5 and 6 are reserved
//   f v      needs FS, VS (so do D, a, b and c: FS)
struct Insn {
  std::string bits;
  Unit unit;
  int op;
  std::string has;
  uint32_t mask = 0, match = 0;
  mutable long times = 0;
  bool Has(const char* any) const { return has.find_first_of(any) != std::string::npos; }
};
static std::vector<Insn> listing = {
    // RV64I. funct7, rs2, rs1, funct3, rd, opcode
    {"------- ----- ----- --- ----- 0110111", kAlu, COPY_B, "du"},     // LUI
    {"------- ----- ----- --- ----- 0010111", kAlu, COPY_B, "dp"},     // AUIPC
    {"------- ----- ----- --- ----- 1101111", kAlu, COPY_B, "dn"},     // JAL
    {"------- ----- ----- 000 ----- 1100111", kBranch, 0, "d1on"},     // JALR
    {"------- ----- ----- 000 ----- 1100011", kBranch, 0, "12"},       // BEQ
    {"------- ----- ----- 001 ----- 1100011", kBranch, 1, "12"},       // BNE
    {"------- ----- ----- 100 ----- 1100011", kBranch, 4, "12"},       // BLT
    {"------- ----- ----- 101 ----- 1100011", kBranch, 5, "12"},       // BGE
    {"------- ----- ----- 110 ----- 1100011", kBranch, 6, "12"},       // BLTU
    {"------- ----- ----- 111 ----- 1100011", kBranch, 7, "12"},       // BGEU
    {"------- ----- ----- 000 ----- 0000011", kLoad, 0, "d1om"},       // LB
    {"------- ----- ----- 001 ----- 0000011", kLoad, 1, "d1om"},       // LH
    {"------- ----- ----- 010 ----- 0000011", kLoad, 2, "d1om"},       // LW
    {"------- ----- ----- 011 ----- 0000011", kLoad, 3, "d1om"},       // LD
    {"------- ----- ----- 100 ----- 0000011", kLoad, 4, "d1om"},       // LBU
    {"------- ----- ----- 101 ----- 0000011", kLoad, 5, "d1om"},       // LHU
    {"------- ----- ----- 110 ----- 0000011", kLoad, 6, "d1om"},       // LWU
    {"------- ----- ----- 000 ----- 0100011", kStore, 0, "12sm"},      // SB
    {"------- ----- ----- 001 ----- 0100011", kStore, 1, "12sm"},      // SH
    {"------- ----- ----- 010 ----- 0100011", kStore, 2, "12sm"},      // SW
    {"------- ----- ----- 011 ----- 0100011", kStore, 3, "12sm"},      // SD
    {"------- ----- ----- 000 ----- 0010011", kAlu, ADD, "d1i"},       // ADDI
    {"------- ----- ----- 010 ----- 0010011", kAlu, SLT, "d1i"},       // SLTI
    {"------- ----- ----- 011 ----- 0010011", kAlu, SLTU, "d1i"},      // SLTIU
    {"------- ----- ----- 100 ----- 0010011", kAlu, XOR, "d1i"},       // XORI
    {"------- ----- ----- 110 ----- 0010011", kAlu, OR, "d1i"},        // ORI
    {"------- ----- ----- 111 ----- 0010011", kAlu, AND, "d1i"},       // ANDI
    {"000000- ----- ----- 001 ----- 0010011", kAlu, SLL, "d1i"},       // SLLI
    {"000000- ----- ----- 101 ----- 0010011", kAlu, SRL, "d1i"},       // SRLI
    {"010000- ----- ----- 101 ----- 0010011", kAlu, SRA, "d1i"},       // SRAI
    {"0000000 ----- ----- 000 ----- 0110011", kAlu, ADD, "d12"},
    {"0100000 ----- ----- 000 ----- 0110011", kAlu, SUB, "d12"},
    {"0000000 ----- ----- 001 ----- 0110011", kAlu, SLL, "d12"},
    {"0000000 ----- ----- 010 ----- 0110011", kAlu, SLT, "d12"},
    {"0000000 ----- ----- 011 ----- 0110011", kAlu, SLTU, "d12"},
    {"0000000 ----- ----- 100 ----- 0110011", kAlu, XOR, "d12"},
    {"0000000 ----- ----- 101 ----- 0110011", kAlu, SRL, "d12"},
    {"0100000 ----- ----- 101 ----- 0110011", kAlu, SRA, "d12"},
    {"0000000 ----- ----- 110 ----- 0110011", kAlu, OR, "d12"},
    {"0000000 ----- ----- 111 ----- 0110011", kAlu, AND, "d12"},
    {"------- ----- ----- 000 ----- 0011011", kAlu, ADDW, "d1i"},      // ADDIW
    {"0000000 ----- ----- 001 ----- 0011011", kAlu, SLLW, "d1i"},      // SLLIW
    {"0000000 ----- ----- 101 ----- 0011011", kAlu, SRLW, "d1i"},      // SRLIW
    {"0100000 ----- ----- 101 ----- 0011011", kAlu, SRAW, "d1i"},      // SRAIW
    {"0000000 ----- ----- 000 ----- 0111011", kAlu, ADDW, "d12"},
    {"0100000 ----- ----- 000 ----- 0111011", kAlu, SUBW, "d12"},
    {"0000000 ----- ----- 001 ----- 0111011", kAlu, SLLW, "d12"},
    {"0000000 ----- ----- 101 ----- 0111011", kAlu, SRLW, "d12"},
    {"0100000 ----- ----- 101 ----- 0111011", kAlu, SRAW, "d12"},
    {"------- ----- ----- 000 ----- 0001111", kNone, 0, ""},           // FENCE: see Means
    {"------- ----- ----- 001 ----- 0001111", kStop, kInsn, ""},       // FENCE.I
    {"0000000 00000 00000 000 00000 1110011", kStop, kInsn, ""},       // ECALL
    {"0000000 00001 00000 000 00000 1110011", kStop, kInsn, ""},       // EBREAK
    // Zicsr, privileged
    {"------- ----- ----- 001 ----- 1110011", kStop, kInsn, "d1i"},    // CSRRW
    {"------- ----- ----- 010 ----- 1110011", kStop, kInsn, "d1i"},    // CSRRS
    {"------- ----- ----- 011 ----- 1110011", kStop, kInsn, "d1i"},    // CSRRC
    {"------- ----- ----- 101 ----- 1110011", kStop, kInsn, "di"},     // CSRRWI
    {"------- ----- ----- 110 ----- 1110011", kStop, kInsn, "di"},     // CSRRSI
    {"------- ----- ----- 111 ----- 1110011", kStop, kInsn, "di"},     // CSRRCI
    {"0001000 00010 00000 000 00000 1110011", kStop, kInsn, ""},       // SRET
    {"0011000 00010 00000 000 00000 1110011", kStop, kInsn, ""},       // MRET
    {"0001000 00101 00000 000 00000 1110011", kStop, kInsn, ""},       // WFI
    {"0001001 ----- ----- 000 00000 1110011", kStop, kInsn, "1"},      // SFENCE.VMA: for all address spaces
    // M
    {"0000001 ----- ----- 000 ----- 0110011", kSlow, 0, "d12"},        // MUL
    {"0000001 ----- ----- 001 ----- 0110011", kSlow, 1, "d12"},        // MULH
    {"0000001 ----- ----- 010 ----- 0110011", kSlow, 2, "d12"},        // MULHSU
    {"0000001 ----- ----- 011 ----- 0110011", kSlow, 3, "d12"},        // MULHU
    {"0000001 ----- ----- 100 ----- 0110011", kSlow, 4, "d12"},        // DIV
    {"0000001 ----- ----- 101 ----- 0110011", kSlow, 5, "d12"},        // DIVU
    {"0000001 ----- ----- 110 ----- 0110011", kSlow, 6, "d12"},        // REM
    {"0000001 ----- ----- 111 ----- 0110011", kSlow, 7, "d12"},        // REMU
    {"0000001 ----- ----- 000 ----- 0111011", kSlow, kWord + 0, "d12"},  // MULW
    {"0000001 ----- ----- 100 ----- 0111011", kSlow, kWord + 4, "d12"},  // DIVW
    {"0000001 ----- ----- 101 ----- 0111011", kSlow, kWord + 5, "d12"},  // DIVUW
    {"0000001 ----- ----- 110 ----- 0111011", kSlow, kWord + 6, "d12"},  // REMW
    {"0000001 ----- ----- 111 ----- 0111011", kSlow, kWord + 7, "d12"},  // REMUW
    // A: funct5, aq, rl
    {"00010-- 00000 ----- 01- ----- 0101111", kHead, 0, "d1zm"},       // LR
    {"00011-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // SC
    {"00001-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOSWAP
    {"00000-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOADD
    {"00100-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOXOR
    {"01100-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOAND
    {"01000-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOOR
    {"10000-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOMIN
    {"10100-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOMAX
    {"11000-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOMINU
    {"11100-- ----- ----- 01- ----- 0101111", kHead, 0, "d12zm"},      // AMOMAXU
    // F and D: the last bit of funct7 says which
    {"------- ----- ----- 010 ----- 0000111", kLoad, 2, "D1om"},       // FLW
    {"------- ----- ----- 011 ----- 0000111", kLoad, 3, "D1om"},       // FLD
    {"------- ----- ----- 010 ----- 0100111", kStore, 2, "1bsm"},      // FSW
    {"------- ----- ----- 011 ----- 0100111", kStore, 3, "1bsm"},      // FSD
    {"-----0- ----- ----- --- ----- 1000011", kHead, 0, "Dabcr"},      // FMADD
    {"-----0- ----- ----- --- ----- 1000111", kHead, 0, "Dabcr"},      // FMSUB
    {"-----0- ----- ----- --- ----- 1001011", kHead, 0, "Dabcr"},      // FNMSUB
    {"-----0- ----- ----- --- ----- 1001111", kHead, 0, "Dabcr"},      // FNMADD
    {"000000- ----- ----- --- ----- 1010011", kHead, 0, "Dabr"},       // FADD
    {"000010- ----- ----- --- ----- 1010011", kHead, 0, "Dabr"},       // FSUB
    {"000100- ----- ----- --- ----- 1010011", kHead, 0, "Dabr"},       // FMUL
    {"000110- ----- ----- --- ----- 1010011", kHead, 0, "Dabr"},       // FDIV
    {"010110- 00000 ----- --- ----- 1010011", kHead, 0, "Dar"},        // FSQRT
    {"001000- ----- ----- 000 ----- 1010011", kHead, 0, "Dab"},        // FSGNJ
    {"001000- ----- ----- 001 ----- 1010011", kHead, 0, "Dab"},        // FSGNJN
    {"001000- ----- ----- 010 ----- 1010011", kHead, 0, "Dab"},        // FSGNJX
    {"001010- ----- ----- 000 ----- 1010011", kHead, 0, "Dab"},        // FMIN
    {"001010- ----- ----- 001 ----- 1010011", kHead, 0, "Dab"},        // FMAX
    {"110000- 000-- ----- --- ----- 1010011", kHead, 0, "dar"},        // FCVT.W/WU/L/LU.S/D
    {"110100- 000-- ----- --- ----- 1010011", kHead, 0, "D1r"},        // FCVT.S/D.W/WU/L/LU
    {"0100000 00001 ----- --- ----- 1010011", kHead, 0, "Dar"},        // FCVT.S.D
    {"0100001 00000 ----- --- ----- 1010011", kHead, 0, "Dar"},        // FCVT.D.S
    {"111000- 00000 ----- 000 ----- 1010011", kHead, 0, "da"},         // FMV.X.W/D
    {"111000- 00000 ----- 001 ----- 1010011", kHead, 0, "da"},         // FCLASS
    {"111100- 00000 ----- 000 ----- 1010011", kHead, 0, "D1"},         // FMV.W/D.X
    {"101000- ----- ----- 010 ----- 1010011", kHead, 0, "dab"},        // FEQ
    {"101000- ----- ----- 001 ----- 1010011", kHead, 0, "dab"},        // FLT
    {"101000- ----- ----- 000 ----- 1010011", kHead, 0, "dab"},        // FLE
    // Zba
    {"0000100 ----- ----- 000 ----- 0111011", kAlu, ADD_UW, "d12"},
    {"0010000 ----- ----- 010 ----- 0110011", kAlu, SH1ADD, "d12"},
    {"0010000 ----- ----- 100 ----- 0110011", kAlu, SH2ADD, "d12"},
    {"0010000 ----- ----- 110 ----- 0110011", kAlu, SH3ADD, "d12"},
    {"0010000 ----- ----- 010 ----- 0111011", kAlu, SH1ADD_UW, "d12"},
    {"0010000 ----- ----- 100 ----- 0111011", kAlu, SH2ADD_UW, "d12"},
    {"0010000 ----- ----- 110 ----- 0111011", kAlu, SH3ADD_UW, "d12"},
    {"000010- ----- ----- 001 ----- 0011011", kAlu, SLL_UW, "d1i"},    // SLLI.UW
    // Zbb
    {"0100000 ----- ----- 111 ----- 0110011", kAlu, ANDN, "d12"},
    {"0100000 ----- ----- 110 ----- 0110011", kAlu, ORN, "d12"},
    {"0100000 ----- ----- 100 ----- 0110011", kAlu, XNOR, "d12"},
    {"0110000 00000 ----- 001 ----- 0010011", kSlow, kBop + 11, "d1i"},  // CLZ
    {"0110000 00000 ----- 001 ----- 0011011", kSlow, kBop + 12, "d1i"},  // CLZW
    {"0110000 00001 ----- 001 ----- 0010011", kSlow, kBop + 13, "d1i"},  // CTZ
    {"0110000 00001 ----- 001 ----- 0011011", kSlow, kBop + 14, "d1i"},  // CTZW
    {"0110000 00010 ----- 001 ----- 0010011", kSlow, kBop + 15, "d1i"},  // CPOP
    {"0110000 00010 ----- 001 ----- 0011011", kSlow, kBop + 16, "d1i"},  // CPOPW
    {"0000101 ----- ----- 100 ----- 0110011", kAlu, MIN, "d12"},
    {"0000101 ----- ----- 101 ----- 0110011", kAlu, MINU, "d12"},
    {"0000101 ----- ----- 110 ----- 0110011", kAlu, MAX, "d12"},
    {"0000101 ----- ----- 111 ----- 0110011", kAlu, MAXU, "d12"},
    {"0110000 00100 ----- 001 ----- 0010011", kAlu, SEXT_B, "d1i"},
    {"0110000 00101 ----- 001 ----- 0010011", kAlu, SEXT_H, "d1i"},
    {"0110000 ----- ----- 001 ----- 0110011", kAlu, ROL, "d12"},
    {"0110000 ----- ----- 101 ----- 0110011", kAlu, ROR, "d12"},
    {"011000- ----- ----- 101 ----- 0010011", kAlu, ROR, "d1i"},       // RORI
    {"0110000 ----- ----- 001 ----- 0111011", kAlu, ROLW, "d12"},
    {"0110000 ----- ----- 101 ----- 0111011", kAlu, RORW, "d12"},
    {"0110000 ----- ----- 101 ----- 0011011", kAlu, RORW, "d1i"},      // RORIW
    {"0010100 00111 ----- 101 ----- 0010011", kAlu, ORC_B, "d1i"},
    {"0110101 11000 ----- 101 ----- 0010011", kAlu, REV8, "d1i"},
    // Zbs
    {"0100100 ----- ----- 001 ----- 0110011", kAlu, BCLR, "d12"},
    {"010010- ----- ----- 001 ----- 0010011", kAlu, BCLR, "d1i"},      // BCLRI
    {"0100100 ----- ----- 101 ----- 0110011", kAlu, BEXT, "d12"},
    {"010010- ----- ----- 101 ----- 0010011", kAlu, BEXT, "d1i"},      // BEXTI
    {"0110100 ----- ----- 001 ----- 0110011", kAlu, BINV, "d12"},
    {"011010- ----- ----- 001 ----- 0010011", kAlu, BINV, "d1i"},      // BINVI
    {"0010100 ----- ----- 001 ----- 0110011", kAlu, BSET, "d12"},
    {"001010- ----- ----- 001 ----- 0010011", kAlu, BSET, "d1i"},      // BSETI
    // Zbc, Zbkb, Zbkx, Zicond. ZEXT.H is PACKW with x0
    {"0000101 ----- ----- 001 ----- 0110011", kSlow, kBop + 29, "d12"},  // CLMUL
    {"0000101 ----- ----- 011 ----- 0110011", kSlow, kBop + 30, "d12"},  // CLMULH
    {"0000101 ----- ----- 010 ----- 0110011", kSlow, kBop + 31, "d12"},  // CLMULR
    {"0000100 ----- ----- 100 ----- 0110011", kAlu, PACK, "d12"},
    {"0000100 ----- ----- 111 ----- 0110011", kAlu, PACKH, "d12"},
    {"0000100 ----- ----- 100 ----- 0111011", kAlu, PACKW, "d12"},
    {"0110100 00111 ----- 101 ----- 0010011", kAlu, BREV8, "d1i"},
    {"0010100 ----- ----- 010 ----- 0110011", kSlow, kBop + 42, "d12"},  // XPERM4
    {"0010100 ----- ----- 100 ----- 0110011", kSlow, kBop + 43, "d12"},  // XPERM8
    {"0000111 ----- ----- 101 ----- 0110011", kAlu, CZERO_EQZ, "d12"},
    {"0000111 ----- ----- 111 ----- 0110011", kAlu, CZERO_NEZ, "d12"},
    // Zkne, Zknd, Zknh
    {"0011001 ----- ----- 000 ----- 0110011", kSlow, kBop + 44, "d12"},  // AES64ES
    {"0011011 ----- ----- 000 ----- 0110011", kSlow, kBop + 45, "d12"},  // AES64ESM
    {"0011101 ----- ----- 000 ----- 0110011", kSlow, kBop + 46, "d12"},  // AES64DS
    {"0011111 ----- ----- 000 ----- 0110011", kSlow, kBop + 47, "d12"},  // AES64DSM
    {"0011000 00000 ----- 001 ----- 0010011", kSlow, kBop + 48, "d1i"},  // AES64IM
    {"0011000 10--- ----- 001 ----- 0010011", kSlow, kBop + 49, "d1i"},  // AES64KS1I, round 0 to 7,
    {"0011000 1100- ----- 001 ----- 0010011", kSlow, kBop + 49, "d1i"},  // 8 and 9,
    {"0011000 11010 ----- 001 ----- 0010011", kSlow, kBop + 49, "d1i"},  // and 10
    {"0111111 ----- ----- 000 ----- 0110011", kSlow, kBop + 50, "d12"},  // AES64KS2
    {"0001000 00010 ----- 001 ----- 0010011", kSlow, kBop + 51, "d1i"},  // SHA256SIG0
    {"0001000 00011 ----- 001 ----- 0010011", kSlow, kBop + 52, "d1i"},  // SHA256SIG1
    {"0001000 00000 ----- 001 ----- 0010011", kSlow, kBop + 53, "d1i"},  // SHA256SUM0
    {"0001000 00001 ----- 001 ----- 0010011", kSlow, kBop + 54, "d1i"},  // SHA256SUM1
    {"0001000 00110 ----- 001 ----- 0010011", kSlow, kBop + 55, "d1i"},  // SHA512SIG0
    {"0001000 00111 ----- 001 ----- 0010011", kSlow, kBop + 56, "d1i"},  // SHA512SIG1
    {"0001000 00100 ----- 001 ----- 0010011", kSlow, kBop + 57, "d1i"},  // SHA512SUM0
    {"0001000 00101 ----- 001 ----- 0010011", kSlow, kBop + 58, "d1i"},  // SHA512SUM1
    // V: vset*. Bits 31 to 25, rs2, rs1, 111, rd
    {"0------ ----- ----- 111 ----- 1010111", kHead, 0, "d1v"},        // VSETVLI
    {"11----- ----- ----- 111 ----- 1010111", kHead, 0, "dv"},         // VSETIVLI
    {"1000000 ----- ----- 111 ----- 1010111", kHead, 0, "d12v"},       // VSETVL
    // V: loads and stores. nf, mew, mop, vm, lumop or rs2 or vs2, rs1, width; the last two
    // digits of the width are 8, 16, 32 and 64 bits
    {"---000- 00000 ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VLE, VLSEG
    {"---000- 00000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"---000- 00000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"---000- 10000 ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VLE*FF
    {"---000- 10000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"---000- 10000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"0000001 01011 ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VLM
    {"0000001 01000 ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VL1RE to VL8RE
    {"0000001 01000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"0000001 01000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"0010001 01000 ----- 000 ----- 0000111", kHead, 0, "1zv"},
    {"0010001 01000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"0010001 01000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"0110001 01000 ----- 000 ----- 0000111", kHead, 0, "1zv"},
    {"0110001 01000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"0110001 01000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"1110001 01000 ----- 000 ----- 0000111", kHead, 0, "1zv"},
    {"1110001 01000 ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"1110001 01000 ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"---010- ----- ----- 000 ----- 0000111", kHead, 0, "12zv"},       // VLSE
    {"---010- ----- ----- 101 ----- 0000111", kHead, 0, "12zv"},
    {"---010- ----- ----- 11- ----- 0000111", kHead, 0, "12zv"},
    {"---0-1- ----- ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VLUXEI, VLOXEI
    {"---0-1- ----- ----- 101 ----- 0000111", kHead, 0, "1zv"},
    {"---0-1- ----- ----- 11- ----- 0000111", kHead, 0, "1zv"},
    {"---000- 00000 ----- 000 ----- 0100111", kHead, 0, "1zvm"},       // VSE, VSSEG
    {"---000- 00000 ----- 101 ----- 0100111", kHead, 0, "1zvm"},
    {"---000- 00000 ----- 11- ----- 0100111", kHead, 0, "1zvm"},
    {"0000001 01011 ----- 000 ----- 0100111", kHead, 0, "1zvm"},       // VSM
    {"0000001 01000 ----- 000 ----- 0100111", kHead, 0, "1zvm"},       // VS1R to VS8R
    {"0010001 01000 ----- 000 ----- 0100111", kHead, 0, "1zvm"},
    {"0110001 01000 ----- 000 ----- 0100111", kHead, 0, "1zvm"},
    {"1110001 01000 ----- 000 ----- 0100111", kHead, 0, "1zvm"},
    {"---010- ----- ----- 000 ----- 0100111", kHead, 0, "12zvm"},      // VSSE
    {"---010- ----- ----- 101 ----- 0100111", kHead, 0, "12zvm"},
    {"---010- ----- ----- 11- ----- 0100111", kHead, 0, "12zvm"},
    {"---0-1- ----- ----- 000 ----- 0100111", kHead, 0, "1zvm"},       // VSUXEI, VSOXEI
    {"---0-1- ----- ----- 101 ----- 0100111", kHead, 0, "1zvm"},
    {"---0-1- ----- ----- 11- ----- 0100111", kHead, 0, "1zvm"},
};

// V, arithmetic: funct6, vm, vs2, vs1, and which operands there are: V vector,
// X x register, F f register, I immediate. As the table at the end of the
// chapter; what it calls VWXUNARY0 and so on is written out.
struct VInsn {
  const char *bits, *forms, *has;
};
static const VInsn kInteger[] = {      // OPIVV, OPIVX, OPIVI
    {"000000 - ----- -----", "VXI", ""},   // vadd
    {"000010 - ----- -----", "VX", ""},    // vsub
    {"000011 - ----- -----", "XI", ""},    // vrsub
    {"000100 - ----- -----", "VX", ""},    // vminu
    {"000101 - ----- -----", "VX", ""},    // vmin
    {"000110 - ----- -----", "VX", ""},    // vmaxu
    {"000111 - ----- -----", "VX", ""},    // vmax
    {"001001 - ----- -----", "VXI", ""},   // vand
    {"001010 - ----- -----", "VXI", ""},   // vor
    {"001011 - ----- -----", "VXI", ""},   // vxor
    {"001100 - ----- -----", "VXI", ""},   // vrgather
    {"001110 - ----- -----", "VXI", ""},   // vrgatherei16; vslideup
    {"001111 - ----- -----", "XI", ""},    // vslidedown
    {"010000 0 ----- -----", "VXI", ""},   // vadc
    {"010001 - ----- -----", "VXI", ""},   // vmadc
    {"010010 0 ----- -----", "VX", ""},    // vsbc
    {"010011 - ----- -----", "VX", ""},    // vmsbc
    {"010111 0 ----- -----", "VXI", ""},   // vmerge
    {"010111 1 00000 -----", "VXI", ""},   // vmv.v
    {"011000 - ----- -----", "VXI", ""},   // vmseq
    {"011001 - ----- -----", "VXI", ""},   // vmsne
    {"011010 - ----- -----", "VX", ""},    // vmsltu
    {"011011 - ----- -----", "VX", ""},    // vmslt
    {"011100 - ----- -----", "VXI", ""},   // vmsleu
    {"011101 - ----- -----", "VXI", ""},   // vmsle
    {"011110 - ----- -----", "XI", ""},    // vmsgtu
    {"011111 - ----- -----", "XI", ""},    // vmsgt
    {"100000 - ----- -----", "VXI", ""},   // vsaddu
    {"100001 - ----- -----", "VXI", ""},   // vsadd
    {"100010 - ----- -----", "VX", ""},    // vssubu
    {"100011 - ----- -----", "VX", ""},    // vssub
    {"100101 - ----- -----", "VXI", ""},   // vsll
    {"100111 - ----- -----", "VX", ""},    // vsmul
    {"100111 1 ----- 00000", "I", ""},     // vmv1r
    {"100111 1 ----- 00001", "I", ""},     // vmv2r
    {"100111 1 ----- 00011", "I", ""},     // vmv4r
    {"100111 1 ----- 00111", "I", ""},     // vmv8r
    {"101000 - ----- -----", "VXI", ""},   // vsrl
    {"101001 - ----- -----", "VXI", ""},   // vsra
    {"101010 - ----- -----", "VXI", ""},   // vssrl
    {"101011 - ----- -----", "VXI", ""},   // vssra
    {"101100 - ----- -----", "VXI", ""},   // vnsrl
    {"101101 - ----- -----", "VXI", ""},   // vnsra
    {"101110 - ----- -----", "VXI", ""},   // vnclipu
    {"101111 - ----- -----", "VXI", ""},   // vnclip
    {"110000 - ----- -----", "V", ""},     // vwredsumu
    {"110001 - ----- -----", "V", ""},     // vwredsum
};
static const VInsn kMultiply[] = {     // OPMVV, OPMVX
    {"000--- - ----- -----", "V", ""},     // vredsum, and, or, xor, minu, min, maxu, max
    {"0010-- - ----- -----", "VX", ""},    // vaaddu, vaadd, vasubu, vasub
    {"001110 - ----- -----", "X", ""},     // vslide1up
    {"001111 - ----- -----", "X", ""},     // vslide1down
    {"010000 1 ----- 00000", "V", "d"},    // vmv.x.s
    {"010000 - ----- 10000", "V", "d"},    // vcpop.m
    {"010000 - ----- 10001", "V", "d"},    // vfirst.m
    {"010000 1 00000 -----", "X", ""},     // vmv.s.x
    {"010010 - ----- 0001-", "V", ""},     // vzext.vf8, vsext.vf8
    {"010010 - ----- 0010-", "V", ""},     // .vf4
    {"010010 - ----- 0011-", "V", ""},     // .vf2
    {"010100 - ----- 00001", "V", ""},     // vmsbf
    {"010100 - ----- 00010", "V", ""},     // vmsof
    {"010100 - ----- 00011", "V", ""},     // vmsif
    {"010100 - ----- 10000", "V", ""},     // viota
    {"010100 - 00000 10001", "V", ""},     // vid
    {"010111 1 ----- -----", "V", ""},     // vcompress
    {"011--- 1 ----- -----", "V", ""},     // vmandn, and, or, xor, orn, nand, nor, xnor
    {"1000-- - ----- -----", "VX", ""},    // vdivu, vdiv, vremu, vrem
    {"1001-- - ----- -----", "VX", ""},    // vmulhu, vmul, vmulhsu, vmulh
    {"101001 - ----- -----", "VX", ""},    // vmadd
    {"101011 - ----- -----", "VX", ""},    // vnmsub
    {"101101 - ----- -----", "VX", ""},    // vmacc
    {"101111 - ----- -----", "VX", ""},    // vnmsac
    {"110--- - ----- -----", "VX", ""},    // vwaddu, vwadd, vwsubu, vwsub, and with .w
    {"111000 - ----- -----", "VX", ""},    // vwmulu
    {"111010 - ----- -----", "VX", ""},    // vwmulsu
    {"111011 - ----- -----", "VX", ""},    // vwmul
    {"111100 - ----- -----", "VX", ""},    // vwmaccu
    {"111101 - ----- -----", "VX", ""},    // vwmacc
    {"111110 - ----- -----", "X", ""},     // vwmaccus
    {"111111 - ----- -----", "VX", ""},    // vwmaccsu
};
static const VInsn kFloat[] = {        // OPFVV, OPFVF
    {"000000 - ----- -----", "VF", ""},    // vfadd
    {"000001 - ----- -----", "V", ""},     // vfredusum
    {"000010 - ----- -----", "VF", ""},    // vfsub
    {"000011 - ----- -----", "V", ""},     // vfredosum
    {"000100 - ----- -----", "VF", ""},    // vfmin
    {"000101 - ----- -----", "V", ""},     // vfredmin
    {"000110 - ----- -----", "VF", ""},    // vfmax
    {"000111 - ----- -----", "V", ""},     // vfredmax
    {"001000 - ----- -----", "VF", ""},    // vfsgnj
    {"001001 - ----- -----", "VF", ""},    // vfsgnjn
    {"001010 - ----- -----", "VF", ""},    // vfsgnjx
    {"001110 - ----- -----", "F", ""},     // vfslide1up
    {"001111 - ----- -----", "F", ""},     // vfslide1down
    {"010000 1 ----- 00000", "V", "D"},    // vfmv.f.s
    {"010000 1 00000 -----", "F", ""},     // vfmv.s.f
    {"010010 - ----- 000--", "V", ""},     // vfcvt.xu.f, x.f, f.xu, f.x
    {"010010 - ----- 0011-", "V", ""},     // vfcvt.rtz.xu.f, rtz.x.f
    {"010010 - ----- 010--", "V", ""},     // vfwcvt.xu.f, x.f, f.xu, f.x
    {"010010 - ----- 01100", "V", ""},     // vfwcvt.f.f
    {"010010 - ----- 0111-", "V", ""},     // vfwcvt.rtz.xu.f, rtz.x.f
    {"010010 - ----- 100--", "V", ""},     // vfncvt.xu.f, x.f, f.xu, f.x
    {"010010 - ----- 1010-", "V", ""},     // vfncvt.f.f, rod.f.f
    {"010010 - ----- 1011-", "V", ""},     // vfncvt.rtz.xu.f, rtz.x.f
    {"010011 - ----- 00000", "V", ""},     // vfsqrt
    {"010011 - ----- 00100", "V", ""},     // vfrsqrt7
    {"010011 - ----- 00101", "V", ""},     // vfrec7
    {"010011 - ----- 10000", "V", ""},     // vfclass
    {"010111 0 ----- -----", "F", ""},     // vfmerge
    {"010111 1 00000 -----", "F", ""},     // vfmv.v.f
    {"011000 - ----- -----", "VF", ""},    // vmfeq
    {"011001 - ----- -----", "VF", ""},    // vmfle
    {"011011 - ----- -----", "VF", ""},    // vmflt
    {"011100 - ----- -----", "VF", ""},    // vmfne
    {"011101 - ----- -----", "F", ""},     // vmfgt
    {"011111 - ----- -----", "F", ""},     // vmfge
    {"100000 - ----- -----", "VF", ""},    // vfdiv
    {"100001 - ----- -----", "F", ""},     // vfrdiv
    {"100100 - ----- -----", "VF", ""},    // vfmul
    {"100111 - ----- -----", "F", ""},     // vfrsub
    {"101--- - ----- -----", "VF", ""},    // vfmadd, nmadd, msub, nmsub, macc, nmacc, msac, nmsac
    {"110000 - ----- -----", "VF", ""},    // vfwadd
    {"110001 - ----- -----", "V", ""},     // vfwredusum
    {"110010 - ----- -----", "VF", ""},    // vfwsub
    {"110011 - ----- -----", "V", ""},     // vfwredosum
    {"110100 - ----- -----", "VF", ""},    // vfwadd.w
    {"110110 - ----- -----", "VF", ""},    // vfwsub.w
    {"111000 - ----- -----", "VF", ""},    // vfwmul
    {"1111-- - ----- -----", "VF", ""},    // vfwmacc, nmacc, msac, nmsac
};

// The manual reserves these, too: loads and stores with a mask that have none.
// slop_decoder takes them, and so does this one. They trap later, in slop_vlegal,
// which the head needs, too. If the decoder learns to trap, the line here has to go.
static std::vector<Insn> reserved = {
    {"0000000 01011 ----- 000 ----- 0000111", kHead, 0, "1zv"},        // VLM, VSM with a mask
    {"0000000 01011 ----- 000 ----- 0100111", kHead, 0, "1zvm"},
};

// ---- The list, 16 bits ----
// imm: which bit of the immediate is in each bit of the instruction, from the
// first of these positions down, as printed; -1 for a bit of something else. If
// the highest one is the sign, it is extended. rd, rs1, rs2: a number, or where
// it is: A bits 11 to 7, B 6 to 2, C 9 to 7 and D 4 to 2 (these are x8 to x15).
enum Format { R, I, S, B, U, J };
struct Short {
  const char* bits;
  uint32_t insn;                  // the long one without its operands,
  Format format;                  // and where they go
  int rd, rs1, rs2;
  std::vector<int> imm;           // the first number is the position
  bool sign;
  const char* not_if;             // "0": reserved if the immediate is 0. "d": if rd (or rs1) is x0
};
constexpr int fA = -1, fB = -2, fC = -3, fD = -4;
static const Short kShorts[] = {
    // Quadrant 0
    {"000 -------- --- 00", 0x00000013, I, fD, 2, 0, {12, 5, 4, 9, 8, 7, 6, 2, 3}, false, "0"},  // C.ADDI4SPN
    {"001 --- --- -- --- 00", 0x00003007, I, fD, fC, 0, {12, 5, 4, 3, -1, -1, -1, 7, 6}, false, ""},  // C.FLD
    {"010 --- --- -- --- 00", 0x00002003, I, fD, fC, 0, {12, 5, 4, 3, -1, -1, -1, 2, 6}, false, ""},  // C.LW
    {"011 --- --- -- --- 00", 0x00003003, I, fD, fC, 0, {12, 5, 4, 3, -1, -1, -1, 7, 6}, false, ""},  // C.LD
    {"100 000 --- -- --- 00", 0x00004003, I, fD, fC, 0, {6, 0, 1}, false, ""},                    // C.LBU
    {"100 001 --- 0- --- 00", 0x00005003, I, fD, fC, 0, {5, 1}, false, ""},                       // C.LHU
    {"100 001 --- 1- --- 00", 0x00001003, I, fD, fC, 0, {5, 1}, false, ""},                       // C.LH
    {"100 010 --- -- --- 00", 0x00000023, S, 0, fC, fD, {6, 0, 1}, false, ""},                    // C.SB
    {"100 011 --- 0- --- 00", 0x00001023, S, 0, fC, fD, {5, 1}, false, ""},                       // C.SH
    {"101 --- --- -- --- 00", 0x00003027, S, 0, fC, fD, {12, 5, 4, 3, -1, -1, -1, 7, 6}, false, ""},  // C.FSD
    {"110 --- --- -- --- 00", 0x00002023, S, 0, fC, fD, {12, 5, 4, 3, -1, -1, -1, 2, 6}, false, ""},  // C.SW
    {"111 --- --- -- --- 00", 0x00003023, S, 0, fC, fD, {12, 5, 4, 3, -1, -1, -1, 7, 6}, false, ""},  // C.SD
    // Quadrant 1
    {"000 - ----- ----- 01", 0x00000013, I, fA, fA, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, true, ""},  // C.ADDI, C.NOP
    {"001 - ----- ----- 01", 0x0000001b, I, fA, fA, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, true, "d"},  // C.ADDIW
    {"010 - ----- ----- 01", 0x00000013, I, fA, 0, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, true, ""},  // C.LI
    {"011 - 00010 ----- 01", 0x00000013, I, 2, 2, 0, {12, 9, -1, -1, -1, -1, -1, 4, 6, 8, 7, 5}, true, "0"},  // C.ADDI16SP
    {"011 - ----- ----- 01", 0x00000037, U, fA, 0, 0, {12, 17, -1, -1, -1, -1, -1, 16, 15, 14, 13, 12}, true, "0"},  // C.LUI
    {"100 - 00 --- ----- 01", 0x00005013, I, fC, fC, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, false, ""},  // C.SRLI
    {"100 - 01 --- ----- 01", 0x40005013, I, fC, fC, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, false, ""},  // C.SRAI
    {"100 - 10 --- ----- 01", 0x00007013, I, fC, fC, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, true, ""},  // C.ANDI
    {"100 0 11 --- 00 --- 01", 0x40000033, R, fC, fC, fD, {}, false, ""},                         // C.SUB
    {"100 0 11 --- 01 --- 01", 0x00004033, R, fC, fC, fD, {}, false, ""},                         // C.XOR
    {"100 0 11 --- 10 --- 01", 0x00006033, R, fC, fC, fD, {}, false, ""},                         // C.OR
    {"100 0 11 --- 11 --- 01", 0x00007033, R, fC, fC, fD, {}, false, ""},                         // C.AND
    {"100 1 11 --- 00 --- 01", 0x4000003b, R, fC, fC, fD, {}, false, ""},                         // C.SUBW
    {"100 1 11 --- 01 --- 01", 0x0000003b, R, fC, fC, fD, {}, false, ""},                         // C.ADDW
    {"100 1 11 --- 10 --- 01", 0x02000033, R, fC, fC, fD, {}, false, ""},                         // C.MUL
    {"100 1 11 --- 11 000 01", 0x0ff07013, R, fC, fC, 0, {}, false, ""},                          // C.ZEXT.B: andi 255
    {"100 1 11 --- 11 001 01", 0x60401013, R, fC, fC, 0, {}, false, ""},                          // C.SEXT.B
    {"100 1 11 --- 11 010 01", 0x0800403b, R, fC, fC, 0, {}, false, ""},                          // C.ZEXT.H
    {"100 1 11 --- 11 011 01", 0x60501013, R, fC, fC, 0, {}, false, ""},                          // C.SEXT.H
    {"100 1 11 --- 11 100 01", 0x0800003b, R, fC, fC, 0, {}, false, ""},                          // C.ZEXT.W: add.uw x0
    {"100 1 11 --- 11 101 01", 0xfff04013, R, fC, fC, 0, {}, false, ""},                          // C.NOT: xori -1
    {"101 ----------- 01", 0x0000006f, J, 0, 0, 0, {12, 11, 4, 9, 8, 10, 6, 7, 3, 2, 1, 5}, true, ""},  // C.J
    {"110 --- --- ----- 01", 0x00000063, B, 0, fC, 0, {12, 8, 4, 3, -1, -1, -1, 7, 6, 2, 1, 5}, true, ""},  // C.BEQZ
    {"111 --- --- ----- 01", 0x00001063, B, 0, fC, 0, {12, 8, 4, 3, -1, -1, -1, 7, 6, 2, 1, 5}, true, ""},  // C.BNEZ
    // Quadrant 2
    {"000 - ----- ----- 10", 0x00001013, I, fA, fA, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 1, 0}, false, ""},  // C.SLLI
    {"001 - ----- ----- 10", 0x00003007, I, fA, 2, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 8, 7, 6}, false, ""},  // C.FLDSP
    {"010 - ----- ----- 10", 0x00002003, I, fA, 2, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 2, 7, 6}, false, "d"},  // C.LWSP
    {"011 - ----- ----- 10", 0x00003003, I, fA, 2, 0, {12, 5, -1, -1, -1, -1, -1, 4, 3, 8, 7, 6}, false, "d"},  // C.LDSP
    {"100 1 00000 00000 10", 0x00100073, R, 0, 0, 0, {}, false, ""},                              // C.EBREAK
    {"100 0 ----- 00000 10", 0x00000067, R, 0, fA, 0, {}, false, "d"},                            // C.JR
    {"100 1 ----- 00000 10", 0x00000067, R, 1, fA, 0, {}, false, ""},                             // C.JALR
    {"100 0 ----- ----- 10", 0x00000033, R, fA, 0, fB, {}, false, ""},                            // C.MV
    {"100 1 ----- ----- 10", 0x00000033, R, fA, fA, fB, {}, false, ""},                           // C.ADD
    {"101 ------ ----- 10", 0x00003027, S, 0, 2, fB, {12, 5, 4, 3, 8, 7, 6}, false, ""},          // C.FSDSP
    {"110 ------ ----- 10", 0x00002023, S, 0, 2, fB, {12, 5, 4, 3, 2, 7, 6}, false, ""},          // C.SWSP
    {"111 ------ ----- 10", 0x00003023, S, 0, 2, fB, {12, 5, 4, 3, 8, 7, 6}, false, ""},          // C.SDSP
};

static uint64_t Sext(uint64_t v, int bits) { return uint64_t(int64_t(v << (64 - bits)) >> (64 - bits)); }
static uint32_t Field(uint32_t v, int hi, int lo) { return v >> lo & ((1u << (hi - lo + 1)) - 1); }

static void Parse(const char* bits, int width, uint32_t* mask, uint32_t* match) {
  int n = 0;
  for (const char* p = bits; *p; p++) {
    if (*p == ' ') continue;
    *mask = *mask << 1 | (*p != '-');
    *match = *match << 1 | (*p == '1');
    n++;
  }
  if (n != width) {
    std::printf("FAIL: %d bits in \"%s\"\n", n, bits);
    std::exit(1);
  }
}

static std::vector<const Insn*> by_opcode[32][8];   // and funct3
static std::vector<uint32_t> longs;                 // each short one as a long one, 0: there is none

static uint32_t Immediate(Format f, uint32_t v) {
  switch (f) {
    case R: return 0;
    case I: return v << 20;
    case S: return Field(v, 11, 5) << 25 | Field(v, 4, 0) << 7;
    case B: return Field(v, 12, 12) << 31 | Field(v, 10, 5) << 25 | Field(v, 4, 1) << 8 | Field(v, 11, 11) << 7;
    case U: return v & 0xfffff000;
    case J: return Field(v, 20, 20) << 31 | Field(v, 10, 1) << 21 | Field(v, 11, 11) << 20 | Field(v, 19, 12) << 12;
  }
  return 0;
}
static uint32_t Lengthen(uint32_t c) {
  for (const Short& s : kShorts) {
    uint32_t mask = 0, match = 0;
    Parse(s.bits, 16, &mask, &match);
    if ((c & mask) != match) continue;
    const auto reg = [&](int from) {
      switch (from) {
        case fA: return Field(c, 11, 7);
        case fB: return Field(c, 6, 2);
        case fC: return 8 + Field(c, 9, 7);
        case fD: return 8 + Field(c, 4, 2);
        default: return uint32_t(from);
      }
    };
    uint64_t v = 0;
    int top = 0;
    for (size_t i = 1; i < s.imm.size(); i++) {
      if (s.imm[i] < 0) continue;
      top = std::max(top, s.imm[i]);
      v |= uint64_t(c >> (s.imm[0] + 1 - int(i)) & 1) << s.imm[i];
    }
    if (s.sign) v = Sext(v, top + 1);
    if (s.not_if[0] == '0' && v == 0) return 0;
    if (s.not_if[0] == 'd' && Field(c, 11, 7) == 0) return 0;
    return s.insn | Immediate(s.format, uint32_t(v)) | reg(s.rs2) << 20 | reg(s.rs1) << 15 | reg(s.rd) << 7;
  }
  return 0;
}

static void ReadManual() {
  const auto vector = [](const VInsn& v, const char* f3, char form, const char* has) {
    if (std::string(v.forms).find(form) != std::string::npos)
      listing.push_back({std::string(v.bits) + f3 + "-----1010111", kHead, 0, std::string("v") + v.has + has});
  };
  for (const VInsn& v : kInteger) {
    vector(v, "000", 'V', "");
    vector(v, "100", 'X', "1");
    vector(v, "011", 'I', "");
  }
  for (const VInsn& v : kMultiply) {
    vector(v, "010", 'V', "");
    vector(v, "110", 'X', "1");
  }
  for (const VInsn& v : kFloat) {
    vector(v, "001", 'V', "f");
    vector(v, "101", 'F', "a");
  }
  // VL1RE to VL8RE and VS1R to VS8R with a mask.
  for (const char* nf : {"000", "001", "011", "111"})
    for (const char* width : {"000", "101", "11-"}) {
      const std::string low = std::string(" 01000 ----- ") + width + " ----- 0";
      reserved.push_back({std::string(nf) + "0000" + low + "000111", kHead, 0, "1zv"});
      if (width[0] == '0') reserved.push_back({std::string(nf) + "0000" + low + "100111", kHead, 0, "1zvm"});
    }
  listing.insert(listing.end(), reserved.begin(), reserved.end());  // the first one that fits counts
  for (Insn& x : listing) Parse(x.bits.c_str(), 32, &x.mask, &x.match);
  for (const Insn& x : listing)
    for (uint32_t f3 = 0; f3 < 8; f3++)
      if (((x.match ^ f3 << 12) & x.mask & 0x7000) == 0) by_opcode[Field(x.match, 6, 2)][f3].push_back(&x);
  for (uint32_t c = 0; c < 0x10000; c++) longs.push_back((c & 3) == 3 ? 0 : Lengthen(c));
}

static const Insn* Find(uint32_t insn) {
  if ((insn & 3) != 3) return nullptr;
  for (const Insn* x : by_opcode[Field(insn, 6, 2)][Field(insn, 14, 12)])
    if ((insn & x->mask) == x->match && !(x->Has("r") && (Field(insn, 14, 12) == 5 || Field(insn, 14, 12) == 6)))
      return x;
  return nullptr;
}

// ---- What fetch gives, and what decode has to make of it ----
struct Fetched {
  uint32_t bits = 0;              // as in memory
  uint64_t pc = 0;
  bool pred = false;
  uint64_t ptgt = 0;
  int branch = 0;
  bool fault = false, page = false;
  uint64_t addr = 0;
  bool half() const { return (bits & 3) != 3; }
  uint32_t insn() const { return half() ? longs[bits & 0xffff] : bits; }
  uint64_t behind() const { return pc + (half() ? 2 : 4); }
};
struct Want {
  Fetched from;
  const Insn* is = nullptr;       // null: a fault, or no such instruction
  Unit unit = kStop;
  int op = 0;
  bool bars = false, safe = false, both = false, writes = false, alone = false;
};
// vset* with its type in the instruction. An ALU makes the smaller one of rs1 and VLMAX, and if there is
// no rs1, this constant is the new vl. 0: no such type.
static bool HasType(uint32_t insn) { return (insn & 0x707F) == 0x7057 && insn >> 30 != 2; }
static uint64_t ConstantVl(uint32_t insn) {
  const bool immediate = insn >> 31;
  const uint32_t vtype = immediate ? Field(insn, 29, 20) : Field(insn, 30, 20);
  static const int kEighths[8] = {8, 16, 32, 64, 0, 1, 2, 4};           // of a register: LMUL
  const int group = 512 * kEighths[vtype & 7] / 8, sew = 8 << (vtype >> 3 & 7);
  if (vtype >> 8 || sew > 64 || group == 0) return 0;
  const uint64_t vlmax = uint64_t(group / sew), wants = Field(insn, 19, 15);
  return immediate && wants < vlmax ? wants : vlmax;
}
static Want Means(const Fetched& x, bool fs, bool vs, unsigned slower) {
  Want w;
  w.from = x;
  if (x.fault) {
    w.op = x.page ? kPageFault : kAccessFault;
    return w;
  }
  const uint32_t insn = x.insn();
  w.is = Find(insn);
  if (w.is && ((w.is->Has("Dabcf") && !fs) || (w.is->Has("v") && !vs))) w.is = nullptr;
  if (!w.is) return w;
  w.unit = w.is->unit;
  w.op = w.is->op;
  w.writes = w.is->Has("D") || (w.is->Has("d") && Field(insn, 11, 7) != 0);
  w.bars = w.unit == kHead && w.is->Has("m") && (insn & 0xF800007F) != 0x1000002F;  // LR
  w.safe = w.unit == kHead && (insn & 0x707F) == 0x7057;  // vset*
  w.both = w.safe && HasType(insn) && (w.writes || (insn >> 31 == 0 && Field(insn, 19, 15) != 0));
  if ((w.unit == kAlu || w.unit == kSlow) && !w.writes) w.unit = kNone;
  if ((insn & 0x7f) == 0x73 && (insn & 0x3000)) {           // CSR instructions
    // Behind these rename stays open: sstatus, sie, stvec, sscratch, sepc, scause, stval, sip,
    // the same of machine mode, and time.
    static const std::set<uint32_t> kOpen = {0x100, 0x104, 0x105, 0x140, 0x141, 0x142, 0x143, 0x144,
                                             0x300, 0x304, 0x305, 0x340, 0x341, 0x342, 0x343, 0x344, 0xc01};
    const uint32_t number = insn >> 20, f3 = Field(insn, 14, 12), from = Field(insn, 19, 15);
    if (kOpen.count(number)) {
      w.unit = kHead;
      w.op = f3;
    }
    // Loads and stores wait for one that may change more of mstatus than its low five bits.
    if (number == 0x100 || number == 0x300) w.bars = f3 == 1 || f3 == 5 || (f3 < 4 && from != 0);
  }
  if ((insn & 0x707f) == 0x000f) {                          // FENCE fm, pred, succ
    const bool store_before_load = Field(insn, 24, 24) && Field(insn, 21, 21);
    const bool devices = Field(insn, 27, 26) || Field(insn, 23, 22);  // FENCE.TSO has none
    if (store_before_load && devices) {
      w.unit = kHead;
      w.bars = true;
    }
  }
  if (w.unit == kLoad || w.unit == kStore) {
    const unsigned to_head = w.is->Has("Db") ? sFp : w.unit == kLoad ? sLoad : sStore;
    if (slower & to_head) {
      w.unit = kHead;
      w.bars = true;
    }
  }
  switch (w.unit) {
    case kAlu: case kNone: w.alone = slower & sAlu; break;
    case kBranch: w.alone = slower & sBranch; break;
    case kSlow: w.alone = slower & sSlow; break;
    case kHead: w.alone = slower & sHead; break;
    default: break;
  }
  return w;
}

static Vslop_ooo_decode_top* dut;
static long vsets[2][2];          // vsetvli, vsetivli; with a type that there is, and that there is not

static void Compare(int l, const Want& w) {
  const auto got = [l](int field) {
    return Get(dut->dec_o, l * DecLsb(-1) + DecLsb(field), kDecBits[field]);
  };
  const Fetched& x = w.from;
  const long before = fails;
  Check("unit", l, got(dUnit), uint64_t(w.unit));
  Check("bars", l, got(dBars), w.bars);
  Check("safe", l, got(dSafe), w.safe);
  Check("alu", l, got(dAlu), w.both || w.unit == kAlu || w.unit == kBranch);
  Check("writes", l, got(dWrites), w.writes);
  Check("pc", l, got(dPc), x.pc);
  Check("ctrl_o.valid", l, Get(dut->ctrl_o, l * kCtrl + kCtrlValid, 1), w.is != nullptr);
  if (w.unit != kNone && (w.unit != kHead || w.is->unit != kHead)) Check("op", l, got(dOp), uint64_t(w.op));
  if (!w.is) {
    for (int f : {dUses1, dUses2, dUses3}) Check("uses", l, got(f), 0);
    if (x.fault) Check("address of the fault", l, got(dKonst), x.addr);
    else Check("insn, illegal", l, got(dInsn), x.half() ? x.bits & 0xffff : x.bits);
  } else {
    const Insn& is = *w.is;
    const uint32_t insn = x.insn();
    const uint32_t rd = Field(insn, 11, 7), rs1 = Field(insn, 19, 15), rs2 = Field(insn, 24, 20);
    Check("half", l, got(dHalf), x.half());
    Check("insn", l, got(dInsn), insn);
    Check("uses1", l, got(dUses1), is.Has("a") || (is.Has("1") && rs1 != 0));
    Check("uses2", l, got(dUses2), is.Has("b") || (is.Has("2") && rs2 != 0));
    Check("uses3", l, got(dUses3), is.Has("c"));
    if (is.Has("1a")) {
      Check("rs1", l, got(dRs1), rs1);
      Check("fp1", l, got(dFp1), is.Has("a"));
    }
    if (is.Has("2b")) {
      Check("rs2", l, got(dRs2), rs2);
      Check("fp2", l, got(dFp2), is.Has("b"));
    }
    if (is.Has("c")) Check("rs3", l, got(dRs3), insn >> 27);
    if (w.writes) {
      Check("rd", l, got(dRd), rd);
      Check("fpd", l, got(dFpd), is.Has("D"));
    }
    const uint64_t imm_u = Sext(insn & 0xfffff000, 32);
    const uint64_t imm_s = Sext(Field(insn, 31, 25) << 5 | rd, 12), imm_i = Sext(insn >> 20, 12);
    if (w.unit == kAlu || w.unit == kSlow || w.unit == kBranch) Check("use_konst", l, got(dUseKonst), is.Has("iupn"));
    if (is.Has("iupn"))
      Check("konst", l, got(dKonst), is.Has("i") ? imm_i : is.Has("u") ? imm_u : is.Has("p") ? x.pc + imm_u : x.behind());
    if (w.safe && HasType(insn)) {
      Check("vl or VLMAX", l, got(dKonst), ConstantVl(insn));
      if (w.both) Check("op for vl", l, got(dOp), insn >> 31 || rs1 == 0 ? COPY_B : MINU);
      if (w.both) Check("use_konst for vl", l, got(dUseKonst), 1);
      vsets[insn >> 31][ConstantVl(insn) == 0]++;
    }
    if (is.Has("osz")) Check("offset", l, got(dOffset), (is.Has("o") ? imm_i : is.Has("s") ? imm_s : 0) & 0xfff);
    if (w.unit == kBranch) {
      const uint64_t imm_b = Sext(Field(insn, 31, 31) << 12 | Field(insn, 7, 7) << 11 | Field(insn, 30, 25) << 5 |
                                      Field(insn, 11, 8) << 1, 13);
      const bool jalr = is.Has("o");
      Check("branch", l, got(dBranch), uint64_t(x.branch));
      Check("target", l, got(dTarget), jalr ? (x.pred ? x.ptgt : x.behind()) : (x.pred ? x.behind() : x.pc + imm_b));
      if (!jalr) Check("taken", l, got(dTaken), x.pred);
    }
  }
  if (fails != before && fails < 15)
    std::printf("  of %08x at %llx\n", x.bits, (unsigned long long)x.pc);
}

// ---- Fetch, rename and commit around it ----
struct Mix {                      // chances in percent
  int give, pair;                 // fetch has a group, of two
  int take;                       // rename takes an instruction
  int retire;                     // an instruction leaves the window
  int fault, flush, resolve;
  int slower;                     // one of the classes is made slow
  int take_back;                  // fetch says that the last group was a mistake
};
constexpr Mix kFast = {100, 100, 100, 100, 0, 0, 0, 0, 0};

struct Inputs {
  std::vector<Fetched> group;
  int take = 0;
  bool alone = false;             // from rename
  bool take_back = false;
  bool flush = false, steer = false, resolve = false, redirect = false;
  uint64_t steer_pc = 0;
  unsigned fs = 1, vs = 1, slower = 0;
  bool Drops() const { return flush ? steer : resolve && redirect; }
};

struct Model {
  std::vector<Fetched> came;            // the group that is decoded now
  std::deque<std::deque<Want>> rows;    // up to two decoded ones, none of them empty
  bool behind = false;                  // the last one that went has to run alone
  bool Room() const { return came.empty() || rows.size() < 2; }
  bool Empty() const { return came.empty() && rows.empty(); }
  std::vector<Want> Oldest() const {
    std::vector<Want> v;
    for (const auto& row : rows)
      for (const Want& w : row)
        if (v.size() < 2) v.push_back(w);
    return v;
  }
  // How many rename sees.
  int Shown(bool alone) const {
    const std::vector<Want> v = Oldest();
    if (v.empty()) return 0;
    if (behind || v[0].alone) return alone;
    return v.size() == 2 && !v[1].alone ? 2 : 1;
  }
  void Step(const Inputs& in) {
    const bool room = Room(), moves = rows.size() < 2;
    if (in.take_back) came.clear();
    for (int i = 0; i < in.take; i++) {
      behind = rows.front().front().alone;
      rows.front().pop_front();
      if (rows.front().empty()) rows.pop_front();
    }
    if (moves && !came.empty()) {
      std::deque<Want> row;
      for (const Fetched& x : came) row.push_back(Means(x, in.fs, in.vs, in.slower));
      rows.push_back(row);
    }
    if (room) came = in.group;
    if (in.Drops()) {
      came.clear();
      rows.clear();
    }
  }
};

static uint64_t fetch_pc = 0x80000000;
static long taken = 0, by_unit[8], illegal = 0, faults[2], over_rows = 0, no_room = 0, nothing = 0;
static long dropped[2], kept = 0, resolved_late = 0, late_give = 0, late_take = 0, taken_back = 0, alone_ones = 0, left_one = 0;

// Fetch hands over the instruction at fetch_pc, and goes on.
static Fetched Give(uint32_t bits) {
  Fetched x;
  x.bits = (bits & 3) == 3 ? bits : (bits & 0xffff) | uint32_t(rng()) << 16;
  x.pc = fetch_pc;
  x.ptgt = rng() & ~uint64_t(1);
  x.branch = int(Rnd(16));
  const uint32_t insn = x.insn();
  uint64_t to = x.pc;
  bool jump = false;
  if ((insn & 0x7f) == 0x6f) {                                          // JAL
    jump = true;
    to += Sext(Field(insn, 31, 31) << 20 | Field(insn, 19, 12) << 12 | Field(insn, 20, 20) << 11 |
                   Field(insn, 30, 21) << 1, 21);
  } else if ((insn & 0x7f) == 0x63 && Field(insn, 14, 13) != 1) {       // branch
    jump = Percent(50);
    to += Sext(Field(insn, 31, 31) << 12 | Field(insn, 7, 7) << 11 | Field(insn, 30, 25) << 5 |
                   Field(insn, 11, 8) << 1, 13);
  } else if ((insn & 0x707f) == 0x67) {                                 // JALR
    jump = Percent(50);
    to = x.ptgt;
  }
  x.pred = jump;
  if (jump) x.ptgt = to;
  fetch_pc = jump ? to : x.behind();
  return x;
}

static void Drive(const Inputs& in) {
  dut->give_i = in.group.size() == 2 ? 3 : in.group.size();
  dut->fault_i = 0;
  dut->fault_page_i = rng() & 1;
  for (int l = 0; l < kLanes; l++) {
    const Fetched x = l < int(in.group.size()) ? in.group[size_t(l)] : Fetched{};
    Put(dut->bits_i, 32 * l, 32, x.bits);
    Put(dut->pc_i, 64 * l, 64, x.pc);
    Put(dut->pred_i, l, 1, x.pred);
    Put(dut->ptgt_i, 64 * l, 64, x.ptgt);
    Put(dut->branch_i, 4 * l, 4, uint64_t(x.branch));
    if (x.fault) {
      dut->fault_i = 1;
      dut->fault_page_i = x.page;
      dut->fault_addr_i = x.addr;
    }
  }
  dut->take_i = in.take == 2 ? 3 : in.take;
  dut->alone_i = in.alone;
  dut->take_back_i = in.take_back;
  dut->flush_valid_i = in.flush;
  dut->flush_steer_i = in.steer;
  dut->resolve_valid_i = in.resolve;
  dut->resolve_redirect_i = in.redirect;
  dut->steer_pc_i = in.steer_pc;
  dut->fs_i = in.fs;
  dut->vs_i = in.vs;
  dut->slower_i = CData(in.slower | Rnd(2) << 7);
}

// The instructions of source go through, until it has no more or cycles have passed.
using Source = std::function<bool(uint32_t*)>;
static void Run(const Mix& mix, const Source& source, unsigned fs, unsigned vs, long cycles) {
  Model m;
  Inputs in;
  in.fs = fs;
  in.vs = vs;
  dut->rst_ni = 0;
  Drive(in);
  Clock(dut);
  Clock(dut);
  dut->rst_ni = 1;
  int window = 0;                 // what went to rename and has not left it
  bool window_alone = false;      // one of them has to be alone
  bool more = true;
  for (long i = 0; i < cycles && (more || !m.Empty()); i++) {
    // This cycle.
    const int shown = m.Shown(in.alone);
    const std::vector<Want> oldest = m.Oldest();
    Check("room_o", 0, dut->room_o, m.Room());
    Check("empty_o", 0, dut->empty_o, in.take_back ? m.rows.empty() : m.Empty());
    for (int l = 0; l < kLanes; l++) {
      Check("valid", l, Get(dut->dec_o, l * DecLsb(-1) + DecLsb(dValid), 1), l < shown);
      if (l < shown) Compare(l, oldest[size_t(l)]);
    }
    for (int l = 0; l < in.take; l++) {
      const Want& w = oldest[size_t(l)];
      taken++;
      by_unit[w.unit]++;
      if (w.from.fault) faults[w.from.page]++;
      else if (!w.is) illegal++;
      else w.is->times++;
      // Whoever has to be alone is, whatever the model says.
      Check("nobody else in the window", l, (w.alone || window_alone) && window > 0, 0);
      alone_ones += w.alone;
      window_alone = w.alone;
      window++;
    }
    over_rows += in.take == 2 && m.rows.front().size() == 1;
    left_one += in.take == 1 && shown == 2;
    no_room += !m.Room();
    nothing += m.Empty();
    if (!m.Empty()) {
      if (in.Drops()) dropped[in.flush]++;
      kept += in.flush && !in.steer;
      resolved_late += in.flush && !in.steer && in.resolve && in.redirect;
      late_give += in.Drops() && !in.group.empty();
      late_take += in.Drops() && in.take;
    }
    const bool was_empty = window == 0 && shown == 0;
    m.Step(in);

    // What acts in the next one.
    Inputs next;
    next.alone = was_empty;
    next.fs = fs < 4 ? fs : Rnd(4);
    next.vs = vs < 4 ? vs : Rnd(4);
    while (Percent(unsigned(mix.slower)) && next.slower != 127) next.slower |= 1u << Rnd(7);
    next.flush = Percent(unsigned(mix.flush));
    next.steer = Percent(50);
    next.resolve = Percent(unsigned(mix.resolve));
    next.redirect = Percent(50);
    next.steer_pc = rng() & ~uint64_t(1);
    if (!next.flush)              // rename is closed then
      while (next.take < m.Shown(next.alone) && Percent(unsigned(mix.take))) next.take++;
    if (!m.came.empty() && !in.group.empty() && Percent(unsigned(mix.take_back))) {
      next.take_back = true;
      fetch_pc = m.came.front().pc;
      taken_back++;
    }
    if (more && m.Room() && Percent(unsigned(mix.give))) {
      if (Percent(unsigned(mix.fault))) {
        Fetched x;
        x.pc = fetch_pc;
        x.bits = uint32_t(rng());
        x.fault = true;
        x.page = Percent(50);
        x.addr = rng();
        next.group.push_back(x);
        fetch_pc = rng() & ~uint64_t(1);     // where it goes on is its own affair
      } else {
        const int n = Percent(unsigned(mix.pair)) ? 2 : 1;
        uint32_t bits;
        while (int(next.group.size()) < n && (more = source(&bits))) next.group.push_back(Give(bits));
      }
    }
    if (next.Drops()) fetch_pc = next.steer_pc;
    while (window > 0 && Percent(unsigned(mix.retire))) window--;
    if (window == 0) window_alone = false;
    Drive(next);
    Clock(dut);
    in = next;
  }
  if (cycles > 1000000 || !more) Check("all came through", 0, !more && m.Empty(), 1);
}

// All long encodings of these opcodes, as far as funct3, funct7 and rs2 go.
// lane 1 first: one more in front, so that each goes through the other lane.
enum Registers { kZero, kSome, kZeroRd, kZeroRs1, kEveryRs1 };
static void Sweep(const std::vector<uint32_t>& opcodes, Registers r, bool other_lane, unsigned fs, unsigned vs) {
  size_t op = 0;
  uint32_t n = 0;
  bool first = other_lane;
  const uint32_t end = r == kEveryRs1 ? 1u << 20 : 1u << 15;
  Run(kFast, [&](uint32_t* bits) {
    if (first) {
      first = false;
      *bits = 0x13;
      return true;
    }
    if (op == opcodes.size()) return false;
    const uint32_t rd = r == kZero || r == kZeroRd ? 0 : 1 + uint32_t(Rnd(31));
    const uint32_t rs1 = r == kEveryRs1 ? n >> 15 : r == kZero || r == kZeroRs1 ? 0 : 1 + uint32_t(Rnd(31));
    *bits = Field(n, 14, 8) << 25 | Field(n, 7, 3) << 20 | rs1 << 15 | Field(n, 2, 0) << 12 | rd << 7 |
            opcodes[op] << 2 | 3;
    if (++n == end) {
      n = 0;
      op++;
    }
    return true;
  }, fs, vs, 40000000);
}
static void SweepShorts(bool other_lane, unsigned fs) {
  uint32_t n = 0;
  bool first = other_lane;
  Run(kFast, [&](uint32_t* bits) {
    if (first) {
      first = false;
      *bits = 0x13;
      return true;
    }
    while (n < 0x10000 && (n & 3) == 3) n++;
    *bits = n++;
    return *bits < 0x10000;
  }, fs, 1, 200000);
}

static bool AnyInsn(uint32_t* bits) {
  if (Percent(60)) {
    const Insn& x = listing[Rnd(listing.size())];
    *bits = (uint32_t(rng()) & ~x.mask) | x.match;
  } else {
    *bits = uint32_t(rng());
    if (Percent(50)) *bits = (*bits & ~0x7fu) | (Percent(50) ? 0x63 : 0x6f);  // branches and jumps
  }
  return true;
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  dut = new Vslop_ooo_decode_top{&context};
  ReadManual();
  std::vector<uint32_t> all, floats = {1, 9, 16, 17, 18, 19, 20, 21};
  for (uint32_t op = 0; op < 32; op++) all.push_back(op);
  for (const bool other_lane : {false, true}) {
    for (const unsigned fs : {0, 1}) SweepShorts(other_lane, fs);
    for (const Registers r : {kZero, kSome, kZeroRd, kZeroRs1}) Sweep(all, r, other_lane, 1, 1);
    Sweep({21, 28}, kEveryRs1, other_lane, 2, 3);
    for (unsigned off = 0; off < 3; off++) Sweep(floats, kSome, other_lane, off & 1, off >> 1);
  }
  std::printf("  %ld instructions one after the other\n", taken);
  const Mix mixes[] = {
      {90, 80, 70, 40, 2, 3, 10, 5, 10},     // everything
      {100, 100, 100, 50, 0, 0, 0, 0, 0},    // full speed
      {100, 80, 40, 40, 1, 1, 2, 0, 30},     // rename takes little
      {30, 60, 90, 40, 1, 2, 5, 0, 50},      // fetch gives little
      {100, 90, 80, 40, 2, 50, 50, 5, 20},   // a flush or a branch in most cycles
      {100, 90, 95, 30, 2, 2, 5, 60, 5},     // most run alone
  };
  for (const Mix& mix : mixes) Run(mix, AnyInsn, 4, 4, 60000);
  for (const Insn& x : listing) {
    checks++;
    if (x.times == 0 && fails++ < 15) std::printf("FAIL: %s never came\n", x.bits.c_str());
  }
  const char* const units[] = {"for an ALU", "branches and JALR", "for the slow units", "loads", "stores",
                               "for the head", "stops", "with nothing to do"};
  for (int u = 0; u < 8; u++) Happened(units[u], by_unit[u]);
  Happened("vsetvli with a type that there is", vsets[0][0]);
  Happened("vsetvli with one that there is not", vsets[0][1]);
  Happened("vsetivli with a type that there is", vsets[1][0]);
  Happened("vsetivli with one that there is not", vsets[1][1]);
  Happened("illegal ones", illegal);
  Happened("access faults", faults[0]);
  Happened("page faults", faults[1]);
  Happened("times rename took two of two groups", over_rows);
  Happened("times it took one and left one", left_one);
  Happened("cycles without room", no_room);
  Happened("cycles with nothing here", nothing);
  Happened("times a wrong branch emptied it", dropped[0]);
  Happened("times a flush emptied it", dropped[1]);
  Happened("flushes that did not", kept);
  Happened("of them with a wrong branch in the same cycle", resolved_late);
  Happened("groups that came too late", late_give);
  Happened("times rename took something in such a cycle", late_take);
  Happened("groups that fetch took back", taken_back);
  Happened("instructions that ran alone", alone_ones);
  return Finish(dut, "decode");
}
