// Prints pipe53_page_rand_<seed>_directed.S; kAbout says what it tests.
#include <algorithm>

#include "gen_page.h"
#include "gen_random.h"

namespace {

const char kAbout[] = R"(// Random instruction blocks cut by a code-page boundary, run in M (bare,
// the reference) and S (Sv39, identity-mapped 4K pages), and compared
// register for register. Each block is a random mix of ALU/Zb*/Zicond, M
// (multi-cycle), loads and stores (two data pages per block), pointer
// chases (an address from a load), AMOs, LR/SC, FP (multi-cycle, dynamic
// rounding, flags), CSR (sscratch, fflags, frm), vector (arithmetic,
// loads/stores, indexed, vmv.x.s), forward branches and calls,
// FENCE.I/SFENCE.VMA/WFI and RVC forms; its first part ends a code page
// and the rest starts the next one, at a random instruction (sometimes
// with a 32-bit instruction straddling the boundary). With FPGA_TIMING the
// translated fetch reloads the fetch page register there (+1 cycle) and
// cold blocks (SFENCE.VMA first, one in three) walk for fetch and data, so
// the bubbles land at random points of random dependence chains.
//
// Data: 16 pages from 0x300000, the first 2 KiB of each initialized; every
// 8th doubleword is a pointer to another such doubleword, the others are
// values (stores never hit pointers). Each block stores x11-x17, x28-x31,
// f1-f4, its instret delta (drained reads, exact) and v1, v2; S must equal
// M (the instret delta is not compared for the block an interrupt landed
// in: the test is interrupt-transparent and also runs with
// --irq-timer-after sweeps).
// Exit store 0 = pass; else (mode << 16) | (block + 1) (+ 0x8000 when
// only the instret delta differs), mode 1 = S, 2 = U; 0xE000 | mcause
// on an unexpected trap; 0xF000 | mode if a run stored too few results.
//
// With --user the modes are M, S and U (its own table, with U pages), and
// the blocks have no sscratch, SFENCE.VMA, WFI or cold start.
//
// Usage: gen_page_rand VECTOR SEED BLOCKS [--user])";

bool user_mode;
const Code kPool = {"a1", "a2", "a3", "a4", "a5", "a6", "a7", "t3", "t4", "t5", "t6"};  // integer registers

// ---- random choices ------------------------------------------------------
int between(int first, int last) { return first + below(last - first + 1); }
const string& one_of(const Code& list) { return list[below(static_cast<int>(list.size()))]; }

const Code& registers(char kind) {
  static const Code kCompressed = {"a1", "a2", "a3", "a4", "a5"}, kBase = {"s1", "s5"},
                    kFp = {"f1", "f2", "f3", "f4", "f5", "f6", "f7"},
                    kVd = {"v1", "v2", "v3", "v5"},  // v4 holds the indices
                    kVs = {"v1", "v2", "v3", "v4", "v5"};
  switch (kind) {
    case 'r': return kPool;
    case 'c': return kCompressed;
    case 'b': return kBase;
    case 'f': return kFp;
    case 'd': return kVd;
    default: return kVs;  // $v
  }
}

// The pattern with random choices put in, from left to right: {a|b|c} is one
// of these, {1..9} one of these numbers, and $x one of registers('x').
template <class... T>
string draw(const T&... parts) {
  const string pattern = cat(parts...);
  string text;
  for (size_t i = 0; i < pattern.size(); ++i) {
    if (pattern[i] == '$') {
      text += one_of(registers(pattern[++i]));
    } else if (pattern[i] == '{') {
      const size_t end = pattern.find('}', i);
      const string choices = pattern.substr(i + 1, end - i - 1);
      const size_t dots = choices.find("..");
      if (dots == string::npos) {
        Code words;
        std::istringstream list(choices);
        for (string word; std::getline(list, word, '|');) words.push_back(word);
        text += one_of(words);
      } else {
        text += cat(between(std::stoi(choices), std::stoi(choices.substr(dots + 2))));
      }
      i = end;
    } else {
      text += pattern[i];
    }
  }
  return text;
}

string new_label() {
  static int count = 0;
  return cat("R", ++count);
}

// An offset into a data page for a load or store such as lw, sd or fld.
// Stores leave the pointers alone, every eighth doubleword.
int offset(const string& op, int last = 1016) {
  const size_t at = op[0] == 'f';
  const int bytes = 1 << string("bhwd").find(op[at + 1]);
  for (;;) {
    const int off = bytes * below(last / bytes + 1);
    if (op[at] == 'l' || off / 8 % 8) return off;
  }
}

// ---- the kinds of code ---------------------------------------------------
Code alu() {
  const int kind = below(6);
  const string d = draw("$r"), a = draw("$r"), b = draw("$r");
  switch (kind) {
    case 0:
      return {draw("{add|sub|xor|or|and|sll|srl|sra|slt|sltu|addw|subw|sllw|srlw|sraw} ", d, ", ", a, ", ", b)};
    case 1:
      return {draw("{addi|xori|ori|andi|slti|addiw} ", d, ", ", a, ", {-2048..2047}")};
    case 2:
      return {draw("{slli|srli|srai} ", d, ", ", a, ", {0..63}")};
    case 3:
      return {draw("{sh1add|sh2add|sh3add|andn|orn|xnor|min|max|minu|maxu|rol|ror|czero.eqz|czero.nez|"
                   "bset|bclr|binv|bext|clmul|clmulh|add.uw} ", d, ", ", a, ", ", b)};
    case 4:
      return {draw("{clz|ctz|cpop|clzw|cpopw|rev8|orc.b|sext.b|sext.h|zext.h} ", d, ", ", a)};
    default:
      return {draw("lui ", d, ", {0..1048575}")};
  }
}

Code muldiv() {
  return {draw("{mul|mulh|mulhu|mulhsu|mulw|div|divu|rem|remu|divw|divuw|remw|remuw} $r, $r, $r")};
}

Code access(const string& ops, const string& reg) {
  const string op = draw(ops), value = draw(reg);
  const int off = offset(op);
  return {draw(op, " ", value, ", ", off, "($b)")};
}
Code load() { return access("{lb|lh|lw|ld|lbu|lhu|lwu|ld}", "$r"); }
Code store() { return access("{sb|sh|sw|sd}", "$r"); }

Code chase() {
  const string pointer = draw("$r"), value = draw("$r");
  Code code = {cat("ld ", pointer, ", ", 64 * between(1, 14), "(s1)")};
  Code others = kPool;
  others.erase(std::find(others.begin(), others.end(), pointer));
  for (int n = below(3); n > 0; --n) {
    const string d = one_of(others);
    code.push_back(draw("addi ", d, ", $r, {-64..63}"));
  }
  const string op = draw("{ld|lw|lbu|sd}");
  code.push_back(cat(op, " ", value, ", ", 8 * between(1, 7), "(", pointer, ")"));
  return code;
}

Code amo() {
  const string a = draw("$r"), width = draw("{w|d}");
  const int off = offset("s" + width);
  const string op = draw("{amoadd|amoswap|amoxor|amoand|amoor|amomin|amomax|amominu|amomaxu}.", width,
                         " $r, $r, (", a, ")");
  return {draw("addi ", a, ", $b, ", off), op};
}

Code lrsc() {
  Code regs, left = kPool;  // four different ones
  while (regs.size() < 4) {
    string& reg = left[below(static_cast<int>(left.size()))];
    regs.push_back(reg);
    reg = left.back();
    left.pop_back();
  }
  const int off = offset("sd");
  const string again = new_label();
  return {draw("addi ", regs[0], ", $b, ", off), cat(again, ": lr.d ", regs[1], ", (", regs[0], ")"),
          cat("sc.d ", regs[2], ", ", regs[3], ", (", regs[0], ")"), cat("bne ", regs[2], ", x0, ", again)};
}

Code fp() {
  switch (below(9)) {
    case 0: return {draw("fcvt.d.l $f, $r")};
    case 1: return {draw("{fadd.d|fsub.d|fmul.d|fdiv.d|fmin.d|fmax.d|fsgnjx.d} $f, $f, $f")};
    case 2: return {draw("fsqrt.d $f, $f")};
    case 3: return {draw("{fmadd.d|fmsub.d|fnmadd.d|fnmsub.d} $f, $f, $f, $f")};
    case 4: return {draw("fmv.x.d $r, $f")};
    case 5: return {draw("fmv.d.x $f, $r")};
    case 6: return {draw("{fcvt.l.d|fcvt.lu.d|fcvt.w.d} $r, $f")};
    case 7: return {draw("{feq.d|flt.d|fle.d} $r, $f, $f")};
    default: return access("{fld|flw|fsd|fsw}", "$f");
  }
}

Code csr() {
  switch (user_mode ? between(3, 5) : below(6)) {
    case 0: return {draw("csrw sscratch, $r")};
    case 1: return {draw("csrr $r, sscratch")};
    case 2: return {draw("csrrw $r, sscratch, $r")};
    case 3: return {draw("csrrs $r, fflags, x0")};
    case 4: return {draw("csrwi frm, {0..4}")};
    default: return {draw("csrrw $r, fflags, $r")};
  }
}

Code vec() {
  const int kind = below(8);
  const string vd = draw("$d");
  switch (kind) {
    case 0: return {draw("vadd.vv ", vd, ", $v, $v")};
    case 1: return {draw("vadd.vx ", vd, ", $v, $r")};
    case 2: return {draw("vmv.x.s $r, $v")};
    case 3: return {draw("vmv.v.x ", vd, ", $r")};
    case 4: return {draw("vle64.v ", vd, ", ($b)")};
    case 5: {
      const string a = draw("$r");
      return {draw("addi ", a, ", $b, 8"), draw("vse64.v $v, (", a, ")")};
    }
    case 6: return {draw("vluxei64.v ", vd, ", ($b), v4")};
    default: return {draw("vredsum.vs ", vd, ", $v, $v")};
  }
}

Code branch() {
  const string target = new_label();
  Code code = {draw("{beq|bne|blt|bge|bltu|bgeu} $r, $r, ", target)};
  for (int n = between(1, 3); n > 0; --n) code.push_back(alu()[0]);
  code.push_back(draw(target, ": addi $r, $r, 1"));
  return code;
}

Code call() { return {real() < 0.5 ? "jal ra, farfn" : "jalr ra, 0(s6)"}; }

Code misc() { return {draw(user_mode ? "{fence|fence.i|nop}" : "{fence|fence.i|sfence.vma x0, x0|wfi|nop}")}; }

Code rvc() {
  const int kind = below(10);
  const string d = draw("$r"), c = draw("$c");
  switch (kind) {
    case 0: {
      const int i = between(-32, 30);
      return {cat("c.addi ", d, ", ", i < 0 ? i : i + 1)};  // not 0
    }
    case 1: return {draw("c.mv ", d, ", $r")};
    case 2: return {draw("c.add ", d, ", $r")};
    case 3: return {cat("c.ld ", c, ", ", offset("ld", 248), "(s1)")};
    case 4: return {cat("c.sd ", c, ", ", offset("sd", 248), "(s1)")};
    case 5: return {draw("c.li ", d, ", {-32..31}")};
    case 6: return {draw("{c.sub|c.xor|c.or|c.and|c.addw} ", c, ", $c")};
    case 7: {
      const string target = new_label();
      return {cat("c.bnez ", c, ", ", target), cat("c.addi ", d, ", 3"), target + ": c.nop"};
    }
    case 8: {
      const string target = new_label();
      return {"c.j " + target, cat("c.li ", d, ", 7"), target + ": c.nop"};
    }
    default: return {draw("c.slli ", d, ", {1..63}")};
  }
}

struct Kind {
  Code (*code)();
  int weight;
};
const Kind kKinds[] = {{alu, 18}, {muldiv, 8}, {load, 12}, {store, 8}, {chase, 5},  {amo, 3},  {lrsc, 2},
                       {fp, 10},  {csr, 5},    {vec, 7},   {branch, 4}, {call, 2}, {misc, 1}, {rvc, 10}};
int weight(const Kind& kind) { return kind.code == vec && !vectors ? 0 : kind.weight; }

Code block(size_t least) {
  int total = 0;
  for (const Kind& kind : kKinds) total += weight(kind);
  Code code;
  while (code.size() < least) {
    const double at = real() * total;
    const Kind* kind = kKinds;
    for (int sum = weight(*kind); at >= sum; sum += weight(*kind)) ++kind;
    for (const string& insn : kind->code()) code.push_back(insn);
  }
  return code;
}

// ---- the program ---------------------------------------------------------
constexpr int kRecord = 192;  // bytes of a block's results

const char kMemoryMap[] = R"(
.equ EXIT,   0x10000000
.equ ROOT,   0x390000           // Sv39: identity 4K, VA 0..4M
.equ L1,     0x391000
.equ L0A,    0x392000
.equ L0B,    0x393000
.equ ROOTU,  0x398000           // U-mode table (--user)
.equ L1U,    0x399000
.equ L0U,    0x39A000
.equ MSTACK, 0x3FC000
.equ TSTACK, 0x3FF000
)";

const char kUserTable[] = R"(    // U-mode table (ROOTU): identity 4K with U, VA 0..4M
    li t1, ROOTU
    li t2, L1U + 0x1000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    li t1, (L1U >> 2) | 1
    li t2, ROOTU
    sd t1, 0(t2)
    li t2, L1U
    li t1, (L0U >> 2) | 1
    sd t1, 0(t2)
    li t1, ((L0U + 0x1000) >> 2) | 1
    sd t1, 8(t2)
    li t1, 0xDF                 // V R W X U A D
    li t2, L0U
    li a0, 1024
1:  sd t1, 0(t2)
    li a1, (0x1000 >> 2)
    add t1, t1, a1
    addi t2, t2, 8
    addi a0, a0, -1
    bnez a0, 1b
    li t1, 7
    csrw scounteren, t1
)";
const char kUserSatp[] = R"(    li t1, (8 << 60) | (ROOT >> 12)
    li t2, 2
    bne s9, t2, 1f
    li t1, (8 << 60) | (ROOTU >> 12)
1:  csrw satp, t1
    sfence.vma
    li t1, (3 << 11)
)";
const char kUserMpp[] = R"(    li t2, 1
    beq s9, t2, 2f
    li t1, 0
)";

const char kCompare[] = R"(    li s9, 1
cmp_mode:
    li a0, RES
    slli a1, s9, {SHIFT}
    add a1, a1, a0
    li a2, 0
1:  li a3, 0                       // byte offset in the record
    la t1, irq_rec
    ld t2, 0(t1)
    li a4, -1                      // offset exempt from the compare
    bne t2, s9, 2f
    ld t2, 8(t1)
    bne t2, a1, 2f
    li a4, 120                     // instret delta
2:  add t1, a0, a3
    ld t1, 0(t1)
    add t2, a1, a3
    ld t2, 0(t2)
    beq a3, a4, 3f
    beq t1, t2, 3f
    li t1, 120
    bne a3, t1, mismatch
    li t1, 0x8000
    add a2, a2, t1
    j mismatch
3:  addi a3, a3, 8
    li t1, {RECORD}
    blt a3, t1, 2b
    addi a0, a0, {RECORD}
    addi a1, a1, {RECORD}
    addi a2, a2, 1
    li t1, NVAR
    blt a2, t1, 1b
    addi s9, s9, 1
    li t1, {MODES}
    blt s9, t1, cmp_mode
    li t1, EXIT
    sd x0, 0(t1)
1:  j 1b
)";

// Random values in the registers, two data pages, and instret.
void setup() {
  for (const string& reg : kPool) {
    if (real() < 0.6) {
      const uint64_t low = rng(), high = rng();
      out("    li ", reg, ", ", static_cast<int64_t>((high << 32 | low) ^ (1ull << 63)));
    } else {
      out("    li ", reg, ", ", between(-40, 39));
    }
  }
  for (const char* base : {"s1", "s5"}) {
    const int page = below(16), line = below(8);
    out("    li ", base, ", ", hex(kData + page * kPage + line * 128));
  }
  for (int i = 1; i < 8; ++i) out("    fcvt.d.l f", i, ", ", kPool[i - 1]);
  if (vectors)
    out(R"(    vsetivli x0, 4, e64, m1, ta, ma
    vle64.v v1, (s1)
    vle64.v v2, (s5)
    vmv.v.x v3, a3
    vmv.v.x v5, a4
    vid.v v4
    vsll.vi v4, v4, 3)");
  out("    j 1f\n1:  csrr s7, instret");
}

void store_results() {
  out("    j 1f\n1:  csrr a0, instret\n    sub a0, a0, s7");
  for (size_t i = 0; i < kPool.size(); ++i) out("    sd ", kPool[i], ", ", 8 * i, "(s10)");
  for (int i = 0; i < 4; ++i) out("    fsd f", i + 1, ", ", 88 + 8 * i, "(s10)");
  out("    sd a0, 120(s10)");
  if (vectors) out("    addi a0, s10, 128\n    vse64.v v1, (a0)\n    addi a0, s10, 160\n    vse64.v v2, (a0)");
  out("    addi s10, s10, ", kRecord);
}

}  // namespace

int main(int argc, char** argv) {
  user_mode = argc == 5 && string(argv[4]) == "--user";
  if (argc != 4 && !user_mode) {
    std::cerr << "usage: gen_page_rand VECTOR SEED BLOCKS [--user]\n";
    return 1;
  }
  vectors = argv[1][0] == '1';
  PythonSeed seed{static_cast<uint32_t>(std::stoul(argv[2]))};
  rng.seed(seed);
  const int count = std::stoi(argv[3]);

  out("// GENERATED by sw/core-tests/gen_page_rand.cpp ", seed.seed, " ", count, user_mode ? " --user" : "",
      " (#53 review,\n// pipeline lens). Do not edit; regenerate.");
  out(kAbout);
  out(enable_vectors(), "    .option arch, +zba, +zbb, +zbc, +zbs, +zicond");
  out("    .option norvc\n    .option norelax\n    .text\n    .globl _start");
  out(".equ NVAR, ", count, "\n.equ DATA, ", hex(kData), "\n.equ RES, ", hex(kResults));
  out(kMemoryMap);
  out(fill(kPageDriver, {{"{COMPARE}\n", kCompare},
                         {"{SHIFT}", "16"},
                         {"{RECORD}", cat(kRecord)},
                         {"{MODES}", user_mode ? "3" : "2"},
                         {"{CLEAR}", "    csrw fcsr, x0\n    csrw sscratch, x0"},
                         {"{U_TABLE}\n", user_mode ? kUserTable : ""},
                         {"{U_SATP}\n", user_mode ? kUserSatp : ""},
                         {"{U_MPP}\n", user_mode ? kUserMpp : ""},
                         {"{IMAGE_END}", "    li t1, 2048\n    add a3, a1, t1"}}));
  out("chain_start:\n    la s6, farfn\n    j page_0\n");
  Code after;  // the last block's part on this page
  for (int k = 0; k <= count; ++k) {
    Code code;
    size_t cut = 0;
    int bytes = 0;
    if (k < count) {
      code = block(between(8, 24));
      cut = 1 + below(static_cast<int>(code.size()) - 1);
      for (size_t i = 0; i < cut; ++i) bytes += size(code[i]);
      if (size(code[cut]) == 4 && real() < 0.35) {  // the next instruction straddles the boundary
        ++cut;
        bytes += 2;
      }
    }
    start_page(k);
    if (k > 0) {
      emit(after);
      store_results();
    }
    if (k == count) break;
    const bool cold = k % 3 == 2 && !user_mode;
    out("    // block ", k, cold ? " (cold)" : "");
    if (cold) out("    sfence.vma x0, x0");
    setup();
    end_page(k, Code(code.begin(), code.begin() + cut), bytes);
    after.assign(code.begin() + cut, code.end());
  }
  out("    ecall\n1:  j 1b\n    .balign 4096\n    .skip 3000\nfarfn:\n    addi a7, a7, 1\n    ret");
  data_image(256);
  return std::cout.flush() ? 0 : 1;
}
