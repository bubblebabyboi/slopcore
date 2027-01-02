// Self-check of the core model (`make check`).
#include <cinttypes>
#include <cmath>

#include "config.h"

namespace {

// ---- Programs whose time is known without a model ----

struct Program {
  Trace trace;
  uint64_t pc = 0x80000000;
};

void Add(Program* p, uint32_t insn, uint64_t aux = 0) {
  Inst x = Decode(p->pc, insn);
  x.aux = aux;
  x.priv = 3;
  p->trace.insts.push_back(x);
  p->pc += x.len;
}

constexpr uint64_t kData = 0x80100000;
uint32_t R(int rd, int rs1, int rs2) { return uint32_t(rd << 7 | rs1 << 15 | rs2 << 20); }
uint32_t Addi(int rd, int rs1) { return 0x13 | R(rd, rs1, 1); }
uint32_t Mul(int rd, int rs1) { return 0x02000033 | R(rd, rs1, 0); }
uint32_t Div(int rd, int rs1) { return 0x02004033 | R(rd, rs1, 0); }
uint32_t Ld(int rd, int rs1) { return 0x3003 | R(rd, rs1, 0); }
uint32_t Sd(int rs2, int rs1) { return 0x3023 | R(0, rs1, rs2); }
uint32_t Beqz(int rs1) { return 0x63 | R(0, rs1, 0); }
constexpr uint32_t kJump = 0x6f;

// Runs `rounds` rounds and compares the time of the later half.
int Expect(const Config& start, bool print, const char* what, const char* options, uint64_t per_100_rounds,
           void (*round)(Program*, int)) {
  constexpr int kRounds = 1200, kMeasured = 600;
  Program p;
  size_t first = 0, last = 0;
  for (int i = 0; i < kRounds; i++) {
    if (i == kRounds - kMeasured - 100) first = p.trace.insts.size();
    if (i == kRounds - 100) last = p.trace.insts.size();
    round(&p, i);
  }
  Link(&p.trace);
  Config c = start;
  for (const std::string& o : Split(options, ' '))
    Set(&c, o.substr(0, o.find('=')), o.substr(o.find('=') + 1));
  const Result r = Run(p.trace, c);
  const uint64_t cycles = r.retire[last] - r.retire[first];
  const uint64_t expected = per_100_rounds * kMeasured / 100;
  if (cycles + 2 >= expected && cycles <= expected + 2) return 0;
  if (print)
    std::printf("FAIL %s %s: %" PRIu64 " cycles, expected %" PRIu64 "\n", start.label.c_str(),
                what, cycles, expected);
  return 1;
}

int CheckKnown(const Config& c, bool print) {
  const OooConfig& o = c.out;
  const uint64_t wrong = 100 * (3 + o.recover + o.front + 1);
  const char* const ideal = "icache=0 dcache=0 pred=perfect";
  const char* const guessing = "icache=0 dcache=0 pred=counters:131072";
  int failed = 0;
  failed += Expect(c, print, "chain of additions", ideal, 100 * o.alu,
                   [](Program* p, int) { Add(p, Addi(5, 5)); });
  failed += Expect(c, print, "independent additions", ideal, 1200 / o.width, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Addi(5 + k, 0));
  });
  failed += Expect(c, print, "chain of loads", ideal, 100 * o.load,
                   [](Program* p, int) { Add(p, Ld(5, 5), kData); });
  failed += Expect(c, print, "independent loads", ideal, 1200 / o.mems, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Ld(5 + k, 4), kData + 8 * k);
  });
  failed += Expect(c, print, "chain of multiplications", ideal, 100 * o.mul,
                   [](Program* p, int) { Add(p, Mul(5, 5)); });
  failed += Expect(c, print, "independent multiplications", ideal, 1200, [](Program* p, int) {
    for (int k = 0; k < 12; k++) Add(p, Mul(5 + k, 4));
  });
  failed += Expect(c, print, "independent divisions of 20 cycles", ideal, 2000,
                   [](Program* p, int i) { Add(p, Div(5 + i % 8, 4), 20); });
  failed += Expect(c, print, "value through memory", ideal, 100 * o.load, [](Program* p, int) {
    Add(p, Sd(5, 4), kData);
    Add(p, Ld(5, 4), kData);
  });
  failed += Expect(c, print, "chain of misses", "icache=0 pred=perfect lat=40 utlb=0",
                   100 * (o.load + 50 + (o.mem.l2 ? o.mem.l2lat : 0)),
                   [](Program* p, int i) { Add(p, Ld(5, 5), kData + 64 * i); });
  // 400 lines in turn: too many for the L1, all in the L2 after one pass.
  failed += Expect(c, print, "chain of L2 hits",
                   "icache=0 dcache=1 dways=1 pred=perfect lat=100 l2=64 l2lat=9",
                   100 * (o.load + 10 + 9),
                   [](Program* p, int i) { Add(p, Ld(5, 5), kData + 64 * (i % 400)); });
  failed += Expect(c, print, "jumps", ideal, 100 / o.jumps, [](Program* p, int) {
    Add(p, kJump);
    p->pc += 60;
  });
  // Every branch is new and taken, so guessed wrong. The second one crosses
  // two fetch blocks of any size.
  failed += Expect(c, print, "wrong guesses", guessing, wrong, [](Program* p, int i) {
    p->pc = 0x80000000 + 128 * i + 48;
    for (int k = 0; k < 3; k++) Add(p, Addi(5, 5));
    Add(p, Beqz(5));
  });
  failed += Expect(c, print, "wrong guesses across blocks", guessing, wrong, [](Program* p, int i) {
    p->pc = 0x80000000 + 128 * i + 50;
    for (int k = 0; k < 3; k++) Add(p, Addi(5, 5));
    Add(p, Beqz(5));
  });
  return failed;
}

int CheckCsrHead() {
  const Config f2 = FromPreset("f2-v1");
  Config old = f2;
  Set(&old, "csr_head", "0");
  int failed = 0;
  auto expect = [&](bool ok, const char* what) {
    if (ok) return;
    std::printf("FAIL CSR head: %s\n", what);
    failed++;
  };
  // A long independent division makes a window drain easy to distinguish
  // from a CSR at the head. Check event order, not a particular latency.
  auto run = [](const Config& c, uint32_t csr, int op, int src, uint64_t value, uint32_t next) {
    Program p;
    Add(&p, Div(5, 4), 30);
    Add(&p, csr << 20 | op << 12 | R(6, src, 0) | 0x73, value);
    Add(&p, next, kData);
    Link(&p.trace);
    return Run(p.trace, c);
  };
  const uint32_t alu = Addi(8, 0);
  for (uint32_t csr : {0x100, 0x104, 0x105, 0x140, 0x141, 0x142, 0x143, 0x144,
                       0x300, 0x304, 0x305, 0x340, 0x341, 0x342, 0x343, 0x344, 0xc01}) {
    const Result r = run(f2, csr, 2, 0, 0, alu);
    expect(r.rename[1] < r.retire[0] && r.rename[2] < r.retire[1], "open CSR drained the window");
  }
  for (uint32_t csr : {0x106, 0x145, 0x180, 0x301, 0x3a0, 0xc00}) {
    const Result r = run(f2, csr, 2, 0, 0, alu);
    expect(r.rename[1] >= r.retire[0], "stop CSR stayed open");
  }
  const Result legacy = run(old, 0x305, 2, 0, 0, alu);
  expect(legacy.rename[1] >= legacy.retire[0], "historical CSR behavior changed");
  const Result source = run(f2, 0x305, 1, 5, 0, Addi(8, 6));
  expect(source.done[1] > source.done[0] && source.done[2] > source.done[1],
         "lost a register dependency");

  auto overlaps = [&](int op, int src, uint64_t value, uint32_t next) {
    const Result r = run(f2, 0x300, op, src, value, next);
    return r.rename[2] < r.retire[1];
  };
  expect(overlaps(2, 7, 0x20000, alu), "MPRV set restarted fetch");
  expect(!overlaps(3, 7, 0x6000, alu), "FS clear did not restart fetch");
  expect(!overlaps(1, 0, 0, alu), "CSRRW to status did not restart fetch");
  for (uint32_t mem : {Ld(8, 4), Sd(8, 4)}) {
    expect(!overlaps(2, 7, 0x20000, mem), "MPRV set let younger memory through");
    expect(!overlaps(3, 7, 0x40000, mem), "SUM clear let younger memory through");
    expect(overlaps(2, 7, 2, mem), "SIE set blocked younger memory");
    expect(overlaps(7, 2, 0, mem), "immediate clear blocked younger memory");
  }
  // A new mode invalidates the fast page check even for the same VPN.
  auto reload = [&](uint64_t bits, bool small) {
    Config c = f2;
    Set(&c, "dcache", "0");
    Set(&c, "icache", "0");
    if (!small) Set(&c, "utlb", "0");
    Program p;
    Add(&p, Ld(5, 4), kData);
    Add(&p, 0x10002073 | R(6, 7, 0), bits);  // csrrs x6, sstatus, x7
    Add(&p, Ld(8, 6), kData);
    for (auto& x : p.trace.insts) x.priv = 1;
    Link(&p.trace);
    const Result r = Run(p.trace, c);
    return r.done[2] - r.done[1];
  };
  // Hold the CSR barrier constant. An SIE update alone can still overlap
  // the reload, so it is not a timing baseline for the SUM case.
  expect(reload(0x40000, true) > reload(0x40000, false), "SUM change reused an old data permission");
  expect(reload(2, true) == reload(2, false), "SIE change discarded a valid page");
  // Cold page, then a dependent load on a different 4 KiB page.
  auto second = [&](int entries, unsigned priv, uint64_t offset, bool flush) {
    Config c = f2;
    c.out.utlb2m = entries;
    c.out.mem.icache = c.out.mem.dcache = 0;
    Program p;
    Add(&p, Ld(5, 4), kData);
    if (flush) Add(&p, 0x12000073);  // sfence.vma x0,x0
    Add(&p, Ld(6, 5), kData + offset);
    for (auto& x : p.trace.insts) x.priv = priv;
    Link(&p.trace);
    return Run(p.trace, c).done.back();
  };
  expect(second(32, 3, 4096, false) < second(0, 3, 4096, false), "missed bare block");
  expect(second(32, 1, 4096, false) == second(0, 1, 4096, false), "merged distinct small pages");
  expect(second(32, 3, 1 << 20, false) == second(0, 3, 1 << 20, false), "crossed 2 MiB boundary");
  expect(second(32, 3, 4096, true) == second(0, 3, 4096, true), "kept block across SFENCE.VMA");
  // A second translated block displaces the first entry from a one-entry
  // shared TLB. The large data table can still supply the first mapping.
  auto translated = [&](int shared, uint64_t stride) {
    Config c = f2;
    c.out.utlb2m = 32;
    c.out.mem.icache = c.out.mem.dcache = c.out.mem.tlb2 = 0;
    c.out.mem.tlb = shared;
    constexpr uint64_t base = UINT64_C(0xffffffd600000000);
    Program p;
    Add(&p, Ld(5, 4), base);
    Add(&p, Ld(6, 5), base + stride);
    Add(&p, Ld(7, 6), base + 4096);
    for (auto& x : p.trace.insts) x.priv = 1;
    Link(&p.trace);
    const auto r = Run(p.trace, c);
    return r.done[2] - r.done[1];
  };
  expect(translated(1, 1 << 21) == translated(32, 1 << 21), "large hit retried the shared TLB");
  expect(translated(1, 1 << 26) > translated(1, 1 << 21), "ignored large table conflict");
  return failed;
}

int CheckL1Fills() {
  Config pooled = FromPreset("ooo2");
  pooled.out.mem.lat = 40;
  const uint64_t fill = 1 + pooled.out.mem.lat + kBeats + 1;  // request, memory, beats, replay
  Config split = pooled;
  Set(&split, "per_l1", "1");
  Config serial = split;
  Set(&serial, "misses", "1");
  int failed = 0;
  auto expect = [&](bool ok, const char* what) {
    if (ok) return;
    std::printf("FAIL L1 fills: %s\n", what);
    failed++;
  };

  // The first pair retires before either miss. The next pair wants one
  // line, and the third load wants another. Retries count only once.
  Program data;
  Add(&data, Addi(5, 0));
  Add(&data, Addi(6, 0));
  Add(&data, Ld(5, 4), kData);
  Add(&data, Ld(6, 4), kData + 8);
  Add(&data, Ld(7, 4), kData + 64);
  Link(&data.trace);
  data.trace.regions = {{"loads", 0, 4}};
  const Result old = Run(data.trace, pooled), d = Run(data.trace, split);
  expect(old.done[4] - old.done[2] == kBeats, "pooled slots allow two D misses");
  expect(d.done[2] == d.done[3] && d.dmiss == 2, "loads share the pending D line");
  expect(d.done[4] - d.done[2] == fill, "the next D line waits for the first");

  // The next fetch crosses a line. The first load uses the code page,
  // already translated. The second needs a new leaf PTE, so its walk has
  // to wait for D even after the earlier I fill releases a shared slot.
  Program both;
  both.pc += 56;
  Add(&both, Ld(5, 4), both.pc);
  Add(&both, Ld(6, 4), kData);
  Add(&both, Addi(7, 0));
  for (Inst& x : both.trace.insts) x.priv = 0;
  Link(&both.trace);
  const Result one = Run(both.trace, serial), two = Run(both.trace, split);
  expect(one.done[0] == one.rename[2] - serial.out.front + fill + 1, "shared limit of one");
  expect(two.done[0] == two.rename[2] - split.out.front + kBeats + 1, "I and D overlap");
  expect(two.done[1] - two.done[0] == 2 * fill + 1, "the walk and data each use D");

  // If both caches are filling that next instruction line, a second
  // load of it must join the D fill, even though I will finish first.
  const uint64_t next = both.trace.insts[2].pc;
  both.trace.insts[0].aux = both.trace.insts[1].aux = next;
  const Result same = Run(both.trace, split);
  expect(same.done[0] == two.done[0] && same.done[1] == same.done[0], "distinct fills of one line");

  // Reading the current instruction line as data must leave I hits alone.
  Program code;
  Add(&code, Ld(5, 4), code.pc);
  for (int i = 1; i < 16; i++) Add(&code, Addi(6, 0));
  Link(&code.trace);
  const Result hits = Run(code.trace, split);
  expect(hits.rename.back() < hits.done[0], "I hits during a D fill of the same line");

  // Start two bytes into a line. The first pair retires before the
  // second line is fetched. JALR goes back to the start of this line,
  // so only its upper half needs the next line (or the next page).
  auto crossing = [](const Config& c, bool jump, bool page) {
    Program p;
    p.pc += page ? 4096 - 62 : 2;
    const uint64_t start = p.pc;
    for (int i = 0; i < 15; i++) Add(&p, Addi(5, 0));
    Add(&p, jump ? 0x67 | R(0, 4, 0) : Addi(5, 0));
    if (jump) p.pc = start;
    Add(&p, Addi(5, 0));
    for (Inst& x : p.trace.insts) x.priv = 0;
    Link(&p.trace);
    p.trace.regions = {{"crossing", 0, 16}};
    return Run(p.trace, c);
  };
  Set(&split, "pred", "perfect");
  const Result before = crossing(split, true, false);
  Set(&split, "cross_line", "1");
  const Result jump = crossing(split, true, false), seq = crossing(split, false, false);
  expect(before.imiss == 0 && jump.imiss == 1 && jump.rename[15] == before.rename[15] + fill,
         "a jump waits for its second parcel");
  expect(jump.predictions[0].indirect.total == 1 && jump.rename[16] == jump.rename[15] + 1,
         "predict the complete jump once");
  expect(seq.imiss == 1 && seq.rename[15] == jump.rename[15] && seq.rename[16] == seq.rename[15],
         "a fall-through shares the second parcel's fetch");
  const Result page = crossing(split, true, true);
  expect(jump.walks == 0 && page.walks == 1 && page.imiss == 1 && page.rename[15] > jump.rename[15],
         "translate the second parcel on another page");
  Program target;
  Add(&target, 0x07e0006f);  // jal x0, +126, target spans two cold lines
  target.pc += 122;
  Add(&target, Addi(5, 0));
  Add(&target, Addi(6, 0));
  Link(&target.trace);
  Config jump_config = split;
  Set(&jump_config, "pred", "perfect");
  Set(&jump_config, "jumps", "1");
  const Result single = Run(target.trace, jump_config);
  Set(&jump_config, "jumps", "2");
  expect(single.rename == Run(target.trace, jump_config).rename,
         "a second jump slot cannot skip a cold target line");
  Set(&split, "icache", "0");
  const Result perfect = crossing(split, true, false);
  expect(perfect.imiss == 0 && perfect.rename[15] == perfect.rename[14] + 1,
         "a hit costs only the next fetch block");
  return failed;
}

int CheckL2Replacement() {
  // Interleave two sets. A hit on way 0 of the even set steers the next
  // replacement to way 4 (line 8). The odd set still evicts way 0 (line 1).
  TreeL2 tree;
  tree.sets.resize(2);
  for (int line = 0; line < 16; ++line) {
    if (tree.Access(line) || tree.sets[line % 2].tag[line / 2] != uint64_t(line)) {
      std::printf("FAIL tree PLRU first invalid way\n");
      return 1;
    }
  }
  if (!tree.Access(0) || tree.Access(16) || tree.Access(17) || tree.Access(8) || tree.Access(1)) {
    std::printf("FAIL tree PLRU per-set replacement\n");
    return 1;
  }

  // Timed integration. Every address collides in one eight-way L2 set
  // and one direct-mapped L1 set. Only the legacy policy evicts way 0.
  Program p;
  for (int i = 0; i < 16; i++) Add(&p, Addi(5, 5));
  for (int line : {0, 1, 2, 3, 4, 5, 6, 7, 0, 8, 0})
    Add(&p, Ld(5, 5), kData + line * 512 * 1024);
  Add(&p, Addi(5, 5));
  Link(&p.trace);
  p.trace.regions = {{"conflicts", 0, p.trace.insts.size() - 1}};
  for (const char* name : {"f2-v1-l2", "f2-v2-l2"}) {
    Config c = FromPreset(name);
    Set(&c, "icache", "0");
    Set(&c, "dcache", "1");
    Set(&c, "dways", "1");
    const Result r = Run(p.trace, c);
    const uint64_t hits = c.label == "f2-v2-l2" ? 2 : 1;
    if (r.dmiss != 11 || r.l2_hits != hits || r.l2_misses != 11 - hits) {
      std::printf("FAIL %s L2 replacement\n", name);
      return 1;
    }
  }
  return 0;
}

// Today's core: an interrupt behind a division waits until the division is done.
int CheckInterruptedDivision() {
  constexpr int kRounds = 1000, kFast = 5, kSlow = 35;
  uint64_t cycles[2];
  for (int slow = 0; slow < 2; slow++) {
    Program p;
    p.trace.name = "interrupted divisions";
    for (int i = 0; i < kRounds; i++) {
      p.pc = 0x80000000;  // always the same, so that it is in the cache
      Add(&p, Div(5, 4), slow ? kSlow : kFast);
      Add(&p, Addi(6, 0));
      p.trace.insts.back().trap = true;
    }
    Link(&p.trace);
    const Result r = Run(p.trace, FromPreset("today"));
    cycles[slow] = r.retire[2 * kRounds - 1] - r.retire[1];
  }
  if (cycles[1] - cycles[0] == (kSlow - kFast) * (kRounds - 1)) return 0;
  std::printf("FAIL today interrupted divisions: %" PRIu64 " and %" PRIu64 " cycles\n", cycles[0], cycles[1]);
  return 1;
}

// ---- Predictors on patterns they have to learn ----

// Wrong guesses in the last 700 of 7,000 rounds.
int WrongLate(const PredictorConfig& cfg, Inst (*branch)(int)) {
  Predictor p = MakePredictor(cfg);
  int wrong = 0;
  for (int i = 0; i < 7000; i++) {
    const Inst x = branch(i);
    const Guess g = Predict(&p, x);
    Train(&p, x, g);
    wrong += i >= 6300 && g.wrong;
  }
  return wrong;
}

Inst LoopOfSeven(int i) {
  Inst x = Decode(0x80000000, Beqz(5));
  x.taken = i % 7 != 6;
  return x;
}

Inst JumpToOneOfThree(int i) {
  Inst x = Decode(0x80000000, 0x67 | R(0, 5 + 1, 0));  // jr x6
  x.next = 0x80001000 + 64 * uint64_t(i % 3);
  x.taken = true;
  return x;
}

int CheckPredictionCounts() {
  // Adjacent measured intervals must count the same cache and walk
  // events as one continuous interval, leaving the warm-up out.
  Trace adjacent;
  adjacent.regions = {{"a", 1, 3}, {"b", 3, 5}, {"c", 7, 8}};
  Result totals;
  size_t region = 0;
  for (uint64_t i = 0; i <= 8; i++)
    CountEvents(adjacent, i, &region, {i, 2 * i, 3 * i, 4 * i, 5 * i, 6 * i}, &totals);
  if (totals.imiss != 5 || totals.dmiss != 10 || totals.walks != 15 || region != 3 ||
      totals.l2_hits != 20 || totals.l2_misses != 25 || totals.dirty_evictions != 30) {
    std::printf("FAIL event counts across shared region boundaries\n");
    return 1;
  }
  Program p;
  Add(&p, 0x008000ef);       // jal x1, +8
  p.pc += 4;
  Add(&p, 0x00008067);       // return to +4
  p.pc -= 8;
  Add(&p, 0x00030067);       // jr x6, no indirect prediction
  p.pc += 8;
  Add(&p, 0x00000463);       // beq x0, x0, +8
  p.pc += 4;
  Add(&p, 0x00038067);       // jr x7, destination hidden by the trap
  p.pc += 4;
  Add(&p, 0x00008067);       // return with empty stack
  p.trace.insts.back().trap = true;
  p.pc += 4;
  for (int i = 0; i < 3; i++) {
    Add(&p, kJump);          // same direct jump, cold then warm
    p.pc -= 4;
  }
  Link(&p.trace);
  p.trace.regions = {{"call", 0, 5}, {"handler", 5, 8}};
  OooConfig cfg;
  cfg.pred = {"counters:64", 0, 8};
  const Result r = RunOoo(p.trace, cfg);
  const PredictionCounts& a = r.predictions.at(0);
  const PredictionCounts& b = r.predictions.at(1);
  if (r.wrong == 4 && a.direction.total == 1 && a.direction.misses == 1 &&
      a.indirect.total == 1 && a.indirect.misses == 1 &&
      a.returns.total == 1 && a.returns.misses == 0 &&
      a.before_trap.total == 1 && a.before_trap.misses == 1 &&
      a.btb.total == 2 && a.btb.misses == 2 &&
      b.returns.total == 1 && b.returns.misses == 1 && b.btb.total == 2 && b.btb.misses == 1)
    return 0;
  std::printf("FAIL prediction counts across trap and region boundary\n");
  return 1;
}

int CheckPredictors() {
  int failed = 0;
  auto expect = [&](const char* what, int wrong, int expected) {
    if (wrong == expected) return;
    failed++;
    std::printf("FAIL %s: %d wrong guesses, expected %d\n", what, wrong, expected);
  };
  expect("counters, loop of 7", WrongLate({"counters:64", 0, 4}, LoopOfSeven), 100);
  for (const char* name : {"gshare:4096", "tage:256", "tage:4096", "tagebig:1024", "ahead:2048",
                           "ahead:2048+early", "ahead:8192+early", "ahead4:8192+early"})
    expect(name, WrongLate({name, 0, 4}, LoopOfSeven), 0);
  expect("last target, 3 targets", WrongLate({"counters:64", 1, 4}, JumpToOneOfThree), 700);
  for (int indirect : {2, 3})
    expect("path history, 3 targets", WrongLate({"counters:64", indirect, 4}, JumpToOneOfThree), 0);
  return failed + CheckPredictionCounts();
}

// ---- More of anything must not make a program slower ----

// What may still happen: with other instructions in flight the predictor
// learns in another order, the caches replace other lines, and "oldest ready
// first" does not always start the most urgent instruction. The limits are
// just above the largest losses there are: 0.03% over all programs and 1.04%
// for a single short one (Dhrystone, 43,173 cycles).
constexpr double kAllTolerance = 0.0005, kOneTolerance = 0.011;
// With `turn` a place is taken longer than its instruction needs it, and more
// instructions act on what the predictor knew before.
constexpr double kAllWithTurn = 0.002, kOneWithTurn = 0.015;

const std::vector<std::string> kInOrderSteps = {
    "lanes=1,2",
    "front=5,3,1,0",
    "queue=2,4,8",
    "btb=1,4,16,256",
    "load=4,3,2",
    "mul=4,3,2,1",
    "lat=100,40,10,1",
    "icache=2,8,32",
    "dcache=4,16,64",
    "returns=1,4,16",
    "indirect=0,1,2,3",
    "pred=counters:64,ahead4:8192+early,tage:1024,perfect",
    "victim=2,1,0",
};

const std::vector<std::string> kSteps = {
    "width=1,2,3,4,8",
    "fetch=8,16,32,64",
    "jumps=1,2,4",
    "btb=16,64,256,1024",
    "btbmiss=5,3,1",
    "front=8,5,3,1",
    "fq=4,8,16,64",
    "window=4,8,16,24,48,96,192",
    "iqint=2,4,8,32",
    "iqmem=2,4,8,32",
    "iqmul=1,2,4,8",
    "lq=2,4,8,32",
    "sq=2,4,8,32",
    "snaps=1,2,4,8,32",
    "pregs=40,48,64,96,224",
    "alus=1,2,3,4",
    "branches=1,2",
    "mems=1,2,3",
    "alu=2,1",
    "load=5,4,3,2",
    "mul=8,4,2,1",
    "recover=8,5,3,1",
    "misses=1,2,4,8",
    "lat=100,40,10,1",
    "pairbranch=0,1",
    "wholegroup=1,0",
    "guessstores=0,1",
    "halves=1,0",
    "early=0,1",
    "returns=1,4,16",
    "indirect=0,1,2",
    "pred=counters:64,tage:1024,perfect",
    "victim=2,1,0",
    "lag=8,4,0",
    "flush=8,4,2",
    "hold=2,1,0",
    "turn=4,2,1",
    "head=2,1",
    "utlb=2,8,32,64",
    "blocking=1,0",
    "sure=2,1,0",
    "learn=1,2,0",
};

int CheckSteps(const std::vector<Trace>& traces, const Config& start, bool print) {
  int failed = 0;
  const double all = start.out.turn ? kAllWithTurn : kAllTolerance;
  const double one = start.out.turn ? kOneWithTurn : kOneTolerance;
  auto compare = [&](const std::string& step, const std::string& program, uint64_t before,
                     uint64_t now, double tolerance) {
    if (double(now) <= double(before) * (1 + tolerance)) return;
    failed++;
    if (print)
      std::printf("FAIL %s %s: %s is slower, %" PRIu64 " -> %" PRIu64 " cycles\n",
                  start.label.c_str(), program.c_str(), step.c_str(), before, now);
  };
  for (const std::string& text : start.ooo ? kSteps : kInOrderSteps) {
    const std::string key = text.substr(0, text.find('='));
    if (key == "halves" && start.out.split) continue;  // two ways to share the ALUs
    std::vector<uint64_t> before, before_wrong;
    for (const std::string& value : Split(text.substr(key.size() + 1), ',')) {
      Config c = start;
      Set(&c, key, value);
      std::vector<uint64_t> now(1, 0), wrong(1, 0);  // all programs, then each one
      for (const Trace& t : traces) {
        const Result r = Run(t, c);
        now.push_back(r.retire.back());
        wrong.push_back(r.wrong);
        now[0] += now.back();
        wrong[0] += wrong.back();
      }
      for (size_t k = 0; k < before.size(); k++) {
        // A predictor is better if it guesses better. A history predictor
        // needs longer to learn than some of the short traces last.
        if (key == "pred" && wrong[k] > before_wrong[k]) continue;
        compare(key + "=" + value, k ? traces[k - 1].name : "all programs", before[k], now[k],
                k ? one : all);
      }
      before = now;
      before_wrong = wrong;
    }
  }
  return failed;
}

}  // namespace

int Check(const std::vector<Trace>& traces) {
  int failed = CheckPredictors() + CheckInterruptedDivision() + CheckSteps(traces, FromPreset("today"), true);
  failed += CheckL1Fills() + CheckCsrHead() + CheckL2Replacement();
  for (const char* name : {"ooo2", "ooo3", "ooo4", "design", "f2-v1", "f2-v1-l2", "f2-v2-l2"}) {
    const Config c = FromPreset(name);
    failed += CheckKnown(c, true) + CheckSteps(traces, c, true);
  }
  // The checks have to notice the mistake an early version made.
  Config bug = FromPreset("ooo2");
  Set(&bug, "plantbug", "1");
  if (CheckKnown(bug, false) == 0) {
    failed++;
    std::printf("FAIL the known programs do not notice the planted bug\n");
  }
  if (CheckSteps(traces, bug, false) == 0) {
    failed++;
    std::printf("FAIL the steps do not notice the planted bug\n");
  }
  for (const Trace& t : traces) {
    if (!t.marked) continue;  // cut out: the RTL started it with warm caches
    // These traces come from the core before its predictors (#180, #182) and
    // from a data cache that wrote a changed line back first (#279).
    Config c = FromPreset("today");
    Set(&c, "pred", "counters:64");
    Set(&c, "indirect", "0");
    Set(&c, "returns", "4");
    Set(&c, "victim", "2");
    const Result r = Run(t, c);
    const double diff = double(r.cycles[0]) / double(r.rtl[0]) - 1;
    std::printf("%s: in-order model %" PRIu64 " cycles, RTL %" PRIu64 "\n", t.name.c_str(),
                r.cycles[0], r.rtl[0]);
    if (std::fabs(diff) <= 0.02) continue;
    failed++;
    std::printf("FAIL %s: in-order model %+.2f%% from the RTL\n", t.name.c_str(), 100 * diff);
  }
  for (const Preset& p : kPresets) {
    std::printf("%s, cycles:", p.name);
    for (const Trace& t : traces)
      std::printf(" %s %" PRIu64, t.name.c_str(), Run(t, FromPreset(p.name)).retire.back());
    std::printf("\n");
  }
  std::printf(failed ? "core-model check: %d FAILED\n" : "core-model check: OK\n", failed);
  return failed;
}
