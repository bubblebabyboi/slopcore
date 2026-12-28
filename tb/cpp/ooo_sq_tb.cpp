// Testbench of the store queue (rtl/ooo/slop_ooo_sq.sv). It plays rename, the
// load pipe, the reorder buffer and the cache around it, with loads and stores
// to few addresses, so that everything overlaps with everything.
//
// Two references. One is a list of the stores: in every cycle it says exactly
// what the outputs must show. The other knows nothing about the circuit: it
// says what a load must read, byte by byte, from the youngest older store that
// writes the byte, else from the memory, and is compared with what the load
// pipe makes of the answer.
//
// The registers of slop_ooo_sq_top are those of the neighbours: what is driven
// here is seen by the circuit one cycle later.
#include <algorithm>
#include <deque>
#include <map>
#include <vector>

#include "Vslop_ooo_sq_top.h"
#include "ooo_tb.h"

constexpr int kLanes = 2, kStoreBits = 3;  // slop_ooo_pkg
enum Answer { kData, kLater, kRedo };

struct Address {
  uint64_t page = 0;
  int offset = 0;                 // bits 11 to 0
  uint32_t bytes = 0;             // of the aligned 8
  int Word() const { return offset >> 3; }
};
struct Store {
  int rob = 0;
  Address to;
  uint64_t data = 0;              // the register
  bool redo = false;              // the load pipe never gives it a page
  bool known = false, page = false, has = false, told = false, final = false, taken = false;
  bool sent = false;              // its data were read
  bool Whole() const { return page && has; }
  uint64_t Byte(int b) const { return data >> 8 * (b - __builtin_ctz(to.bytes)) & 255; }
};
struct Insn {
  bool is_store = false;
  int rob = 0;                    // counts to 63, as rob_t
  uint64_t n = 0;                 // number of the store; of a load, of the first store behind it
  Address from;                   // of a load
  bool done = false;
  uint64_t asked = 0;             // cycle in which it was sent to M1
};
struct Lock { bool valid = false; int rob = 0, word = 0; };  // lock_t
struct Inputs {
  Lock locks[2];
  bool search = false, is_store = false, leave = false, go = false, flush = false, ready = false;
  bool data = false;              // data_i counts
  uint64_t n = 0, go_n = 0, data_n = 0, leave_n = 0;
  bool leave_store = false;       // else it is the answer to a load
  Address address;
  size_t load = 0;                // which one of the window
  uint64_t before_n = 0;          // an atomic behind so many stores asks for older ones
  int before_word = 0;            // of these 8 bytes
  uint64_t ram = 0;               // what it read from the cache
  Answer answer = kData;
  int commits = 0;                // so many instructions of the window
};
struct Outputs {
  bool found = false;             // a load is in M2
  bool overlap = false, covers = false;
  bool locked = false;            // an atomic before it may write these 8 bytes
  Store by;                       // the store that decides
  Address address;
  uint64_t ram = 0, want = 0;     // from the cache; what the program must read
  size_t load = 0;
  bool report = false, put = false;
  bool answers = false, none = false;  // for the atomic
};
struct Mix {
  unsigned busy, stores, pipe, page, data, commit, flush, ready;
  int addresses, pages;
  bool in_order;                  // the load pipe takes the oldest one that may start
};

static Vslop_ooo_sq_top* dut;
// Store n of the program has place n: index n % PLACES, lap n / PLACES % 2.
static std::deque<Store> stores;  // from store `first` on, the last one taken by the cache too
static uint64_t first = 0, left = 0;  // left: the oldest one that is not in the cache
static std::deque<Insn> window;   // in program order, not retired
static std::map<uint64_t, uint64_t> memory;
static uint64_t old_key = 0, old_word = 0;  // before the write of the last cycle
static bool wrote = false;

static long forwarded = 0, cached = 0, just_there = 0, just_written = 0, old_ram = 0, part = 0,
            other_page = 0, no_page = 0, no_data = 0, two_ready = 0, two_final = 0,
            flushes = 0, flush_commit = 0, flush_put = 0, late = 0, full = 0, all_final = 0,
            waited = 0, data_first = 0, back_to_back = 0, again = 0, redone = 0, locked = 0, beside_lock = 0,
            none = 0, none_younger = 0, one_left = 0;

static uint64_t Place(uint64_t n) { return n % PLACES | (n / PLACES % 2) << kStoreBits; }
static Store& At(uint64_t n) { return stores[n - first]; }
static uint64_t Next() { return first + stores.size(); }
static bool Before(int a, int b) { return a != b && ((b - a) & 63) < 32; }  // places in the reorder buffer
static uint64_t Key(const Address& a) { return a.page << 9 | uint64_t(a.Word()); }
static uint64_t Word(uint64_t key) {
  const auto it = memory.find(key);
  return it != memory.end() ? it->second : key * 0x9E3779B97F4A7C15ULL;
}
static uint64_t Spread(uint32_t bytes) {
  uint64_t v = 0;
  for (int b = 0; b < 8; b++) if (bytes >> b & 1) v |= 0xFFULL << 8 * b;
  return v;
}

// What a load must read, whatever the circuit does.
static uint64_t MustRead(const Insn& x) {
  uint64_t v = Word(Key(x.from));
  for (uint64_t n = left; n < x.n; n++) {
    const Store& s = At(n);
    for (int b = 0; b < 8; b++)
      if (Key(s.to) == Key(x.from) && (s.to.bytes >> b & 1))
        v = (v & ~(0xFFULL << 8 * b)) | s.Byte(b) << 8 * b;
  }
  return v & Spread(x.from.bytes);
}

// One cycle of the reference: what the circuit shows, and what it sees, in this
// cycle. Returns what it must show in the next one.
static Outputs Step(const Outputs& now, const Inputs& in) {
  Outputs next;
  // The oldest store that is ready is told. All others wait for it.
  uint64_t told = left;
  while (told < Next() && At(told).told) told++;
  long ready = 0;
  for (uint64_t n = told; n < Next(); n++) ready += At(n).Whole();
  waited += ready > 1;

  // The atomic: every older store counts that has shown its address, also for the cycle after
  // its write. One that is a whole lap older is gone.
  next.answers = next.none = true;
  bool younger = false;
  for (uint64_t n = first; n < Next(); n++) {
    const Store& s = At(n);
    if (!s.known || s.to.Word() != in.before_word) continue;
    if (n >= in.before_n) younger = true;
    else if (in.before_n - n <= PLACES) next.none = false;
  }
  one_left += !next.none;
  none += next.none;
  none_younger += next.none && younger;

  uint64_t by = 0;                // the store that decides, and
  bool was_whole = false;
  if (in.search && !in.is_store && !in.flush) {
    next.found = true;
    next.address = in.address;
    next.ram = in.ram;
    next.load = in.load;
    next.want = MustRead(window[in.load]);
    int same = 0;
    for (uint64_t n = first; n < in.n; n++) {
      const Store& s = At(n);
      Check("test: older store without address", 0, s.known, 1);
      if (s.to.Word() != in.address.Word() || !(s.to.bytes & in.address.bytes)) continue;
      next.overlap = true;
      by = n;
      same++;
    }
    if (next.overlap) was_whole = At(by).Whole();
    if (next.overlap && At(by).taken) {
      just_written++;
      old_ram += ((in.ram ^ next.want) & Spread(in.address.bytes)) != 0;
    }
  }

  if (now.report) At(told).told = true;
  const bool page = in.leave && in.leave_store && in.answer == kData;
  if (!in.flush) {
    if (in.search && in.is_store) {
      again += At(in.n).known;
      data_first += !At(in.n).known && At(in.n).has;
      At(in.n).known = true;
    }
    if (page) At(in.leave_n).page = true;
    if (in.data) At(in.data_n).has = true;
    if (in.go) At(in.go_n).sent = true;
    two_ready += page && in.data && in.leave_n != in.data_n;
  } else {
    flushes++;
    late += in.search + in.leave + in.data + in.go;
    flush_put += now.put;
  }
  if (next.overlap) {
    next.by = At(by);
    next.covers = !(in.address.bytes & ~next.by.to.bytes) && next.by.Whole();
    just_there += next.covers && !was_whole;
  }
  if (next.found) {
    bool behind = false;
    for (const Lock& l : in.locks)
      if (l.valid && l.word == in.address.Word())
        (Before(l.rob, window[in.load].rob) ? next.locked : behind) = true;
    beside_lock += behind && !next.locked;
    if (next.locked) next.overlap = true, next.covers = false;
  }

  int finals = 0;
  for (int i = 0; i < in.commits; i++) {
    if (window[0].is_store) {
      At(window[0].n).final = true;
      finals++;
    }
    window.pop_front();
  }
  if (next.found) next.load -= size_t(in.commits);
  two_final += finals == 2;
  flush_commit += in.flush && finals;
  if (in.flush) {
    while (!stores.empty() && !stores.back().final) stores.pop_back();
    window.clear();
  }
  // The cache.
  if (!stores.empty() && stores.front().taken) {
    stores.pop_front();
    first++;
  }
  wrote = now.put && in.ready;
  if (wrote) {
    Store& s = At(left);
    old_key = Key(s.to);
    old_word = Word(old_key);
    uint64_t v = old_word;
    for (int b = 0; b < 8; b++)
      if (s.to.bytes >> b & 1) v = (v & ~(0xFFULL << 8 * b)) | s.Byte(b) << 8 * b;
    memory[old_key] = v;
    s.taken = true;
    left++;
  }
  // What the registers show now.
  next.put = left < Next() && At(left).final;
  back_to_back += wrote && next.put;
  told = left;
  while (told < Next() && At(told).told) told++;
  next.report = told < Next() && At(told).Whole();
  return next;
}

static void Compare(const Outputs& want) {
  if (want.answers) Check("no older store of these bytes", 0, dut->none_o, want.none);
  if (want.found) {
    Check("overlap", 0, dut->overlap_o, want.overlap);
    if (want.overlap) Check("covers", 0, dut->covers_o, want.covers);
    const uint64_t mask = Spread(want.address.bytes);
    if (want.covers) {
      Check("page", 0, dut->page_o, want.by.to.page);
      uint64_t v = 0;
      for (int b = 0; b < 8; b++)
        if (want.address.bytes >> b & 1) v |= want.by.Byte(b) << 8 * b;
      Check("data", 0, dut->data_o & mask, v);
    }
    // The load pipe: the data, or later.
    const bool same_page = dut->page_o == want.address.page;
    const bool done = !dut->overlap_o || (dut->covers_o && same_page);
    if (done) {
      Check("load", 0, (dut->overlap_o ? uint64_t(dut->data_o) : want.ram) & mask, want.want);
      if (want.load < window.size()) window[want.load].done = true;
    }
    forwarded += done && dut->overlap_o;
    cached += done && !dut->overlap_o;
    locked += want.locked;
    if (want.overlap && !want.locked) {
      part += (want.address.bytes & ~want.by.to.bytes) != 0;
      other_page += want.covers && !same_page;
      no_page += !want.by.page;
      no_data += !want.by.has;
    }
  }
  Check("report", 0, dut->rep_valid_o, want.report);
  if (want.report) {
    uint64_t told = left;
    while (At(told).told) told++;
    Check("report at", 0, dut->rep_at_o, uint64_t(At(told).rob));
    Check("report done", 0, dut->rep_done_o, 1);
    Check("report shut", 0, dut->rep_shut_o, 0);
    Check("report fail", 0, dut->rep_fail_o, 0);
  }
  Check("put", 0, dut->put_valid_o, want.put);
  if (want.put) {
    const Store& s = At(left);
    uint64_t v = 0;
    for (int b = 0; b < 8; b++) if (s.to.bytes >> b & 1) v |= s.Byte(b) << 8 * b;
    Check("put address", 0, dut->put_addr_o, Key(s.to));
    Check("put bytes", 0, dut->put_bytes_o, s.to.bytes);
    Check("put data", 0, dut->put_data_o & Spread(s.to.bytes), v);
  }
  Check("left", 0, dut->left_o, Place(left));
}

// Addresses that differ in one bit of the offset or of the page.
static Address NewAddress(const Mix& mix) {
  static const uint64_t page = rng() >> 20, word = rng() >> 55;
  const uint64_t k = Rnd(uint64_t(mix.addresses)), p = Rnd(uint64_t(mix.pages));
  const int size = 1 << Rnd(4);
  const int at = int(Rnd(8)) & ~(size - 1);
  Address a;
  a.page = p ? page ^ uint64_t(1) << (p * 11 + cycle / 256) % 44 : page;
  a.offset = int(k > 9 ? Rnd(512) : k ? word ^ uint64_t(1) << (k + cycle / 256) % 9 : word) << 3 | at;
  a.bytes = ((1u << size) - 1) << at;
  return a;
}

static void Rename(const Mix& mix) {
  static int rob = 0;
  for (int l = 0; l < kLanes && Percent(mix.busy) && window.size() < 24; l++) {
    Insn x;
    x.is_store = Percent(mix.stores);
    x.rob = rob;
    x.n = Next();
    if (x.is_store) {
      if (Next() - left == PLACES) { full++; break; }
      Store s;
      s.rob = rob % 32;
      s.to = NewAddress(mix);
      s.data = rng();
      s.redo = Percent(3);
      if (s.redo && Rnd(2)) s.to.bytes = 0xFEu << Rnd(7) & 255;  // misaligned
      stores.push_back(s);
    } else {
      x.from = NewAddress(mix);
    }
    rob = (rob + 1) % 64;
    window.push_back(x);
  }
}

// What the neighbours say after they saw the outputs of this cycle. The circuit
// sees it in the next one, and in this one what they said last.
static Inputs NextInputs(const Mix& mix, const Inputs& last) {
  Inputs in;
  in.ready = Percent(mix.ready);
  all_final += Next() - left == PLACES && At(Next() - 1).final;

  // Commit, in order, a store as soon as one cycle after its report.
  while (in.commits < kLanes && size_t(in.commits) < window.size() && Percent(mix.commit)) {
    const Insn& x = window[size_t(in.commits)];
    if (!(x.is_store ? At(x.n).told : x.done)) break;
    in.commits++;
  }

  // M2 of what was in M1.
  if (last.search && !last.flush) {
    in.leave = true;
    in.leave_store = last.is_store;
    in.leave_n = last.n;
    in.answer = !last.is_store ? Answer(Rnd(3)) : At(last.n).redo ? kRedo : Percent(mix.page) ? kData : kLater;
  }
  // The data of the register that was read in the last cycle.
  if (last.go && !last.flush) {
    in.data = true;
    in.data_n = last.go_n;
  }
  uint64_t n = left;
  while (n < Next() && At(n).sent) n++;
  if (n < Next() && Percent(mix.data)) {
    in.go = true;
    in.go_n = n;
  }

  // M1: a store until it has its page, a load behind stores that were there.
  if (Percent(mix.pipe)) {
    std::vector<size_t> may;
    bool known = true;
    for (size_t i = 0; i < window.size(); i++) {
      const Insn& x = window[i];
      const bool in_m2 = in.leave && in.leave_store && in.leave_n == x.n;
      if (x.is_store) {
        const Store& s = At(x.n);
        if (!s.page && !in_m2 && !(s.redo && s.known)) may.push_back(i);
        known = known && s.known;
      } else if (!x.done && known && cycle >= x.asked + 2) {
        may.push_back(i);
      }
    }
    if (!may.empty()) {
      const size_t i = may[mix.in_order || Rnd(2) ? 0 : Rnd(may.size())];
      Insn& x = window[i];
      x.asked = cycle;
      in.search = true;
      in.is_store = x.is_store;
      in.n = x.n;
      in.address = x.is_store ? At(x.n).to : x.from;
      in.load = i;
      // The cache read its RAM one cycle before M1, just before a write.
      const uint64_t key = Key(in.address);
      in.ram = wrote && key == old_key ? old_word : Word(key);
      // Atomics before and behind it, some for the same word.
      for (Lock& l : in.locks) {
        l.valid = Percent(20);
        l.rob = window[Rnd(window.size())].rob;
        l.word = Rnd(2) ? in.address.Word() : NewAddress(mix).Word();
      }
    }
  }

  in.before_n = left + Rnd(Next() - left + 1);
  in.before_word = Next() > left && Rnd(4) ? At(left + Rnd(Next() - left)).to.Word() : NewAddress(mix).Word();

  // The oldest one has to be done again: nothing else helps.
  const bool stuck = !window.empty() && window[0].is_store && At(window[0].n).redo &&
                     At(window[0].n).known;
  redone += stuck;
  in.flush = stuck || Percent(mix.flush);
  return in;
}

static void Drive(const Inputs& in) {
  dut->search_valid_i = in.search;
  dut->search_is_store_i = in.search ? in.is_store : Rnd(2);
  dut->search_store_i = in.search ? CData(Place(in.n)) : CData(Rnd(16));
  dut->search_rob_i = in.search && in.is_store ? CData(At(in.n).rob | int(Rnd(2)) << 5)
                    : in.search ? CData(window[in.load].rob) : CData(Rnd(64));
  for (int k = 0; k < 2; k++) {
    const Lock& l = in.locks[k];
    Put(dut->lock_i, 16 * k, 16, uint64_t(l.valid) << 15 | uint64_t(l.valid ? l.rob : int(Rnd(64))) << 9 |
                                     uint64_t(l.valid ? l.word : int(Rnd(512))));
  }
  dut->before_i = SData(Place(in.before_n) << 9 | uint64_t(in.before_word));
  dut->search_offset_i = in.search ? SData(in.address.offset) : SData(Rnd(4096));
  dut->search_bytes_i = in.search ? CData(in.address.bytes) : CData(Rnd(256));
  dut->leave_valid_i = in.leave;
  dut->leave_answer_i = in.leave ? CData(in.answer) : CData(Rnd(3));
  dut->leave_page_i = in.leave && in.leave_store && in.answer == kData ? At(in.leave_n).to.page : rng() >> 20;
  dut->go_valid_i = in.go;
  dut->go_store_i = in.go ? CData(Place(in.go_n)) : CData(Rnd(16));
  dut->data_i = in.data ? At(in.data_n).data : rng();
  // Who retires, in any lanes. The other lane says anything but valid.
  int lane = in.commits < kLanes ? int(Rnd(2)) : 0;
  for (int l = 0; l < kLanes; l++) {
    const int i = l - lane;
    const bool valid = i >= 0 && i < in.commits;
    Put(dut->com_valid_i, l, 1, valid);
    Put(dut->com_is_store_i, l, 1, valid ? window[size_t(i)].is_store : Rnd(2));
  }
  dut->flush_i = in.flush;
  dut->put_ready_i = in.ready;
}

int main(int argc, char** argv) {
  VerilatedContext context;
  context.commandArgs(argc, argv);
  dut = new Vslop_ooo_sq_top{&context};
  const Mix mixes[] = {
      {70, 50, 90, 80, 80, 80, 3, 60, 3, 2, false},      // everything
      {100, 50, 100, 100, 100, 100, 0, 100, 60, 2, true},  // full speed
      {100, 100, 100, 100, 100, 100, 0, 100, 60, 2, true},  // the same with stores alone
      {100, 60, 100, 95, 95, 90, 1, 15, 2, 1, false},    // the cache is slow: full
      {100, 50, 100, 30, 95, 90, 1, 60, 2, 1, false},    // pages come late
      {100, 50, 100, 95, 30, 90, 1, 60, 2, 1, false},    // data come late
      {100, 50, 100, 95, 95, 90, 1, 60, 1, 3, false},    // one offset, three pages
      {100, 60, 100, 95, 95, 90, 40, 60, 2, 1, false},   // a flush all the time
  };
  for (const Mix& mix : mixes) {
    dut->rst_ni = 0;
    Drive({});
    Clock(dut);
    Clock(dut);
    dut->rst_ni = 1;
    stores.clear();
    window.clear();
    first = left = 0;
    wrote = false;
    Inputs in;
    Outputs now;
    for (int i = 0; i < 40000; i++) {
      Compare(now);
      if (!in.flush) Rename(mix);
      const Outputs next = Step(now, in);
      const Inputs then = NextInputs(mix, in);
      Drive(then);
      Clock(dut);
      in = then;
      now = next;
    }
  }
  Happened("loads that got the data of a store", forwarded);
  Happened("of them, page or data came just in time", just_there);
  Happened("loads that found a store which went to the cache one cycle before", just_written);
  Happened("of them, too late for the RAM of the cache", old_ram);
  Happened("loads from the cache", cached);
  Happened("loads that wait: the store has only a part", part);
  Happened("  the store is in another page", other_page);
  Happened("  the store has no page yet", no_page);
  Happened("  the store has no data yet", no_data);
  Happened("loads of 8 bytes that an atomic before them may write", locked);
  Happened("the same, but the atomic is behind them", beside_lock);
  Happened("atomics with an older store of their 8 bytes", one_left);
  Happened("atomics without one", none);
  Happened("of them with one behind them", none_younger);
  Happened("stores whose data came before the address", data_first);
  Happened("stores that asked for their page again", again);
  Happened("times two stores were complete in the same cycle", two_ready);
  Happened("times a complete store waited for the report of an older one", waited);
  Happened("times two stores retired together", two_final);
  Happened("writes in two cycles after each other", back_to_back);
  Happened("times without a free place", full);
  Happened("cycles with every place final", all_final);
  Happened("flushes", flushes);
  Happened("of them, with a store that retires", flush_commit);
  Happened("of them, with a store on its way to the cache", flush_put);
  Happened("of them, because a store has to be done again", redone);
  Happened("words of the others in the cycle of a flush", late);
  return Finish(dut, "store queue");
}
