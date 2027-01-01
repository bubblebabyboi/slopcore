// Random test of the data cache of the out-of-order core (#191), without the
// registers of slop_ooo_dcache_top, because what comes next depends on what it says.
//
// The reference is a memory: `now` has every store that the cache has taken, `mem`
// what it has written to the bus. Beside it only a list of the lines that must be
// there, made from what went over the bus. Loads, stores of the queue, the head and
// the walker come at once, to a few lines that fight for the same sets, some of them
// with the same bits that pick the way.
//
// Another part asks for one word after the other and knows for each of them whether
// it hits: the rule for the line that has to go.
#include <algorithm>
#include <deque>
#include <map>
#include <memory>
#include <set>
#include <unordered_map>
#include <vector>

#include "Vslop_ooo_dcache_harness.h"
#include "mbus_model.h"
#include "ooo_tb.h"

namespace {

using u64 = uint64_t;
#ifdef SLOP_DCACHE_COPY
constexpr bool kCopyWait = true;
#else
constexpr bool kCopyWait = false;
#endif
constexpr u64 kLine = WAYS * 8, kCached = 0x80000000;
#ifdef C1_PA_BITS
constexpr int kPaBits = C1_PA_BITS;
#else
constexpr int kPaBits = 56;
#endif
constexpr u64 kDevice = 0x10000000, kTable = 0x10001000;  // a page of devices; page tables that are not cached
enum { LOAD, STORE, CLEAN };
enum { OUT, MAYBE, IN };                                  // is a line in the cache?

u64 LineOf(u64 a) { return a & ~(kLine - 1); }
u64 SetOf(u64 a) { return a / kLine % SETS; }
u64 PartOf(u64 a) { return a / kLine / SETS % (1u << PART); }
bool SamePlace(u64 a, u64 b) { return ((a ^ b) / 8) % (SETS * WAYS) == 0; }
u64 DeviceWord(u64 a) { return a * 0x100000001B3; }

struct Memory {
  std::unordered_map<u64, u64> words;
  u64 Read(u64 a) const {
    const auto it = words.find(a & ~u64(7));
    return it != words.end() ? it->second : (a & ~u64(7)) * 0x9E3779B97F4A7C15;
  }
  void Write(u64 a, uint8_t bytes, u64 data) {
    u64 v = Read(a);
    for (int b = 0; b < 8; b++)
      if (bytes >> b & 1) v = (v & ~(u64(0xFF) << 8 * b)) | (data & u64(0xFF) << 8 * b);
    words[a & ~u64(7)] = v;
  }
};
struct Load {
  bool valid = false, awake = true;
  u64 addr = 0;
  int funct3 = 3;
  bool ones = false;
  bool certain = true;        // may fetch its line
  u64 x = 0, since = 0;       // the cycle in which it was in X, and of its first try
  bool early = false;         // its word was there in M1, but not the line
  bool comes = false;         // the cache said that its line is on its way
  bool may_miss = false;      // even if the line is there,
  bool lent = false;          // or because the head or the walker has waited for long,
  long near = 0;              // or because the old line is read while the last three words of this one come
  int gap = 4;                // cycles between two loads that lose their turn for it
  bool no_page = false;       // the MMU does not have it yet
  bool other = false;         // the data come from somewhere else:
  u64 data = 0;
};
struct Store {
  u64 addr, data;
  uint8_t bytes;
};
struct Access {               // of the head or the walker
  bool on = false, lock = false, refused = false, wrote = false;
  int op = LOAD;
  u64 addr = 0, data = 0, since = 0;
  uint8_t bytes = 0xFF;
  bool amo = false;           // this read is the first half of an AMO, or
  bool second = false;        // this write the second one
  bool asked = false;         // it has asked at least once
  bool guess = false;         // a walk that may be for a wrong guess, now
  bool guessed = false;       // and in the last cycle
};
struct Mix {                  // how often, in percent
  int load, store, head, walk;
};

std::unique_ptr<Vslop_ooo_dcache_harness> dut;
std::unique_ptr<MbusModel> bus;
Memory now, mem;
std::vector<u64> pool;        // the lines to choose from
std::map<u64, int> there;
std::set<u64> asked;          // lines that somebody wants and may have

Load x, m1, m2;               // the load pipe
std::deque<Load> resting;     // loads that try again
std::deque<Store> queue;      // of stores. The front one is on the port, if put_valid
bool put_valid = false, took = false;     // took: in the last cycle, this one:
Store last_put{};
Access head, walk, left;      // left: a walk that was dropped. It may still write
u64 later_at = 0;             // the table that the last walk was not given, because it was a guess
u64 dropped_at = 0;           // the address of the last walk that was dropped: it may still be read
Access soon;                  // what the head asks for next. It says so while it waits
u64 then_at = 0;              // where it goes behind that, most times
int stream = -1;              // the head does only this, one word after the other,
int hop = 8;                  // so many bytes on, in the same line: 4 are one half of a word,
bool paced = false;           // and says it one cycle ahead, not while it waits,
int pause = 0;                // after so many cycles without a request, as between two segments
bool early = false;           // the queue had stores in the last cycle: the head gets no device
bool asks = false, asked_before = false;  // the head, in this cycle and in the last one
bool said = false;            // it said in the last cycle where it goes
std::deque<Access> devices;   // what has to reach them, in this order
bool cached = true, dropping = false;
bool answered = false;                    // the walker, in the last cycle
u64 over_at = 0;                          // the last answer to the head
u64 back_at = 0;                          // until then the head has no translation
bool one_by_one = false;      // no load gets its data from somewhere else
bool filling = false, writing = false;    // what is on the bus: a line,
bool reading = false;                     // or one word that is read
u64 coming = 0, came_at = 0;              // the line, and when its last word came
bool arrives = false;                     // it has come, but the tags do not say so yet
int words = 0;                            // of it, so far
u64 gathers = 0;                          // the line that stores have written before it is there: these
unsigned gathered = 0;                    // words of it, where this was before:
u64 before[WAYS];
u64 whole_at = 0;                         // when the last line came without memory
struct {
  int words = 0;
  u64 addr = 0;
} run;                                    // stores to one word after the other, most times whole lines
bool steady = false;                      // the store queue always has the next one
int wake_after = 0;                       // cycles from a hint to the next try. 0: some tries come without one, too
unsigned wakes = 0;                       // bit i: in i cycles
unsigned wakes_own = 0;                   // the same for those with `comes`
u64 own_at = 0;                           // the last hint for them
u64 leaves = 0;                           // the line that is written back before that
u64 patience = 100000;                    // so many cycles may the head or the walker wait
long read_for = 0, back_for = 0;          // the last fetch for which a load lost its turn; which wrote a line back
struct Change {
  u64 at, addr, old;
  uint8_t bytes;
};
std::deque<Change> changes;               // the last stores of head or walker, the newest in front
u64 lent_at = 0;
u64 nobody_at = 0;                        // the last cycle in which neither head nor walker wanted something
bool pulse = false;
u64 pulse_at = 0;
struct {
  bool valid, counted, read;
} last{};                                 // did load_o say something in the last cycle, and was there a load?
u64 lost_until = 0;                       // a word may be read until then for a walk that was dropped
int misses = 0;                           // counted since the last line was fetched
std::deque<u64> news;                     // what the load pipe has to hear of
struct {
  long own, lost_early, joined, whole, partly, back_joined, hits, no_page, two_loads, hits_early, hits_filling, hits_writing,
      no_line, no_right, swap, read_out, clash, taken_over, lent, puts,
      puts_filling, puts_writing, puts_in_a_row, head_reads, head_writes, quick_reads, reads_at_once,
      quick_writes, all_used, cleans, walk_reads, walk_writes, later, guess_reads, refused, refused_writes, paused, gone, dropped, device_reads,
      device_writes, table_reads, table_writes, fetches, same_part, evictions, written_back, resets, uncached,
      amos, early_reads, early_writes, early_devices, puts_beside, puts_between,
      waited;    // cycles in which a line is missing, and neither memory is asked for it nor an old line leaves
} n;

// A line is on its way: it was asked for, or stores have written all of it.
void Comes(u64 line) {
  Check("a line that somebody wants", 0, asked.count(line), 1);
  Check("a line that is not there", 0, there[line] == IN, 0);
  Check("a load loses its turn only for a line that is written back", 0, read_for != n.fetches || back_for == read_for, 1);
  Check("each line that comes is counted once", 0, misses, 1);
  if (gathered) Check("the next line is the one that has taken stores", 0, line, gathers);
  for (const Load& l : resting)
    if (!l.awake && l.comes) Check("a load that was told that its line comes: it is this one", 0, LineOf(l.addr), line);
  misses = 0;
  n.fetches++;
  coming = line;
  there[line] = OUT;                       // no more doubt
}
// What memory gets for a word of a line that goes: not the stores that are for its next stay.
u64 Leaving(u64 a) {
  return LineOf(a) == gathers && (gathered >> a % kLine / 8 & 1) ? before[a % kLine / 8] : now.Read(a);
}

// ---- What goes over the bus ----
u64 BusRead(u64 addr, uint8_t bytes, bool, bool burst) {
  reading = !burst;
  if (addr < kCached) {
    Check("one word of a device, whole for a table", 0, !burst && (addr < kTable || bytes == 0xFF), 1);
    if (addr >= kTable) {
      n.table_reads++;
      Check("a table that the walker wants", 0, asked.count(addr), 1);
      return mem.Read(addr);
    }
    if (devices.empty() || devices.front().op != LOAD || devices.front().addr != addr ||
               devices.front().bytes != bytes) {
      Check("a device is read once, in order, as asked", 0, addr, devices.empty() ? 0 : devices.front().addr);
    } else {
      devices.pop_front();
      n.device_reads++;
    }
    return DeviceWord(addr);
  }
  Check("whole lines, if they are cached", 0, burst, cached);
  if (cached && addr % kLine == 0) {
    Comes(addr);
    Check("a line that stores have not written", 0, gathered == (1u << WAYS) - 1, 0);
    n.partly += gathered != 0;
    filling = true;
    words = 0;
  }
  return mem.Read(addr);
}
void BusWrite(u64 addr, uint8_t bytes, u64 data) {
  if (addr >= kTable && addr < kCached) {
    n.table_writes++;
  } else if (addr < kCached) {
    if (devices.empty() || devices.front().op != STORE || devices.front().addr != addr ||
        devices.front().bytes != bytes || devices.front().data != data) {
      Check("a device is written once, in order, as asked", 0, addr, devices.empty() ? 0 : devices.front().addr);
    } else {
      devices.pop_front();
      n.device_writes++;
    }
    return;
  }
  if (cached && addr >= kCached) {
    writing = addr % kLine != kLine - 8;   // no answer behind the last word
    Check("whole words go back", 0, bytes, 0xFF);
    Check("they are what was written", 0, data, Leaving(addr));
    n.back_joined += data != now.Read(addr);
    if (addr % kLine == 0) {
      n.written_back++;
      back_for = n.fetches;
      if (arrives) {
        Check("a line goes back when another one of its set has come", 0, SetOf(addr), SetOf(coming));
        leaves = addr;
      } else if (!(head.on && head.op == CLEAN)) {
        Check("a line goes back when it has left", 0, there[addr] == IN, 0);
        there[addr] = OUT;
      }
    }
  }
  mem.Write(addr, bytes, data);
}

// The new line is there, and another one of its set may be gone: the one with the
// same bits that pick the way, else nobody knows which, unless there was room.
void Arrive() {
  int lines = 0;
  u64 same = 0;
  for (const auto& [line, is] : there)
    if (is != OUT && SetOf(line) == SetOf(coming)) {
      lines++;
      if (PartOf(line) == PartOf(coming)) same = line;
    }
  const bool sure = same && there[same] == IN;
  if (same) there[same] = OUT;
  if (sure) {
    n.same_part++;
  } else if (lines >= WAYS) {
    n.evictions++;
    for (auto& [line, is] : there)
      if (is == IN && SetOf(line) == SetOf(coming)) is = MAYBE;
  }
  if (leaves) {
    Check("the line that goes back is the one that has left", 0, there[leaves] == IN, 0);
    there[leaves] = OUT;
    leaves = 0;
  }
  there[coming] = IN;
  asked.erase(coming);
  arrives = false;
  gathered = 0;
}

// ---- What comes in ----
u64 AnyWord() { return pool[Rnd(pool.size())] + 8 * Rnd(WAYS); }
void AnyBytes(u64* addr, uint8_t* bytes) {
  const int size = int(Rnd(4));
  const u64 low = Rnd(8) >> size << size;
  *addr += low;
  *bytes = uint8_t(((1u << (1 << size)) - 1) << low);
}
Load AnyLoad() {
  Load l;
  const int size = int(Rnd(4));
  l.valid = true;
  // Some to a word that is just being written.
  l.addr = ((!queue.empty() || took) && Percent(20) ? (took ? last_put.addr : queue.front().addr) & ~u64(7)
                                                     : AnyWord()) + (Rnd(8) >> size << size);
  l.funct3 = size == 3 || Percent(50) ? size : size + 4;
  l.ones = l.funct3 == 2 && Percent(50);
  l.certain = Percent(80);
  l.since = cycle;
  return l;
}

void Inputs(const Mix& mix) {
  if (arrives && cycle == came_at + 3) {
    Check("a hint that the line is there", 0, own_at > came_at, 1);
    Arrive();
  }

  // Loads: X, then M1 with the search in the queue, then M2
  m2 = m1;
  m1 = x;
  // The word was there in M1, but not the line.
  m1.early = LineOf(m1.addr) == coming &&
             ((filling && words > int(m1.addr % kLine / 8)) || (arrives && cycle == came_at + 1));
  x = Load();
  const auto next = std::find_if(resting.begin(), resting.end(), [](const Load& l) { return l.awake; });
  if (next != resting.end() && (wake_after || Percent(90))) {
    x = *next;
    resting.erase(next);
    if (Percent(20)) x.certain = true;
  } else if (resting.size() < 6 && Percent(mix.load)) {
    x = AnyLoad();
  }
  x.x = cycle;
  x.may_miss = false;
  if (arrives && cycle == came_at + 1 && SetOf(x.addr) == SetOf(coming)) x.may_miss = true, n.swap += x.valid;
  x.near = filling && words + 3 >= WAYS ? n.fetches : 0;
  // It needs more than the store that is just being written has.
  const auto more = [](uint8_t bytes) { return ((1 << (1 << (x.funct3 & 3))) - 1) << (x.addr & 7) & ~bytes; };
  if (took && SamePlace(last_put.addr, x.addr)) {
    x.may_miss |= more(last_put.bytes);
    (x.may_miss ? n.clash : n.taken_over) += x.valid;
  }
  if (!changes.empty() && changes[0].at + 1 == cycle && SamePlace(changes[0].addr, x.addr))
    x.may_miss |= more(changes[0].bytes);
  x.lent = nobody_at + 3 < cycle;
  x.gap = head.on && head.op == CLEAN ? 3 : 4;     // the first line of CLEAN goes 3 cycles after its start
  dut->ask_valid_i = x.valid;
  dut->ask_offset_i = (x.valid ? x.addr : rng()) & 0x3FFF;
  dut->ask_funct3_i = x.valid ? x.funct3 : int(Rnd(8));
  dut->ask_ones_i = x.ones;
  if (m1.valid) {
    m1.other = (!one_by_one && Percent(2)) || (took && ((last_put.addr ^ m1.addr) & 0xFF8) == 0);
    for (const Store& s : queue) m1.other |= ((s.addr ^ m1.addr) & 0xFF8) == 0;
    m1.no_page = !one_by_one && Percent(2);
    m1.data = rng();
  }
  dut->page_ok_i = m2.valid && !m2.no_page;
  dut->page_i = (m2.valid ? m2.addr : Rnd(u64(1) << 56)) >> 12;
  dut->page_other_i = m2.valid && m2.other;
  dut->page_data_i = m2.data;
  dut->page_fetch_i = m2.valid && m2.certain && !m2.other && !m2.no_page;
  if (dut->page_fetch_i) asked.insert(LineOf(m2.addr));

  // Stores. The port has what next_i named when the last one was taken
  dut->put_valid_i = put_valid;
  if (put_valid) {
    dut->put_addr_i = queue.front().addr >> 3;
    dut->put_bytes_i = queue.front().bytes;
    dut->put_data_i = queue.front().data;
    asked.insert(LineOf(queue.front().addr));
  }
  if (!head.on && !soon.on && queue.size() < 8 && Percent(mix.store)) {
    Store s{AnyWord(), rng(), 0};
    AnyBytes(&s.addr, &s.bytes);
    s.addr &= ~u64(7);
    if (!run.words && Percent(5)) run = {int(1 + Rnd(3 * WAYS)), s.addr & (Percent(80) ? ~(kLine - 1) : ~u64(0))};
    if (run.words) {
      s = {run.addr, s.data, uint8_t(steady || Percent(97) ? 0xFF : s.bytes)};
      run.words--;
      run.addr += 8;
      if (run.addr % kLine == 0) run.addr = steady ? run.addr : LineOf(AnyWord());
    }
    queue.push_back(s);
  }

  // The head. Most times it says a cycle ahead, or longer, where it goes, but that may be
  // wrong. It may ask while the queue has stores, but none of the same 8 bytes, and then
  // it must not get a device: it says so for one cycle longer than it is true.
  const bool was_early = early;
  if (!head.on && soon.on) {
    head = soon;
    head.since = cycle;
    soon = Access();
    then_at = LineOf(head.addr) + (head.addr + (stream >= 0 ? u64(hop) : 8 * Rnd(3))) % kLine;
    if (stream < 0 && head.addr >= kCached && Percent(30)) then_at = AnyWord();
    if (head.op != CLEAN && head.addr < kCached) devices.push_back(head);
  }
  if (!soon.on && (queue.empty() || (stream < 0 && !head.on)) && !(head.on && (paced || head.amo || head.second)) &&
      cycle > over_at + pause &&
      (stream >= 0 || Percent(mix.head))) {
    soon.on = true;
    soon.op = Percent(4) ? CLEAN : int(Rnd(2));
    soon.addr = Percent(30) ? kDevice + 8 * Rnd(512) : AnyWord();
    if (head.addr >= kCached && Percent(60))                       // a vector, or an AMO
      soon.addr = (Percent(70) ? then_at : head.addr) & ~u64(7);
    AnyBytes(&soon.addr, &soon.bytes);
    if (stream >= 0) {
      soon.op = stream;
      soon.addr = then_at;
      soon.bytes = hop != 4 ? 0xFF : then_at & 4 ? 0xF0 : 0x0F;
    }
    soon.data = rng();
    soon.amo = stream < 0 && soon.op == LOAD && Percent(50);
    for (const Store& s : queue)
      if (soon.op == CLEAN || ((s.addr ^ soon.addr) & 0xFF8) == 0) soon.on = false;
  }
  dut->head_pre_i = (soon.on && (stream >= 0 || Percent(70))) || (head.on && head.amo && asked_before);
  const u64 near_it = head.addr + (stream >= 0 ? 0 : 8 * Rnd(3) - 8);
  dut->head_pre_addr_i = (soon.on && (stream >= 0 || Percent(95)) ? soon.addr
                          : head.on && head.amo ? head.addr : near_it) >> 3 & 0x1FF;
  // Two cycles ahead, right or wrong. That costs the stores of the queue a cycle, and a
  // vector load never comes before them, so not often while there are some.
  // A vector load has no older store left, so not while Fill measures how fast stores go.
  dut->head_then_i = stream >= 0 || (!steady && Percent(!queue.empty() ? 5 : head.on ? 90 : 30));
  dut->head_then_addr_i = (stream >= 0 || Percent(90) ? then_at : rng()) >> 3 & 0x1FF;
  // Said in every cycle: the line may be gone again before it is used.
  if (head.on && head.op != CLEAN && head.addr >= kCached) asked.insert(LineOf(head.addr));
  // An answer to the walker changes the TLB. So the MMU has no translation for the head
  // in the next cycle (FPGA_TIMING), and its request goes away. In a program with
  // many pages it was gone for up to 19 cycles. CLEAN has no address.
  // Between the two halves of an AMO it stays.
  if (head.on && stream < 0 && !paced && !head.second && Percent(3)) back_at = cycle + 1 + Rnd(20);
  asks = head.on && (head.op == CLEAN || head.second ||
                     (!answered && (cycle >= back_at || dut->head_works_o)));
  n.paused += head.on && !asks;
  n.gone += head.on && !asks && !answered;
  // It notices one cycle later than the cache that it goes to a device.
  if (was_early && head.addr < kCached && head.asked) n.early_devices += asks, asks = false;
  head.asked |= asks;
  dut->head_req_i = asks;
  dut->head_early_i = early;
  early = !queue.empty();
  dut->head_addr_i = head.on ? head.addr : rng();
  dut->head_op_i = head.op;
  dut->head_bytes_i = head.bytes;
  dut->head_data_i = head.data;

  // The walker. After a drop it asks for something else, or for nothing
  if (dropping) {
    if (walk.op == STORE) left = walk;
    dropped_at = walk.addr;
    walk = Access();
  }
  if (!walk.on && Percent(dropping ? 50 : mix.walk)) {
    walk.on = true;
    walk.addr = Percent(5) ? kTable + 8 * Rnd(512) : AnyWord();
    if (later_at && Percent(50)) walk.addr = later_at;    // the same page again
    later_at = 0;
    walk.refused = Percent(10);
    walk.since = cycle;
    // A guess gets no table that is not cached. It may turn out to be right meanwhile.
    walk.guess = Percent(40) && walk.addr != dropped_at;
    if (walk.guess && walk.addr < kCached) asked.erase(walk.addr);
  }
  walk.guessed = walk.guess;
  if (walk.guess && walk.op == LOAD && Percent(1)) walk.guess = false;
  if (walk.on && !walk.refused && !(walk.guess && !(cached && walk.addr >= kCached)))
    asked.insert(walk.addr < kCached ? walk.addr : LineOf(walk.addr));
  dropping = walk.on && Percent(2);
  n.dropped += dropping;
  dut->walk_req_i = walk.on;
  dut->walk_ok_i = walk.on && (walk.lock || cycle > walk.since);
  dut->walk_allow_i = !walk.refused;
  dut->walk_lock_i = walk.lock;
  dut->walk_drop_i = dropping;
  dut->walk_guess_i = walk.on ? walk.guess : Rnd(2);
  dut->walk_addr_i = walk.addr;
  dut->walk_we_i = walk.op == STORE;
  dut->walk_data_i = walk.data;
  if (!head.on && !walk.on) nobody_at = cycle;
}

// ---- What it says ----
u64 Extend(const Load& l, u64 word) {
  const int bits = 8 << (l.funct3 & 3);
  word >>= 8 * (l.addr & 7);
  if (bits < 64) {
    word &= (u64(1) << bits) - 1;
    if (l.funct3 < 4 && (word >> (bits - 1) & 1)) word |= ~u64(0) << bits;
  }
  return l.ones ? word | 0xFFFFFFFF00000000 : word;
}

void CheckLoad() {
  if (!m2.valid) return;
  if (m2.no_page) {
    n.no_page++;
    resting.push_back(m2);
    return;
  }
  if (m2.other) {
    Check("data from somewhere else", 0, dut->data_o, Extend(m2, m2.data));
    return;
  }
  int& is = there[LineOf(m2.addr)];
  if (dut->hit_o) {
    u64 word = now.Read(m2.addr);          // but without the stores that came after its X
    for (const Change& c : changes)
      if (m2.x <= c.at && c.addr == (m2.addr & ~u64(7))) word = c.old;
    Check("data of a load", 0, dut->data_o, Extend(m2, word));
    Check("a hit in a line that is there, or of a word that has come", 0, is != OUT || m2.early, 1);
    if (is != OUT) is = IN;
    n.hits++;
    n.hits_early += is == OUT;
    n.hits_filling += filling;
    n.hits_writing += writing;
    return;
  }
  if (m2.x == whole_at) m2.near = n.fetches;    // the old line is read in this cycle
  if (!m2.may_miss && is == IN) {          // of four cycles in a row the others get one
    const bool lent = m2.lent && (!lent_at || lent_at + m2.gap <= m2.x);
    const bool read = m2.near && read_for != m2.near;
    Check("a load finds a line that is there", 0, lent || read, 1);
    if (!read) lent_at = m2.x, n.lent++;
    if (!lent && read) read_for = m2.near, n.read_out++;
  }
  if (filling && !m2.early) Check("a load hears whether its line is on its way", 0, dut->comes_o, LineOf(m2.addr) == coming);
  n.lost_early += filling && m2.early && !dut->comes_o;
  if (dut->comes_o) Check("a line that comes is not there", 0, is == IN, 0);
  m2.comes = dut->comes_o;
  n.no_line += is != IN;
  n.no_right += is == OUT && !m2.certain;
  if (is == IN) news.push_back(cycle);
  Check("a load gets its data some day", 0, cycle - m2.since < 20000, 1);
  m2.awake = false;
  if (cycle - m2.since < 20000) resting.push_back(m2);
}

void CheckHint() {
  if (dut->again_o && !pulse) {
    pulse_at = cycle;
    wakes |= 1u << wake_after;
  }
  pulse = dut->again_o;
  if (dut->again_own_o) {
    Check("a hint for loads of the line that comes: only behind a word of it", 0, filling ? words > 0 : arrives, 1);
    own_at = cycle;
    wakes_own |= 1u << wake_after;
    n.own++;
  }
  if (dut->idle_o) wakes_own = 0;          // they were for the last line
  const bool timer = !wake_after && cycle % 16 == 0;
  for (Load& l : resting) l.awake |= timer || ((l.comes ? wakes_own : wakes) & 1);
  wakes >>= 1;
  wakes_own >>= 1;
  for (; !news.empty() && news.front() + 3 == cycle; news.pop_front())
    Check("a hint that a load may try again", 0, pulse_at > news.front(), 1);
}

// load_o and miss_o, in every cycle (CheckAnswers has store_o). A word that the walker gets
// from the cache is read one cycle before its answer, and the answer to a walk that was
// dropped never comes.
void CheckEvents() {
  const auto from_cache = [](const Access& a) { return a.op == LOAD && cached && a.addr >= kCached; };
  if (last.valid) {
    const bool walked = dut->walk_grant_o && !walk.refused && from_cache(walk);
    const bool lost = last.counted && !last.read && !walked && cycle <= lost_until;
    if (lost) lost_until = 0;
    Check("a load is counted when its word is read", 0, last.counted, last.read || walked || lost);
  }
  if (dropping && !walk.refused && from_cache(walk)) lost_until = cycle + 3;
  const bool hit = dut->hit_o && m2.valid && !m2.other && !m2.no_page;
  const bool side = (dut->head_rsp_o && from_cache(head)) || (reading && dut->bus_rsp_valid_i);
  last = {true, bool(dut->load_o), hit || side};
  n.two_loads += hit && side;
  misses += dut->miss_o;
}

void CheckAnswers() {
  took = dut->put_ready_o;
  if (took) {
    Check("a store that is taken is counted", 0, dut->store_o, 1);
    Check("a store is taken that is there", 0, put_valid && !walk.lock, 1);
    Check("no store goes while the head is at work, or between the halves of an AMO", 0,
          (head.on && (asked_before || head.second)) || said, 0);
    n.puts_beside += head.on && asks;
    n.puts_between += head.on && !asks;
    last_put = queue.front();
    const u64 line = LineOf(last_put.addr), word = last_put.addr % kLine / 8;
    if (dut->joins_o) {
      Check("a store for a line that is not there writes a whole word", 0, last_put.bytes, 0xFF);
      Check("it is not there", 0, there[line] == IN, 0);
      if (gathered) Check("stores for one such line only", 0, line, gathers);
      Check("and not when it is on its way", 0, filling || arrives, 0);
      there[line] = OUT;
      gathers = line;
      if (!(gathered >> word & 1)) before[word] = now.Read(last_put.addr);
      gathered |= 1u << word;
      n.joined++;
    } else {
      Check("it goes into a line that is there", 0, there[line] != OUT, 1);
      there[line] = IN;
    }
    now.Write(last_put.addr, last_put.bytes, last_put.data);
    queue.pop_front();
    news.push_back(cycle);
    n.puts++;
    n.puts_filling += filling;
    n.puts_writing += writing;
    static u64 last = 0;
    n.puts_in_a_row += last + 1 == cycle;
    last = cycle;
  }
  if (dut->store_o) {                      // the core's testbench listens to this one, too
    Access* const who = left.op == STORE && !left.wrote && dut->store_data_o == left.data ? &left
                        : walk.lock ? &walk : &head;
    const Store s = took ? last_put : Store{who->addr, who->data, who->bytes};
    Check("the store that others see", 0,
          dut->store_addr_o == s.addr && dut->store_bytes_o == s.bytes && dut->store_data_o == s.data, 1);
    if (!took) {
      Check("a store of the head or walker, once", 0, who->on && who->op == STORE && !who->wrote, 1);
      who->wrote = true;
      if (s.addr >= kTable) {
        const u64 old = now.Read(s.addr);
        changes.push_front({cycle, s.addr & ~u64(7), old, s.bytes});
        if (changes.size() > 4) changes.pop_back();
        if (who != &head) Check("nothing between look and write of the walker", 0, old, s.data ^ 0x40);
        now.Write(s.addr, s.bytes, s.data);
      }
    }
  }
  if (dut->head_rsp_o) {
    Check("an answer that the head waits for", 0, dut->head_req_i, 1);
    Check("a device only behind the stores of the queue", 0, head.addr < kCached && head.op != CLEAN && !queue.empty(), 0);
    if (!queue.empty()) (head.op == LOAD ? n.early_reads : n.early_writes)++;
    if (head.op == LOAD) {
      Check("data for the head", 0, dut->side_data_o,
            head.addr < kCached ? DeviceWord(head.addr) : now.Read(head.addr));
      n.head_reads++;
      n.quick_reads += head.since + 1 == cycle;
      n.reads_at_once += head.since == cycle;
    } else if (head.op == STORE) {
      Check("the store of the head is done", 0, head.wrote, 1);
      n.head_writes++;
      n.quick_writes += head.since + head.second == cycle;
    } else {
      for (const auto& [a, v] : now.words) Check("memory after CLEAN", 0, mem.Read(a), v);
      n.cleans++;
    }
    head.on = head.amo;
    over_at = cycle;
    if (head.amo) {                        // now it writes, at once
      head.amo = false;
      head.second = true;
      head.op = STORE;
      head.data = rng();
      head.since = cycle;
      if (head.addr < kCached) devices.push_back(head);
      n.amos++;
    }
  }
  answered = dut->walk_grant_o;
  if (dut->walk_later_o && !dropping) {
    Check("only a guess is told to come again, and only for a table that is not cached", 0,
          walk.on && walk.guessed && walk.op == LOAD && !walk.refused && !(cached && walk.addr >= kCached), 1);
    Check("it does not get an answer, too", 0, dut->walk_grant_o, 0);
    n.later++;
    later_at = walk.addr;
    walk = Access();
  }
  if (dut->walk_grant_o && !dropping) {
    left = Access();                       // one at a time: that one is over
    Check("an answer that the walker waits for", 0, walk.on, 1);
    const bool again = walk.op == LOAD && !walk.refused && Percent(40), guess = walk.guess;
    const u64 data = dut->walk_rdata_o;
    if (walk.refused) {
      Check("the PMP's no comes when the head does not ask, or cannot", 0, dut->head_req_i && !walk.lock, 0);
      (walk.lock ? n.refused_writes : n.refused)++;
    } else if (walk.op == LOAD) {
      Check("data for the walker", 0, data, now.Read(walk.addr));
      n.walk_reads++;
      n.guess_reads += walk.guess;
    } else {
      Check("the store of the walker is done", 0, walk.wrote, 1);
      n.walk_writes++;
    }
    const u64 addr = walk.addr;
    walk = Access();
    if (again) {
      walk.on = walk.lock = true;
      walk.op = STORE;
      walk.addr = addr;
      walk.data = data ^ 0x40;
      walk.guess = guess;
      walk.refused = Percent(5);           // it may read the table and not write it
      walk.since = cycle;
    }
  }
  if (head.on) Check("the head gets an answer in time", 0, cycle - head.since < patience, 1);
  if (walk.on) Check("the walker gets an answer in time", 0, cycle - walk.since < patience, 1);
}

void Cycle(const Mix& mix) {
  Inputs(mix);
  MbusDrive(bus.get(), dut.get());
  dut->eval();
  CheckLoad();
  CheckHint();
  CheckEvents();
  CheckAnswers();
  // Now it is known which store comes next. While one waits, next_i says nothing about it.
  const bool same = put_valid && !took;
  put_valid = same || (!queue.empty() && (steady || Percent(90)));
  constexpr int places = SETS * WAYS > 512 ? 2048 : 512;
  dut->next_i = put_valid && !same ? queue.front().addr >> 3 & (places - 1) : Rnd(places);
  dut->eval();
  asked_before = asks;
  said = dut->head_pre_i || dut->head_then_i;
  const auto req = MbusSample(dut.get());
  n.waited += misses && !dut->bus_req_valid_o && !dut->whole_o;
  words += dut->bus_rsp_valid_i;
  if (dut->bus_rsp_valid_i && dut->bus_rsp_last_i) {
    if (filling) {
      arrives = true;
      came_at = cycle;
      news.push_back(cycle);
    }
    filling = reading = false;
  }
  if (dut->whole_o) {
    Comes(gathers);
    Check("a line comes without memory if stores have written all of it", 0, gathered, (1u << WAYS) - 1);
    n.whole++;
    whole_at = came_at = cycle;
    arrives = true;
    news.push_back(cycle);
  }
  Clock(dut.get());
  bus->Edge(req);
}

// Everything that is in the cache and not in memory is lost.
void Reset(const MbusConfig& config) {
  bus = std::make_unique<MbusModel>(config, BusRead, BusWrite);
  now = mem;
  there.clear();
  asked.clear();
  resting.clear();
  queue.clear();
  devices.clear();
  news.clear();
  x = m1 = m2 = Load();
  head = walk = left = soon = Access();
  lent_at = leaves = gathers = later_at = dropped_at = 0;
  gathered = 0;
  whole_at = 0;
  run = {};
  read_for = back_for = 0;
  n.fetches++;                             // an unfinished one does not count
  nobody_at = cycle;
  put_valid = took = dropping = answered = filling = writing = reading = arrives = pulse = false;
  early = asks = asked_before = said = false;
  last = {};
  lost_until = 0;
  misses = 0;
  changes.clear();
  dut->ask_valid_i = dut->page_ok_i = dut->page_fetch_i = dut->page_other_i = 0;
  dut->put_valid_i = dut->head_req_i = dut->head_pre_i = dut->head_then_i = 0;
  dut->walk_req_i = dut->walk_ok_i = dut->walk_lock_i = dut->walk_drop_i = 0;
  dut->bus_rsp_valid_i = dut->bus_req_ready_i = 0;
  dut->cache_en_i = cached;
  dut->rst_ni = 0;
  for (int i = 0; i < 2; i++) Clock(dut.get());
  dut->rst_ni = 1;
  n.resets++;
}

// Lines of four sets with few different PART bits. Half of them are at the top of
// the address space.
void AnyPool() {
  pool.clear();
  for (int i = 0; i < 2 * WAYS; i++) {
    const u64 base = i % 2 ? u64(1) << (kPaBits - 1) : kCached;
    const u64 tag = (base + (Rnd(3) << (i % 2 ? kPaBits - 4 : 29))) / kLine / SETS;
    for (int s = 0; s < std::min(SETS, 4); s++)
      pool.push_back((((tag >> PART << PART) + Rnd(1u << std::min(PART, 5))) * SETS + u64(s)) * kLine);
  }
}

void Drain() {
  for (int i = 0; i < 20000 && (!resting.empty() || x.valid || m1.valid || m2.valid || !queue.empty() ||
                                head.on || soon.on || walk.on || filling || writing || arrives || gathered); i++)
    Cycle({0, 0, 0, 0});
  Check("nothing is left to do", 0, resting.empty() && queue.empty() && !head.on && !walk.on, 1);
  for (int i = 0; i < 5; i++) Cycle({0, 0, 0, 0});
}

// Fill every set and way. Preserve lines with the same tag and page offset
// in all four banks. A stale hint can appear to hit in the wrong bank.
void Banks(const MbusConfig& config) {
  Reset(config);
  one_by_one = true;
  for (int i = 0; i < SETS + 5; ++i) Cycle({0, 0, 0, 0});
  for (int pass = 0; pass < 2; ++pass) {
    const long before = n.fetches;
    for (int i = 0; i < SETS * WAYS; ++i) {
      Load l;
      l.valid = true;
      l.addr = kCached + i * kLine;
      l.since = cycle;
      resting.push_back(l);
      Drain();
    }
    Check("all banks hold their full capacity", pass, n.fetches - before, pass ? 0 : SETS * WAYS);
  }
  one_by_one = false;

  // Drain leaves the speculative two-cycle lookahead randomized. Disable
  // it before driving pins so it cannot reserve the store queue's port.
  dut->head_then_i = 0;
  // Drive an incorrect hint for both a resident and an absent tag.
  // No fill is allowed even if the other bank has no matching line.
  for (int page = 0; page < 4; ++page) {
    const u64 address = kCached + 4096 * page;
    for (int cold = 0; cold < 2; ++cold) {
      dut->ask_valid_i = 1;
      dut->ask_offset_i = (address ^ 4096) & 0x3fff;
      dut->ask_funct3_i = 3;
      Clock(dut.get());
      dut->ask_valid_i = 0;
      Clock(dut.get());
      dut->page_ok_i = dut->page_fetch_i = 1;
      dut->page_other_i = 0;
      dut->page_i = (address >> 12) + cold * 32;
      dut->eval();
      Check("stale bank cannot hit or join", page, dut->hit_o || dut->comes_o, 0);
      Clock(dut.get());
      dut->page_ok_i = dut->page_fetch_i = 0;
      Check("stale bank wakes for retry", page, dut->again_o, 1);
      Check("stale bank cannot allocate", page, dut->miss_o || !dut->idle_o, 0);
      Clock(dut.get());
      dut->ask_valid_i = 1;
      dut->ask_offset_i = address & 0x3fff;
      Clock(dut.get());
      dut->ask_valid_i = 0;
      Clock(dut.get());
      dut->page_i = address >> 12;
      dut->page_ok_i = dut->page_fetch_i = 1;
      dut->eval();
      Check("physical retry hits", page, dut->hit_o, 1);
      Check("physical retry returns the correct word", page, dut->data_o, now.Read(address));
      Clock(dut.get());
      dut->page_ok_i = dut->page_fetch_i = 0;
      Clock(dut.get());
    }
  }

  // Probe the other two tag copies on a resident bank-zero word. Compare
  // both the hit and the alias combinationally without issuing a store.
  dut->head_pre_i = 1;
  dut->head_pre_addr_i = 0;
  Clock(dut.get());
  dut->head_pre_i = 0;
  dut->head_req_i = 1;
  dut->head_op_i = STORE;
  dut->head_addr_i = kCached;
  dut->eval();
  Check("quick head store sees low word", 0, dut->head_rsp_o && dut->store_o, 1);
  dut->head_addr_i = kCached | (u64(1) << 37);
  dut->eval();
  Check("quick head store rejects alias", 0, dut->head_rsp_o || dut->store_o, 0);
  dut->head_req_i = 0;
  dut->next_i = 0;
  Clock(dut.get());
  dut->put_valid_i = 1;
  dut->put_addr_i = kCached >> 3;
  dut->eval();
  Check("store queue sees low word", 0, dut->put_ready_o && dut->store_o, 1);
  dut->put_addr_i = (kCached | (u64(1) << 37)) >> 3;
  dut->eval();
  Check("store queue rejects alias", 0, dut->put_ready_o || dut->store_o, 0);
  dut->put_valid_i = 0;
}

// Write the last word of the upper window. Even when its resident tag is
// compact, no other physical page with matching low bits can hit. A second
// line with identical set and PART bits forces this one out, dirty.
void Boundary(const MbusConfig& config) {
  Reset(config);
  one_by_one = true;
  for (int i = 0; i < SETS + 5; ++i) Cycle({0, 0, 0, 0});
  const u64 address = (u64(1) << kPaBits) - 8;
  const u64 data = ~mem.Read(address);
  queue.push_back({address, data, 0xFF});
  Drain();
  for (int bit = 37; bit < 56; ++bit) {
    dut->ask_valid_i = 1;
    dut->ask_offset_i = address & 0x3fff;
    dut->ask_funct3_i = 3;
    Clock(dut.get());
    dut->ask_valid_i = 0;
    Clock(dut.get());
    dut->page_ok_i = 1;
    dut->page_fetch_i = 0;  // Probe only. Upper addresses may be outside both windows.
    dut->page_other_i = 0;
    dut->page_i = (address ^ (u64(1) << bit)) >> 12;
    dut->eval();
    Check("high address cannot alias or join", bit, dut->hit_o || dut->comes_o, 0);
    Clock(dut.get());
    dut->page_ok_i = 0;
    Check("probe cannot allocate", bit, dut->miss_o || !dut->idle_o, 0);
    Clock(dut.get());
  }
  const auto load = [](u64 a) {
    Load l;
    l.valid = true;
    l.addr = a;
    l.since = cycle;
    resting.push_back(l);
    Drain();
  };
  const long before = n.written_back;
  load(address);
  Check("dirty line still resident", 0, mem.Read(address), ~data);
  load(address - (u64(1) << PART) * SETS * kLine);
  for (int i = 0; i < 100 && mem.Read(address) != data; ++i) Cycle({0, 0, 0, 0});
  Check("one dirty eviction near top of window", 0, n.written_back - before, 1);
  Check("write-back keeps all physical bits", 0, mem.Read(address), data);
  load(address);
  one_by_one = false;
}

// A load in every cycle, and all of them hit: head and walker get their turn all the same.
void Crowd(const MbusConfig& config) {
  pool = {kCached};
  Reset(config);
  queue.push_back({kCached, rng(), 0xFF});
  Drain();
  patience = 500;
  for (int i = 0; i < 3000; i++) Cycle({100, 0, 20, 20});
  Drain();
  patience = 100000;
}

// The head alone, one word after the other: a load in two cycles, a store in one. The first
// one has to wait for the line, and the head says all the time where it goes next. Paced, as
// for a vector, it says so in a cycle of its own, and gets the word in the next one.
void Stream(const MbusConfig& config) {
  pool = {kCached};
  Reset(config);
  then_at = kCached;
  for (const int kind : {0, 1, 2, 3, 6, 10, 18}) {
    const int op = kind & 1 ? STORE : LOAD;
    paced = kind & 2;
    hop = kind & 4 ? 4 : kind & 8 ? 24 : 8;
    pause = kind & 16 ? 2 : 0;
    const long& done = op == LOAD ? n.head_reads : n.head_writes;
    stream = op;
    for (int i = 0; i < SETS + 100; i++) Cycle({0, 0, 0, 0});
    const long before = done;
    for (int i = 0; i < 1000; i++) Cycle({0, 0, 0, 0});
    stream = -1;
    const long least = pause ? 250 : op == LOAD || paced ? 500 : 1000;
    Check("accesses of the head in 1000 cycles", 0, done - before >= least, 1);
    Drain();
  }
  paced = false;
  hop = 8;
  pause = 0;
}

// The store queue alone, one word after the other, twice over more lines than the cache has. Only the
// first line has to come from memory: the cache has seen then that all of a line is written.
void Fill(const MbusConfig& config, int most) {
  pool = {kCached};
  Reset(config);
  Drain();
  steady = true;
  const int lines = 2 * SETS * WAYS;
  const long before = n.fetches - n.whole;
  for (int turn = 0; turn < 2; turn++) {
    const u64 since = cycle;
    run = {lines * WAYS, kCached};
    while (run.words) Cycle({0, 100, 0, 0});
    Drain();
    Check("cycles to write many lines", 0, cycle - since <= u64(lines * most + SETS + 40), 1);
  }
  Check("lines that are fetched only to be written", 0, n.fetches - n.whole - before, 1);
  // Behind a line that was written, one store: it does not wait for more of them for long.
  queue.push_back({kCached + kLine * (lines + 1), rng(), 0xFF});
  const u64 since = cycle;
  Drain();
  Check("a store that is alone", 0, cycle - since <= u64(3 * (config.lat_max + WAYS) + 16), 1);
  Check("its line is fetched", 0, n.fetches - n.whole - before, 2);
  steady = false;
}

// A copy: the loads of one line, then the stores of the line before, `gap` cycles apart. The
// default policy forgets the last whole line on the intervening load miss. The copy
// predictor remembers it. Allow one extra read per line for the default policy.
//
// Then what must not get slower because the cache waits for the rest of a line: lines that
// come in two halves far apart (it learns that), and a load beside stores that never
// write the rest.
void Copy(const MbusConfig& config, int gap, int most) {
  pool = {kCached};
  Reset(config);
  Drain();
  steady = one_by_one = true;
  const int lines = SETS * WAYS;
  const auto load = [](u64 line) {
    for (int w = 0; w < WAYS; w++) {
      Load l;
      l.valid = l.certain = true;
      l.addr = kCached + line * kLine + 8 * u64(w);
      l.since = cycle;
      resting.push_back(l);
    }
  };
  int patient = 5000;            // cycles: in vain so often, and the cache hangs
  const auto finish = [&] {
    for (; patient && (!resting.empty() || x.valid || m1.valid || m2.valid); patient--) Cycle({0, 0, 0, 0});
    if (patient) patient = 5000;
  };
  const auto store = [&](u64 line, int from, int words) {
    for (int w = from; w < from + words; w++) {
      queue.push_back({kCached + line * kLine + 8 * u64(w), rng(), 0xFF});
      for (; patient && gap && !queue.empty(); patient--) Cycle({0, 0, 0, 0});
      for (int i = 0; i < gap; i++) Cycle({0, 0, 0, 0});
    }
  };
  // CLEAN compares every dirty word with the reference memory before a reset
  // can discard it. Keep this outside the cycle and traffic measurements.
  const auto verify = [] {
    soon = Access();
    soon.on = true;
    soon.op = CLEAN;
    Drain();
  };
  long before = n.fetches - n.whole;
  u64 since = cycle;
  for (int i = 0; i <= lines; i++) {
    if (i < lines) load(u64(i));
    if (i > 0) store(u64(lines + i - 1), 0, WAYS);
    finish();
  }
  Drain();
  const long copied = n.fetches - n.whole - before;
  std::printf("  a copy of %d lines, %d cycles between two stores: %llu cycles, %ld lines fetched\n", lines, gap,
              (unsigned long long)(cycle - since), copied);
  if (!kCopyWait) most += config.lat_max + WAYS;
  Check("cycles to copy many lines", 0, cycle - since <= u64(lines * most + 2 * most), 1);
  if (kCopyWait) Check("lines that are fetched only to be written", 0, copied <= lines + 1, 1);
  else Check("default fetches both source and destination", 0, copied, 2 * lines);

  int fresh = 2 * lines;         // the next line that nobody has touched
  const int halves = 256;
  before = n.waited;
  store(u64(fresh), 0, WAYS / 2);
  for (int i = 0; i < halves; i++) {
    store(u64(fresh + i), WAYS / 2, WAYS / 2);
    store(u64(fresh + i + 1), 0, WAYS / 2);
    load(u64(fresh + halves + 1 + i));
    finish();
    for (int k = 0; k < 40; k++) Cycle({0, 0, 0, 0});
  }
  Drain();
  fresh += 2 * halves + 1;
  std::printf("  %d lines written in two halves: the cache waits %ld cycles for the rest of a line\n", halves, n.waited - before);
  Check("cycles that the cache waits for stores in vain", 0, n.waited - before <= 2 * halves, 1);

  for (const int again : {0, 500}) {
    store(u64(fresh), 0, WAYS);
    for (int i = 0; i <= again; i++) store(u64(fresh + 1), 0, 1);
    for (int i = 0; i < WAYS + 4; i++) Cycle({0, 0, 0, 0});
    load(u64(fresh + 2));
    since = cycle;
    finish();
    Check("cycles of a load beside a line that never gets whole", 0,
          cycle - since <= u64(2 * (config.lat_max + 2 * WAYS) + 40), 1);
    Drain();
    fresh += 3;
  }
  verify();

  // With the bus free, a miss on word one after a whole line waits through
  // the store and four idle cycles by default. The copy predictor skips it.
  Reset(config);
  Drain();
  store(0, 0, WAYS);
  Drain();
  before = n.waited;
  store(1, 1, 1);
  Drain();
  Check("cycles waiting for a line that starts at word one", 0, n.waited - before, kCopyWait ? 0 : 5);

  // Two lines whose first word comes far ahead of the others, then four
  // written in full. Word one above broke the default history, so only the
  // copy predictor waits on the first slow line. Both wait on the second.
  for (int i = 2; i < 4; i++) {
    before = n.waited;
    store(u64(i), 0, 1);
    Drain();
    Check("waited for the rest of the slow line", i, n.waited > before, kCopyWait || i == 3);
    store(u64(i), 1, WAYS - 1);
    Drain();
  }
  before = n.whole;
  for (int i = 4; i < 8; i++) store(u64(i), 0, WAYS);
  Drain();
  Check("whole lines after two slow lines", 0, n.whole - before >= 3, 1);
  verify();
  Check("the cache goes on", 0, patient != 0, 1);
  steady = one_by_one = false;
}

// A load alone, for each word of a line that is not there: it does not wait for the words
// behind its own. But it does if a line with the same PART bits is in the set. Then it hears
// nothing before that: a try that is too early only takes time.
void Early(const MbusConfig& config) {
  pool = {kCached};
  Reset(config);
  for (int i = 0; i < 2 * SETS; i++) Cycle({0, 0, 0, 0});
  one_by_one = true;
  wake_after = 2;                          // as in the load pipe
  for (int i = 0; i < 4 * WAYS; i++) {
    const u64 line = i < 2 * WAYS ? i : i % 2 << PART;
    const bool same = i > 2 * WAYS;        // the PART bits of the last line
    Load l;
    l.valid = l.certain = true;
    l.addr = kCached + line * SETS * kLine + 8 * (i % WAYS);
    l.since = cycle;
    resting.push_back(l);
    const long before = n.hits_early, tries = n.no_line;
    const u64 since = cycle;
    while ((!resting.empty() || x.valid || m1.valid || m2.valid) && cycle - since < 1000) Cycle({0, 0, 0, 0});
    Check("cycles until it has its word", 0, cycle - since <= u64(same ? 17 : 12 + std::max(i % WAYS - 4, 0)), 1);
    Check("it has its word before the line is there", 0, n.hits_early - before, !same);
    Check("tries that find nothing", 0, n.no_line - tries, 1);
    Drain();
  }
  // Behind it one for the next word and one for another line. The hint with the first word is
  // for the first two only. The third one asks for its line as soon as the first line is in.
  for (int i = 0; i < 2 * WAYS; i++) {
    const long tries = n.no_line;
    for (int k = 0; k < 3; k++) {
      Load l;
      l.valid = l.certain = true;
      l.addr = kCached + ((4 * WAYS + 2 * i + k / 2) * SETS + k / 2) * kLine + 8 * k;
      l.since = cycle;
      resting.push_back(l);
    }
    const u64 since = cycle;
    while (!resting.empty() || x.valid || m1.valid || m2.valid) Cycle({0, 0, 0, 0});
    Check("cycles for three loads and two lines", 0, cycle - since, 24);
    Check("tries that find nothing", 0, n.no_line - tries, 4);
    Drain();
  }
  wake_after = 0;
  one_by_one = false;
}

// One word after the other. The model has the lines of each set by way.
void Victims(int words) {
  struct Way {
    u64 line = 0;
    bool used = false;
  };
  std::vector<std::vector<Way>> sets(SETS, std::vector<Way>(WAYS));
  std::vector<u64> lines;
  for (int i = 0; i < 3 * WAYS; i++)
    lines.push_back(kCached + (u64(i) + Rnd(4) * (1u << PART)) * SETS * kLine + Rnd(2) * kLine);
  long hit = 0;
  one_by_one = true;
  for (int i = 0; i < words; i++) {
    const u64 line = lines[std::min(Rnd(lines.size()), Rnd(lines.size()))];
    auto& ways = sets[SetOf(line)];
    auto at = std::find_if(ways.begin(), ways.end(), [&](const Way& w) { return w.line == line; });
    const bool want = at != ways.end();
    if (!want) {
      const auto find = [&](auto rule) { return at = std::find_if(ways.begin(), ways.end(), rule); };
      if (find([&](const Way& w) { return w.line && PartOf(w.line) == PartOf(line); }) == ways.end() &&
          find([](const Way& w) { return !w.line; }) == ways.end() &&
          find([](const Way& w) { return !w.used; }) == ways.end()) {
        for (Way& w : ways) w.used = false;
        at = ways.begin();
        n.all_used++;
      }
      at->line = line;
    }
    at->used = true;
    hit += want;
    const long before = n.fetches;
    if (Percent(70)) {
      Load l;
      l.valid = true;
      l.addr = line + 8 * Rnd(WAYS);
      l.since = cycle;
      resting.push_back(l);
    } else {
      queue.push_back({line + 8 * Rnd(WAYS), rng(), 0xFF});
    }
    Drain();
    Check("a line is fetched if it had to go before, and only then", 0, u64(n.fetches - before), !want);
  }
  std::printf("  %d words one by one: %ld hits\n", words, hit);
}

}  // namespace

int main(int argc, char** argv) {
  auto context = std::make_unique<VerilatedContext>();
  context->randReset(2);
  context->commandArgs(argc, argv);
  dut = std::make_unique<Vslop_ooo_dcache_harness>(context.get());
  const int turns = argc > 1 && argv[1][0] != '+' ? std::atoi(argv[1]) : 5;
  const MbusConfig buses[] = {{1, 1, 0, 100, 1}, {1, 12, 0, 100, 2}, {1, 8, 3, 60, 3}, {30, 50, 0, 100, 4}, {1, 3, 6, 25, 5}};
  const Mix mixes[] = {{90, 40, 5, 5}, {50, 90, 2, 2}, {95, 5, 0, 0}, {30, 20, 40, 40}, {100, 100, 20, 20}, {10, 10, 10, 60}};
  for (int turn = 0; turn < turns; turn++)
    for (const MbusConfig& config : buses)
      for (const Mix& mix : mixes) {
        AnyPool();
        Reset(config);
        paced = Percent(50);
        for (int i = 0; i < 12000; i++) Cycle(mix);
        if (Percent(50)) Drain();
      }
  // Without the cache: the head and the walker go to memory.
  cached = false;
  for (const MbusConfig& config : buses) {
    Reset(config);
    const long before = n.head_reads + n.head_writes + n.walk_reads;
    for (int i = 0; i < 3000; i++) Cycle({0, 0, 60, 60});
    Drain();
    n.uncached += n.head_reads + n.head_writes + n.walk_reads - before;
  }
  cached = true;
  Crowd(buses[0]);
  Stream(buses[0]);
  Fill(buses[0], WAYS + 4);
  Fill(buses[3], WAYS + 80);
  Copy(buses[0], 0, 4 * WAYS + 12);
  Copy(buses[3], 0, 2 * WAYS + 70);
  Copy(buses[3], 2, 6 * WAYS + 80);
  if (WAYS == 8) Early(buses[0]);          // shorter lines are there sooner than the load tries again
  AnyPool();
  for (int i = 0; i < 4; i++) {
    Reset(buses[0]);
    Victims(750);
  }

  if (SETS == 256 && WAYS == 8) {
    Banks(buses[0]);
    Boundary(buses[0]);
  }
  Happened("times all lines of a set were used", n.all_used);
  Happened("loads hit", n.hits);
  Happened("of them for a line that was on its way", n.hits_early);
  Happened("while a line was on its way", n.hits_filling);
  Happened("hints for loads of a line that was on its way", n.own);
  Happened("loads whose word had come, but the RAMs were not read", n.lost_early);
  Happened("while a line was written back", n.hits_writing);
  Happened("loads without their line", n.no_line);
  Happened("of them not allowed to fetch it", n.no_right);
  Happened("loads in X when a line of their set goes in", n.swap);
  Happened("loads that lost their turn because an old line was read", n.read_out);
  Happened("loads of a word that was being written", n.taken_over);
  Happened("loads that needed more than was being written", n.clash);
  Happened("loads whose cycle the head or the walker got", n.lent);
  Happened("loads whose page was not there", n.no_page);
  Happened("loads that hit in the cycle of one of the head, counted as one", n.two_loads);
  Happened("stores of the queue", n.puts);
  if (WAYS > 2) Happened("of them while a line was on its way", n.puts_filling);
  Happened("while a line was written back", n.puts_writing);
  Happened("one cycle after another one", n.puts_in_a_row);
  Happened("for a line that was not there", n.joined);
  Happened("lines that stores had written, not fetched", n.whole);
  Happened("lines of which they had written a part", n.partly);
  Happened("words written back when a store for the next stay of the line had come", n.back_joined);
  Happened("loads of the head", n.head_reads);
  Happened("of them answered in the cycle of the request", n.reads_at_once);
  Happened("in the one after it", n.quick_reads);
  Happened("stores of the head", n.head_writes);
  Happened("of them answered in the cycle of the request", n.quick_writes);
  Happened("AMOs that have read", n.amos);
  Happened("loads of the head before older stores", n.early_reads);
  Happened("stores of the head before older stores", n.early_writes);
  Happened("cycles in which a device waits for older stores", n.early_devices);
  Happened("stores of the queue in the first cycle of a request of the head", n.puts_beside);
  Happened("while the head waits for its page or for them", n.puts_between);
  Happened("CLEANs", n.cleans);
  Happened("loads of the walker", n.walk_reads);
  Happened("stores of the walker", n.walk_writes);
  Happened("walks that may be a guess and read the cache", n.guess_reads);
  Happened("that are given up: their table is not cached", n.later);
  Happened("walks that the PMP refuses", n.refused);
  Happened("writes of the walker that it refuses", n.refused_writes);
  Happened("requests of the head that go away for a cycle", n.paused);
  Happened("cycles in which they are gone for longer", n.gone);
  Happened("walks that nobody wants any more", n.dropped);
  Happened("devices read", n.device_reads);
  Happened("devices written", n.device_writes);
  Happened("page tables outside of the cache", n.table_reads);
  Happened("of them written", n.table_writes);
  Happened("lines fetched", n.fetches);
  Happened("in the place of one with the same bits that pick the way", n.same_part);
  Happened("in the place of another one", n.evictions);
  Happened("lines written back", n.written_back);
  Happened("accesses with the cache off", n.uncached);
  char name[64];
  std::snprintf(name, sizeof name, "[data cache%s, %d sets, %d ways, %d bits pick the way]",
                kCopyWait ? " copy" : "", SETS, WAYS, PART);
  const int wrong = Finish(dut.get(), name);
  dut.reset();
  return wrong;
}
