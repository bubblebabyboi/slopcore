// Random programs that fill the window of an out-of-order core.
//
// Drawn one by one, instructions seldom meet the way that goes wrong: that
// takes several of them at the right distance. So the generator draws blocks,
// each made for one situation (see the comments at the blocks). The blocks
// run in a loop with other data each time, so branches change direction and
// the predictors are wrong again and again.
//
// The ISA defines everything a program does: Spike and every build of the
// core must retire the same instructions. With `device` a program needs the
// test device of core_tb and has no LR, so that interrupts from outside change
// nothing: SC always fails.
#include <algorithm>
#include <utility>

#include "programs.h"
#include "writer.h"

namespace {

using std::string;
using std::to_string;

// s0: 64 bytes everybody fights for, s1: 256 bytes of data, s2: random
// numbers, s8: device, s9/s10: its reads and writes so far, s11: loops left,
// t5/t6: trap handler only, ra: calls, tp: used up at once, as in fill.
const Words kPool = {"a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "s3",
                     "s4", "s5", "s6", "s7", "t0", "t1", "t2", "t3", "t4"};
const Words kAlu = {"add",  "sub",  "xor",  "and",  "or",     "sll",    "srl",    "sra",   "slt",
                    "sltu", "addw", "subw", "sllw", "srlw",   "sraw",   "andn",   "orn",   "xnor",
                    "rol",  "ror",  "min",  "maxu", "sh1add", "sh2add", "sh3add", "add.uw"};
const Words kAluImm = {"addi", "xori", "ori", "andi", "slti", "sltiu", "addiw"};
const Words kShiftImm = {"slli", "srli", "srai", "rori"};
const Words kUnary = {"clz", "ctz", "cpop", "sext.b", "sext.h", "rev8", "orc.b"};
const Words kMul = {"mul", "mulh", "mulhu", "mulhsu", "mulw"};
const Words kDiv = {"div", "divu", "rem", "remu", "divw", "divuw", "remw", "remuw"};
const Words kFp = {"fadd.d", "fsub.d", "fmul.d", "fmin.d", "fsgnjx.d"};
const Words kAmo = {"amoadd", "amoswap", "amoxor", "amoand", "amoor", "amomin", "amomaxu"};
const Words kLoads[4] = {{"lb", "lbu"}, {"lh", "lhu"}, {"lw", "lwu"}, {"ld"}};
const Words kStores = {"sb", "sh", "sw", "sd"};
const Words kIllegal = {".word 0x0000000b", ".half 0x0000", ".word 0xc0001073", "csrw mhartid, x0"};
// Illegal too if the core has no vector unit.
const Words kNoVector = {"vsetivli x0, 4, e64, m1, ta, ma", "vsetvli a0, a1, e8, m8, ta, ma", "vadd.vv v8, v16, v24",
                         "vfadd.vv v8, v16, v24", "vmv.x.s a0, v8", "vfmv.f.s f1, v8", "vle64.v v8, (s0)",
                         "vse64.v v8, (s0)", "vl1re8.v v8, (s0)", "vs1r.v v8, (s0)", "csrr a0, vl", "csrr a0, vlenb",
                         "csrw vstart, x0", "csrrs a0, vcsr, x0"};
const Words kFences = {"fence", "fence rw, w", "fence.i", "sfence.vma"};

string at(int offset, const string& base) { return to_string(offset) + "(" + base + ")"; }
string l(int label) { return "L" + to_string(label); }

struct Generator : Writer {
  bool device;
  string tables = {};    // data and code that nothing runs into
  bool with_fp = false, with_vector = false;  // this block
  int sew = 3;           // the last one asked for, 8 << sew bits

  string reg() { return one(kPool); }
  string freg() { return "f" + number(0, 16); }

  // ---- single instructions ----
  void quick(const string& rd, const string& rs) {
    const int kind = from(0, 10);
    if (kind < 5) {
      const string other = reg();
      if (chance(50)) put({one(kAlu), rd, rs, other});
      else put({one(kAlu), rd, other, rs});
    } else if (kind < 8) {
      put({one(kAluImm), rd, rs, number(-2048, 2048)});
    } else if (kind < 9) {
      put({one(kShiftImm), rd, rs, number(0, 64)});
    } else {
      put({one(kUnary), rd, rs});
    }
  }
  void quick() {
    const string rd = reg();
    quick(rd, reg());
  }
  void multiply(const string& rd, const string& rs) { put({one(kMul), rd, rs, reg()}); }
  void divide(const string& rd, const string& rs) { put({one(kDiv), rd, rs, reg()}); }

  // Fresh random bits: the other registers lose theirs with time.
  void draw(const string& rd) {
    put({"xor", rd, rd, "s2"});
    for (const char* shift : {"slli t0, s2, 13", "srli t0, s2, 7", "slli t0, s2, 17"}) {
      put({shift});
      put({"xor", "s2", "s2", "t0"});
    }
  }

  // An address in the 64 bytes; late: behind a divide.
  string address(int size, bool late) {
    const string rd = reg();
    if (late) divide(rd, "s2");
    put({"andi", rd, late ? rd : chance(50) ? "s2" : reg(), to_string(64 - size)});
    put({"add", rd, rd, "s0"});
    return rd;
  }
  // log2 of a size, 8 bytes twice as often as the others.
  int size_code() { return std::min(3, from(0, 5)); }

  void load(bool late = false) {
    const int code = size_code();
    if (late || chance(50)) {
      const string base = address(1 << code, late);
      put({one(kLoads[code]), reg(), at(0, base)});
    } else {
      put({one(kLoads[code]), reg(), at(from(0, 64 >> code) << code, "s0")});
    }
  }
  void store(bool late = false) {
    const int code = size_code();
    const string data = reg();
    if (late || chance(50)) {
      if (chance(30)) divide(data, reg());
      const string base = address(1 << code, late);
      put({kStores[size_t(code)], data, at(0, base)});
    } else {
      put({kStores[size_t(code)], data, at(from(0, 64 >> code) << code, "s0")});
    }
  }
  void floating() {
    const int kind = from(0, 24);
    if (kind < 8) put({one(kFp), freg(), freg(), freg()});
    else if (kind < 10) put({"fmadd.d", freg(), freg(), freg(), freg()});
    else if (kind < 11) put({"fdiv.d", freg(), freg(), freg()});
    else if (kind < 12) put({"fsqrt.d", freg(), freg()});
    else if (kind < 16) put({"fcvt.d.l", freg(), reg()});
    else if (kind < 18) put({"fcvt.l.d", reg(), freg()});
    else if (kind < 20) put({"feq.d", reg(), freg(), freg()});
    else put({kind < 22 ? "fld" : "fsd", freg(), at(8 * from(0, 8), "s0")});
  }
  // Vector instructions. Groups of up to 4 registers: v0 is the mask, the
  // others start at a multiple of 4.
  string vreg() { return "v" + to_string(4 * from(1, 8)); }
  string mask() { return chance(25) ? ", v0.t" : ""; }
  void set_vector() {
    sew = size_code();
    const string rd = chance(50) ? "x0" : reg();
    // Not e64, mf2: the core has it, Spike and Sail do not.
    const string group = one({", m1", ", m1", ", m2", ", m4", sew < 3 ? ", mf2" : ", m1"});
    const string type = "e" + to_string(8 << sew) + group +
                        one({", ta", ", tu"}) + one({", ma", ", mu"});
    if (chance(80)) put({"vsetivli", rd, number(0, 18), type});
    else put({"vsetvli", rd, reg(), type});
  }
  // In the 64 bytes of the scalar ones, and behind them if it is long.
  void vector_access() {
    const bool write = chance(50);
    const int kind = from(0, 10);
    if (kind == 9) set_vector();  // a jump may have left out the last one, and the indices need this width
    const string name = write ? "vs" : "vl", e = to_string(8 << sew) + ".v", vd = vreg();
    const string base = "(" + address(1 << sew, chance(15)) + ")";
    if (kind < 5) {
      put({name + "e" + e, vd, base + mask()});
    } else if (kind < 6) {
      put({name + "seg2e" + e, "v" + to_string(4 * from(1, 7)), base + mask()});
    } else if (kind < 7) {
      put({write ? "vs1r.v" : "vl1re8.v", vd, base});
    } else if (kind < 9) {
      put({"li", "tp", one({"0", "8", "8", "16"})});
      put({name + "se" + e, vd, base, "tp" + mask()});
    } else {
      const string index = vreg();
      put({"li tp, 56"});
      put({"vand.vx", index, vreg(), "tp"});
      put({name + "uxei" + e, vd, base, index + mask()});
    }
  }
  void vector() {
    if (chance(30)) set_vector();
    const int kind = from(0, 20);
    if (kind < 8) vector_access();
    else if (kind < 11) put({one({"vadd.vv", "vmul.vv", "vfadd.vv", "vfmul.vv"}), vreg(), vreg(), vreg() + mask()});
    else if (kind < 12) put({"vmacc.vx", vreg(), reg(), vreg()});
    else if (kind < 13) put({"vredsum.vs", vreg(), vreg(), vreg()});
    else if (kind < 14) put({"vmsltu.vx", "v0", vreg(), reg()});
    else if (kind < 15) put({"vfmv.v.f", vreg(), freg()});
    else if (kind < 16) put({"vmv.v.x", vreg(), reg()});
    else if (kind < 17) put({"vfmv.f.s", freg(), vreg()});
    else if (kind < 18) put({one({"vcpop.m", "vfirst.m"}), reg(), vreg()});
    else put({"vmv.x.s", reg(), vreg()});
  }
  void use_device() {
    const bool read = chance(60);
    put({read ? "ld" : "sd", reg(), read ? "0(s8)" : "16(s8)"});
    put({read ? "addi s9, s9, 1" : "addi s10, s10, 1"});
  }
  void atomic() {
    const bool word = chance(50);
    const string base = address(word ? 4 : 8, false);
    const string name = one(kAmo) + (word ? ".w" : ".d");
    put({name + one({"", ".aq", ".rl", ".aqrl"}), reg(), reg(), "(" + base + ")"});
  }
  void write_csr() {
    if (chance(75)) put({one({"csrrw", "csrrs", "csrrc"}), reg(), "mscratch", reg()});
    else put({"csrrwi", reg(), "fflags", number(0, 32)});
  }
  // Anything that may stand on either side of a branch.
  void mixed(int lo, int hi) {
    for (int n = from(lo, hi); n > 0; n--) {
      const int kind = from(0, 100);
      if (with_vector && chance(30)) vector();
      else if (kind < 24 && with_fp) floating();
      else if (kind < 60) quick();
      else if (kind < 74) load();
      else if (kind < 87) store();
      else if (kind < 93) put({one(kMul), reg(), reg(), reg()});
      else if (kind < 97 || !device) put({one(kDiv), reg(), reg(), reg()});
      else use_device();
    }
  }

  // Two divides, one after the other, and behind them instructions that do
  // not need the result: the window fills up.
  void fill() {
    const bool fp = std::exchange(with_fp, chance(15));
    divide("tp", "s2");
    divide("tp", "tp");
    mixed(12, 28);
    with_fp = fp;
  }

  // ---- blocks ----
  // Instructions that each need the one before.
  void chain() {
    string rd = reg();
    draw(rd);
    for (int n = from(20, 60); n > 0; n--) {
      const string rs = rd;
      rd = reg();
      if (chance(8)) multiply(rd, rs);
      else quick(rd, rs);
    }
  }
  // Divides among quick instructions.
  void slow() {
    for (int n = from(3, 7); n > 0; n--) {
      const string rs = reg();
      if (with_fp && chance(50)) {
        put({"fdiv.d", freg(), freg(), freg()});
      } else {
        if (chance(40)) draw(rs);
        divide(reg(), rs);
      }
      mixed(0, 12);
    }
  }
  // Branches behind slow instructions, with more branches on both sides: a
  // wrong guess inside a wrong guess.
  void tree(int depth) {
    const string cond = reg();
    const int other = label(), end = label();
    if (chance(60)) {
      divide(cond, "s2");
      put({"xor", cond, cond, "s2"});
    } else {
      draw(cond);
    }
    put({"srli", cond, cond, number(0, 48)});
    put({"andi", cond, cond, chance(67) ? "1" : "3"});
    put({chance(50) ? "beqz" : "bnez", cond, l(other)});
    for (int side = 0; side < 2; side++) {
      mixed(0, 5);
      if (depth > 1 && chance(75)) tree(depth - 1);
      mixed(0, 4);
      if (side == 0) {
        if (chance(70)) put({"j", l(end)});
        place(other);
      }
    }
    place(end);
  }
  // Loads and stores of all sizes in 64 bytes, some with an address or data
  // that comes late, AMOs, LR/SC.
  void memory() {
    draw(reg());
    for (int n = from(8, 24); n > 0; n--) {
      const int kind = from(0, 100);
      if (kind < 42) {
        load(chance(15));
      } else if (kind < 84) {
        store(chance(25));
      } else if (kind < 92) {
        atomic();
      } else if (kind < 96 && !device) {
        const string old = reg(), data = reg();
        put({"addi", "tp", "s0", to_string(8 * from(0, 8))});
        put({"lr.d", old, "(tp)"});
        quick(data, old);
        // Mostly another address than the reserved one: SC fails.
        if (chance(30)) put({"addi", "tp", "s0", to_string(8 * from(0, 8))});
        put({"sc.d", reg(), data, "(tp)"});
      } else {
        quick();
      }
    }
  }
  // One of the instructions that run alone, one after the other. Nothing is reserved here
  // (memory() ends each LR with an SC), so SC fails, and is over sooner than all others.
  void lone() {
    const int kind = from(0, has_vectors ? 20 : 18);
    if (kind < 6) put({one(kFp), freg(), freg(), freg()});
    else if (kind < 8) put({"fmadd.d", freg(), freg(), freg(), freg()});
    else if (kind < 9) put({"fcvt.l.d", reg(), freg()});
    else if (kind < 10) put({"feq.d", reg(), freg(), freg()});
    else if (kind < 15) put({"sc.d", reg(), reg(), at(0, "s0")});
    else if (kind < 17) write_csr();
    else if (kind < 18) atomic();
    else if (kind < 19) set_vector();
    else put({"vmv.x.s", reg(), vreg()});
  }
  // Two or three of them close behind each other, and all that they need was there long
  // before. Multiplies take their turns on the way into the registers, so that a result
  // has to wait. The next one must not overwrite it.
  void results() {
    for (int n = from(6, 12); n > 0; n--) {
      for (int i = 0; i < 16; i++) quick();
      lone();
      for (int next = from(1, 3); next > 0; next--) {
        for (int i = from(0, 4); i > 0; i--) quick();
        for (int i = from(0, 8); i > 0; i--) put({one(kMul), reg(), reg(), reg()});
        if (chance(50)) quick();
        lone();
      }
    }
  }
  // Vector loads and stores among scalar ones, all in the same 64 bytes, and
  // results that go from one kind of register to the other.
  void vectors() {
    set_vector();
    for (int n = from(8, 24); n > 0; n--) {
      const int kind = from(0, 20);
      if (kind < 5) vector_access();
      else if (kind < 9) vector();
      else if (kind < 13) load(chance(10));
      else if (kind < 17) store(chance(20));
      else if (kind < 18) floating();
      else if (kind < 19) atomic();
      else quick();
    }
  }
  // An exception with unfinished work before and behind it. Close behind it
  // comes something that must wait for the handler: done twice, it shows.
  void trap() {
    if (chance(75)) fill();
    else mixed(0, 8);
    const int kind = from(0, 10), code = from(1, 4);
    const string wrong = at(8 * from(0, 7) + 1, "s0");
    if (kind < 3) put({one(!has_vectors && chance(50) ? kNoVector : kIllegal)});
    else if (kind < 5) put({one({"ecall", "ebreak", "c.ebreak"})});
    else if (kind < 8) put({one(kLoads[code]), reg(), wrong});
    else put({kStores[size_t(code)], reg(), wrong});
    for (int n = from(0, 3); n > 0; n--) quick();
    const int effect = from(0, 10);
    if (effect < 4) write_csr();
    else if (effect < 6) atomic();
    else if (effect < 8 || !device) store();
    else use_device();
    mixed(2, 10);
  }
  // An interrupt that a CSR write makes pending, or allows.
  void interrupt() {
    if (chance(75)) fill();
    else mixed(0, 8);
    if (chance(50)) {
      put({"csrsi mip, 2"});
    } else {
      put({"csrci mstatus, 8"});
      put({"li", "tp", one({"2", "32", "512"})});
      put({"csrs mip, tp"});
      mixed(0, 6);
      put({"csrsi mstatus, 8"});
    }
    mixed(2, 10);
  }
  // Some of this in U-mode, back with ECALL. No interrupt from here to MRET:
  // it would change MPP.
  void user() {
    const int there = label();
    out += "\tcsrci mstatus, 8\n\tli tp, 0x1800\n\tcsrc mstatus, tp\n\tli tp, 0x80\n\tcsrs mstatus, tp\n";
    put({"la", "tp", l(there)});
    put({"csrw mepc, tp"});
    mixed(0, 6);
    put({"mret"});
    if (chance(50)) mixed(3, 4);  // never reached
    place(there);
    if (chance(50)) tree(2);
    mixed(2, 12);
    if (chance(40)) put({"csrr", reg(), "mscratch"});  // illegal here
    put({"ecall"});
  }
  // CSR writes and fences in the middle of it all.
  void csr() {
    fill();
    for (int n = from(2, 6); n > 0; n--) {
      mixed(0, 8);
      const int kind = from(0, 10);
      if (kind < 4) write_csr();
      else if (kind < 5) put({"csrr", reg(), "fcsr"});
      else if (kind < 6) put({"csrwi", "frm", number(0, 5)});
      else put({one(kFences)});
    }
  }
  // A store changes an instruction that is fetched already, to one of four
  // that the data picks. Then FENCE.I.
  void change_code() {
    const int slot = label(), table = label();
    const string rd = reg();
    string pick = reg(), late = reg();
    while (pick == rd) pick = reg();
    draw(pick);
    put({"la", "tp", l(table)});
    put({"andi", pick, pick, "12"});
    put({"add", pick, pick, "tp"});
    put({"lwu", pick, at(0, pick)});
    put({"la", "tp", l(slot)});
    if (late != pick) divide(late, "s2");
    put({"sw", pick, "0(tp)"});
    mixed(0, 4);
    put({"fence.i"});
    mixed(0, 4);
    const string wide = "\t.option push\n\t.option norvc\n", first = "\taddi " + rd + ", " + rd + ", 1\n";
    out += "\t.balign 4\n" + l(slot) + ":\n" + wide + first + "\t.option pop\n";
    mixed(0, 4);
    tables += "\t.balign 8\n" + l(table) + ":\n" + wide + first + "\txori " + rd + ", " + rd +
              ", -1\n\tmul " + rd + ", " + rd + ", s2\n\tsd " + rd + ", 8(s0)\n\t.option pop\n";
  }
  // Calls and returns, a return to another place than behind its call, or a
  // jump through a table.
  void jump() {
    if (chance(30)) {
      const int there = label(), end = label();
      put({"jal", l(there)});
      mixed(1, 5);  // only guessed
      place(there);
      put({"la", "ra", l(end)});
      mixed(0, 3);
      put({"ret"});
      mixed(0, 3);  // never reached
      place(end);
      return;
    }
    if (chance(50)) {
      for (int n = from(1, 4); n > 0; n--) {
        put({"call", "F" + number(0, 4)});
        mixed(0, 4);
      }
      return;
    }
    const int table = label(), end = label();
    const string index = reg();
    if (chance(50)) divide(index, "s2");
    else draw(index);
    put({"xor", index, index, "s2"});
    put({"andi", index, index, "24"});
    put({"la", "tp", l(table)});
    put({"add", "tp", "tp", index});
    put({"ld tp, 0(tp)"});
    put({"jr tp"});
    string targets;
    for (int i = 0; i < 4; i++) {
      const int target = label();
      targets += "\t.dword " + l(target) + "\n";
      place(target);
      mixed(1, 6);
      put({"j", l(end)});
    }
    place(end);
    tables += "\t.balign 8\n" + l(table) + ":\n" + targets;
  }
  // Reads and writes that count, behind a branch: one too many shows.
  void device_block() {
    const string cond = reg();
    const int skip = label();
    draw(cond);
    put({"divu", cond, cond, reg()});
    put({"andi", cond, cond, "1"});
    put({"beqz", cond, l(skip)});
    for (int n = from(1, 4); n > 0; n--) use_device();
    place(skip);
    mixed(0, 4);
    use_device();
  }

  void block() {
    // Not in all of them: FP and vector instructions run one at a time, so
    // that the window would never fill.
    with_fp = chance(30);
    with_vector = chance(15) && has_vectors;
    int kind = from(0, device ? 142 : 132);
    if ((kind -= 10) < 0) chain();
    else if ((kind -= 14) < 0) slow();
    else if ((kind -= 34) < 0) tree(from(2, 5));
    else if ((kind -= 20) < 0) memory();
    else if ((kind -= 12) < 0) has_vectors ? vectors() : memory();
    else if ((kind -= 8) < 0) results();
    else if ((kind -= 10) < 0) trap();
    else if ((kind -= 5) < 0) interrupt();
    else if ((kind -= 3) < 0) user();
    else if ((kind -= 6) < 0) csr();
    else if ((kind -= 4) < 0) change_code();
    else if ((kind -= 6) < 0) jump();
    else device_block();
  }

  void data(const char* name, int words) {
    out += string("\t.balign 4096\n") + name + ":\n";
    for (int i = 0; i < words; i++) out += "\t.dword " + to_string(random()) + "\n";
  }
};

const char kStart[] = R"(	.section .text
	.globl _start, tohost, fromhost
_start:
	la t0, trap_handler
	csrw mtvec, t0
	li t0, -1
	csrw pmpaddr0, t0
	li t0, 0x1f
	csrw pmpcfg0, t0
	li t0, 0x2280		# FP and vectors on, MPIE
	csrs mstatus, t0
	csrw fcsr, x0
	csrw mscratch, x0
	csrw mideleg, x0
	csrw medeleg, x0
	csrw mip, x0
	li t0, 0x222		# SSI, STI, SEI
	csrw mie, t0
	la s0, contended
	la s1, data
	li s8, 0x20000000
	li s9, 0
	li s10, 0
	li ra, 0
	li sp, 0
	li gp, 0
	li tp, 0
	li t5, 0
	li t6, 0
)";

// tohost: 1 passed, 3 the device saw another number of accesses.
const char kEnd[] = R"(	addi s11, s11, -1
	beqz s11, done
	j main_loop
done:	csrci mstatus, 8
	li t5, 1
%	ld t0, 0(s8)
%	bne t0, s9, 1f
%	ld t0, 8(s8)
%	beq t0, s10, 2f
%1:	li t5, 3
2:	la t6, tohost
	fence
	sd t5, 0(t6)
3:	j 3b
	.balign 4
trap_handler:
	csrr t6, mcause
	bltz t6, 2f
	csrr t5, mtval
	addi t6, t6, -8
	bnez t6, 1f
	li t5, 0x1800		# ECALL from U: go on in M
	csrs mstatus, t5
1:	csrr t5, mepc		# go on behind the instruction
	lhu t6, 0(t5)
	andi t6, t6, 3
	addi t6, t6, -3
	seqz t6, t6
	slli t6, t6, 1
	add t5, t5, t6
	addi t5, t5, 2
	csrw mepc, t5
	mret
2:	slli t6, t6, 1
	srli t6, t6, 1
	addi t6, t6, -7
	beqz t6, 3f		# the timer line drops by itself
	li t5, 0x222
	csrc mip, t5
3:	mret
)";

}  // namespace

string GenerateWindow(uint64_t seed, bool device) {
  constexpr int kBlocks = 60, kLoops = 8;
  Generator g{{std::mt19937_64(seed), kStart}, device};
  g.put({"li", "s2", to_string(g.random() | 1)});
  g.put({"li", "s11", to_string(kLoops)});
  for (const string& r : kPool)
    g.put({"li", r, g.chance(50) ? to_string(int64_t(g.random())) : g.number(-64, 64)});
  for (int i = 0; i < 32; i++) {
    g.put({"ld", "t0", at(8 * i, "s1")});
    g.put({i % 2 ? "fmv.d.x" : "fcvt.d.l", "f" + to_string(i), "t0"});
  }
  if (has_vectors) {
    g.put({"vsetvli", "t0", "x0", "e8, m8, ta, ma"});  // as many as possible: x0, x0 would keep vl
    g.put({"vle8.v", "v8", "(s1)"});
    for (const char* rd : {"v0", "v16", "v24"}) g.put({"vadd.vv", rd, "v8", rd[1] == '0' ? "v8" : "v0"});
  }
  if (device) g.out += "\tli t0, 0x80\n\tcsrs mie, t0\n";  // the timer
  g.out += "\tcsrsi mstatus, 8\nmain_loop:\n";
  for (int i = 0; i < kBlocks; i++) g.block();
  for (const char* c = kEnd; *c; c++) {
    if (*c != '%') g.out += *c;  // these lines only with the device
    else if (!device) while (c[1] != '\n') c++;
  }
  g.with_vector = false;  // that uses tp, and here tp is a return address
  for (int i = 0; i < 4; i++) {
    g.out += "F" + to_string(i) + ":\n";
    if (i < 3 && g.chance(60)) g.out += "\tmv tp, ra\n\tcall F3\n\tmv ra, tp\n";
    g.mixed(1, 10);
    g.put({"ret"});
  }
  g.out += g.tables;
  g.data("contended", 8);
  g.data("data", 64);
  return g.out + "\t.balign 4096\ntohost:\t.dword 0\n\t.balign 64\nfromhost:\t.dword 0\n\t.balign 4096\n";
}
