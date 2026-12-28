// Today's core, cycle by cycle, from rtl/core/slop_core.sv and the caches:
// fetch buffer, queue of two in ID, two lanes, one memory port, a pipeline
// that stops as a whole while MEM waits. A wrong path is not in the trace;
// only the code it fetches is modelled, none of its loads.
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <deque>

#include "model.h"

namespace {

constexpr uint64_t kNever = ~UINT64_C(0);

// One transaction at a time; cycle numbers are when the first beat is sent.
struct Bus {
  uint64_t free_at = 0;
  int lat = 1;
  Cache l2;       // no lines: none
  int l2lat = 0;
};

// Sends a request at the first possible cycle >= now. A line that comes back
// from the L1 is taken to be in the L2 still.
bool Send(Bus* bus, uint64_t now, uint64_t* last_beat, bool write, uint64_t line) {
  if (now < bus->free_at) return false;
  int lat = bus->lat;
  if (!bus->l2.lines.empty()) {
    const bool hit = write || Find(&bus->l2, line);
    lat = bus->l2lat + (hit ? 0 : lat);
    if (!hit) Insert(&bus->l2, line);
  }
  // A read answers after `lat`, one beat per cycle. A write sends its beats
  // first and gets one answer.
  *last_beat = write ? now + kBeats - 1 + lat : now + lat + kBeats - 1;
  bus->free_at = *last_beat + 1;
  return true;
}

struct ICache {
  Cache tags;
  uint64_t lookup = kNever;  // line of the request being looked up
  uint64_t miss = kNever;    // line being filled
  bool requested = false;
  uint64_t replay_at = 0;    // cycle of the lookup after the refill
};

// Data cache: rtl/core/slop_dcache.sv, with the look-ahead and the store
// buffer of one entry.
struct DCache {
  enum State { kIdle, kLookup, kReadVictim, kWriteBack, kWait, kFill } state = kIdle;
  Cache tags;
  uint64_t until = 0;       // last cycle of the current state
  uint64_t line = 0;        // line being filled
  bool ahead = false, ahead_data = false;
  uint64_t ahead_dw = 0;    // doubleword read ahead in the last cycle
  bool store_buffered = false;
  int order = kVictimFirst;
  bool victim = false;      // a line that is written back behind the fill
};

struct Access {
  uint64_t addr = 0;  // tagged with the address space
  bool store = false;
  bool valid = false;
  bool walker = false;
};

// One cycle of the data cache. `op` is the access waiting for an answer,
// `next` the one EX (or the second phase of an AMO) announces. Returns
// true in the cycle op is answered.
bool StepDCache(DCache* d, Bus* bus, const Access& op, const Access& next, uint64_t now,
                uint64_t* misses) {
  bool done = false, looked_up = false;
  bool slow = false;
  if (d->state == DCache::kIdle && op.valid) {
    const bool match = d->ahead && !op.walker && d->ahead_dw == op.addr >> 3 &&
                       (d->ahead_data || op.store);
    if (match) looked_up = true;
    else slow = true;
  } else if (d->state == DCache::kLookup) {
    looked_up = true;
  }
  const bool port_free = (d->state == DCache::kIdle && !slow) || d->state == DCache::kLookup;
  bool drain = false;
  if (d->state == DCache::kIdle) {
    const bool store_now = op.valid && op.store;
    drain = d->store_buffered && (store_now || (!slow && !(next.valid && !next.store)));
  } else if (d->state == DCache::kLookup) {
    drain = d->store_buffered && !(next.valid && !next.store);
  } else if (d->state == DCache::kReadVictim || d->state == DCache::kWait) {
    drain = d->store_buffered;
  }
  d->ahead = port_free && next.valid;
  d->ahead_data = d->ahead && !next.store && !drain;
  d->ahead_dw = next.addr >> 3;
  if (drain) d->store_buffered = false;

  if (slow) d->state = DCache::kLookup;
  if (looked_up) {
    Cache::Line* line = Find(&d->tags, op.addr >> kLineShift);
    if (line) {
      done = true;
      d->state = DCache::kIdle;
      if (op.store) {
        line->dirty = true;
        d->store_buffered = true;
      }
    } else {
      ++*misses;
      d->line = op.addr >> kLineShift;
      const bool dirty = Insert(&d->tags, d->line);
      if (dirty && d->order == kVictimFirst) {
        d->state = DCache::kReadVictim;
        d->until = now + kBeats + 1 + (d->store_buffered ? 1 : 0);
      } else {
        d->state = DCache::kWait;
        d->victim = dirty;
      }
      return false;
    }
  } else if (d->state == DCache::kReadVictim && now == d->until) {
    d->state = DCache::kWriteBack;
    d->until = kNever;
    return false;
  }
  if (d->state == DCache::kWriteBack) {
    if (d->until == kNever) Send(bus, now, &d->until, true, 0);
    else if (now == d->until) d->state = DCache::kWait;
  } else if (d->state == DCache::kWait) {
    if (Send(bus, now, &d->until, false, d->line)) {
      d->state = DCache::kFill;
      d->until += 1;  // replay
      if (d->victim) bus->free_at += kBeats;
      if (d->victim && d->order == kVictimBehind)
        bus->free_at += bus->l2.lines.empty() ? bus->lat : bus->l2lat;
      d->victim = false;
    }
  } else if (d->state == DCache::kFill && now == d->until) {
    d->state = DCache::kLookup;
  }
  return done;
}

// Page walks, one at a time through the data cache.
struct Walker {
  bool active = false, fetch = false;
  uint64_t va = 0;
  int level = 0, leaf = 0;
  uint64_t second = 0;  // no walk: the second level of the TLB answers then
};

Access WalkAccess(const Walker& w) {
  Access a;
  a.valid = w.active && !w.second;
  a.walker = true;
  a.addr = PteAddress(w.va, w.level);
  return a;
}

struct Slot {
  size_t index;
  uint64_t ready;  // cycle it may leave ID from
};

struct Issued {
  size_t index;
  uint64_t ex;  // pipeline time in EX
};

bool PlainPair(uint8_t c) {
  return c == kAlu || c == kBext || c == kMul || c == kMulh || c == kLoad || c == kStore ||
         c == kBranch || c == kJal || c == kJalr;
}

bool Depends(const Inst& younger, const Inst& older) {
  return older.rd != 0 && (younger.rs1 == older.rd || younger.rs2 == older.rd ||
                           younger.rs3 == older.rd || younger.rd == older.rd);
}

bool PrivilegedCsrWrite(const Inst& x) { return WritesCsr(x) && (x.insn >> 28 & 3) != 0; }

}  // namespace

int FpCycles(const Inst& x) {
  const uint32_t op = x.insn & 127;
  if (op != 0x53) return 7;  // fused multiply-add
  const bool d = x.insn >> 25 & 1;
  switch (x.insn >> 27) {
    case 0x00: case 0x01: case 0x02: return 5;
    case 0x03: case 0x0b: return d ? 32 : 17;
    case 0x04: case 0x1e: return 1;
    case 0x1c: return (x.insn >> 12 & 7) == 0 ? 1 : 2;
    case 0x05: case 0x14: return 2;
    default: return 3;  // conversions
  }
}

Result RunInOrder(const Trace& t, const InOrderConfig& cfg) {
  const std::vector<Inst>& in = t.insts;
  const size_t n = in.size();
  Result r;
  r.retire.assign(n, 0);

  Predictor pred = MakePredictor(cfg.pred);
  // These run cycle by cycle, like the RTL.
  const bool timed = pred.kind == Predictor::kAhead, timed_jumps = cfg.pred.indirect == 3;
  Jpred jumps(cfg.pred.returns);
  auto looks_taken = [&](const Inst& x, bool second) {
    if (timed_jumps && x.cls == kJalr && !x.ret) return jumps.known;
    return LooksTaken(pred, x, second);
  };
  std::vector<Guess> guess(n);
  Bus bus;
  bus.lat = cfg.mem.lat;
  if (cfg.mem.l2) bus.l2 = MakeCache(cfg.mem.l2 * 1024 / 64 / cfg.mem.l2ways, cfg.mem.l2ways);
  bus.l2lat = cfg.mem.l2lat;
  ICache ic;
  ic.tags = MakeCache(cfg.mem.icache * 1024 / 64 / cfg.mem.iways, cfg.mem.iways, cfg.mem.used);
  DCache dc;
  dc.order = cfg.victim;
  dc.tags = MakeCache(cfg.mem.dcache * 1024 / 64 / cfg.mem.dways, cfg.mem.dways, cfg.mem.used);
  Tlb tlb = MakeTlb(cfg.mem.tlb, cfg.mem.tlb2, cfg.mem.fence);
  Walker walk;
  uint64_t asid = 0;

  // Fetch.
  size_t f = 0;                         // next instruction to hand to ID
  bool have[2] = {false, false};        // doubleword of pc, and the next one
  bool pending = false, drop = false;   // request on its way / not wanted any more
  int pending_slot = 0;
  bool wrong_path = false;
  uint64_t lost_pc = 0;                 // where fetch is on the wrong path
  uint64_t stray = 0;                   // next doubleword of the wrong path
  int strays = 0;                       // how many more the front end has room for
  uint64_t stray_target = kNever;       // wrong target on its way
  bool straddle = false;
  bool at_target = true;                // slot 0 is still the last target's
  uint64_t fetch_from = 0;              // first cycle with the new pc
  uint64_t checked_page = kNever;       // page whose PMP verdict is known
  Cache targets = MakeCache(cfg.btb / cfg.btbways, cfg.btbways);

  // Execution. `p` is pipeline time: it stands still while MEM waits.
  std::deque<Slot> id;
  std::deque<Issued> ex;                // issued, not retired
  uint64_t p = 0;
  uint64_t ready[64] = {0};             // p at which a reader may be in EX
  uint64_t ex_free = 0;                 // first cycle after a long operation
  uint64_t id_wait = 0;                 // p before which nothing enters EX
  uint64_t redirect_p = kNever;         // p at which EX (or MEM) sees the wrong guess
  uint64_t trap_p = kNever;
  size_t retired = 0;
  uint64_t retired_at = 0;              // cycle of the last one
  bool amo_store = false;               // AMO: read phase done
  size_t mem_done = kNever;             // access already answered
  uint64_t io_until = 0;

  Events seen = {0, 0, 0};
  size_t region = 0;

  auto start_walk = [&](bool is_fetch, uint64_t va, uint64_t now) {
    const bool there = cfg.mem.tlb2 && Find(&tlb.second, PageOf(va, asid));
    walk = {true, is_fetch, va, 2, LeafLevel(va), there ? now + kTlb2Lat : 0};
    seen.walks += !there;
  };

  for (uint64_t now = 1; retired < n; now++) {
    // Nothing takes that long, the longest gap in a trace has 2^24 cycles.
    if (now - retired_at > 1 << 25) {
      std::fprintf(stderr, "core-model: today does not get beyond instruction %zu of %s\n", retired,
                   t.name.c_str());
      std::exit(2);
    }
    BpredIn step;
    JpredIn jump_step;
    std::vector<bool> handed;           // branches from IF to ID: the guesses
    step.pc = jump_step.pc = wrong_path ? lost_pc : f < n ? in[f].pc : 0;
    // ---- MEM ----
    Access op, next;
    size_t op_index = kNever;
    for (const Issued& s : ex) {
      const Inst& x = in[s.index];
      if (x.cls != kLoad && x.cls != kStore && x.cls != kAmo) continue;
      const uint64_t at = s.ex + cfg.load - 1;
      if (at == p && s.index != mem_done) op_index = s.index;
      if (at == p + 1) {
        next.valid = !x.io;
        next.addr = Tagged(x.aux, asid);
        next.store = x.cls == kStore;
      }
    }
    bool stall = false;
    if (op_index != kNever) {
      const Inst& x = in[op_index];
      if (x.io) {
        // An uncached access takes as long as it did in the RTL.
        if (io_until == 0) io_until = now + (x.rtl - in[op_index ? op_index - 1 : 0].rtl);
        stall = now + 1 < io_until;
        if (!stall) io_until = 0;
      } else if (cfg.mem.tlb && x.priv != 3 && !Find(&tlb.first, PageOf(x.aux, asid))) {
        stall = true;
        if (!walk.active || walk.fetch) start_walk(false, x.aux, now);
      } else {
        op.valid = true;
        op.addr = Tagged(x.aux, asid);
        const bool amo = x.cls == kAmo && x.insn >> 27 != 2 && x.insn >> 27 != 3;
        op.store = x.cls == kStore || (amo && amo_store) || x.insn >> 27 == 3;
        if (x.cls == kLoad) op.store = false;
        if (amo && !amo_store) next = {op.addr, true, true, false};
        stall = true;
      }
    }
    if (walk.active && walk.second && now >= walk.second) {
      FromSecond(&tlb, PageOf(walk.va, asid));
      walk.active = false;
    }
    if (!op.valid && walk.active) op = WalkAccess(walk);
    if (StepDCache(&dc, &bus, op, next, now, &seen.dmiss)) {
      if (op.walker) {
        if (walk.level-- == walk.leaf) {
          InsertBoth(&tlb, PageOf(walk.va, asid));
          walk.active = false;
        }
      } else {
        const Inst& x = in[op_index];
        if (x.cls == kAmo && !op.store && x.insn >> 27 != 2) {
          amo_store = true;
        } else {
          amo_store = false;
          stall = false;
        }
      }
    }

    if (!stall) {
      step.mem_go = jump_step.mem_go = true;
      for (const Issued& s : ex) {
        const Inst& x = in[s.index];
        if (s.ex == p && Jumps(x)) {
          jump_step.done = jump_step.taken = true;
          jump_step.was_call = x.call;
          jump_step.was_ret = x.ret;
          jump_step.was_indirect = x.cls == kJalr && !x.ret;
          jump_step.target = x.next;
          jump_step.guessed = guess[s.index].taken;
          jump_step.wrong = guess[s.index].wrong;
        }
        if (in[s.index].cls != kBranch) continue;
        if (s.ex == p) {
          step.done = true;
          step.taken = in[s.index].taken;
          step.wrong = guess[s.index].wrong;
        } else if (s.ex + 1 == p) {
          step.mem_pc = in[s.index].pc;
        }
      }
    }

    // ---- WB ----
    if (!stall) {
      while (!ex.empty() && ex.front().ex + cfg.load == p) {
        r.retire[ex.front().index] = now;
        CountEvents(t, ex.front().index, &region, seen, &r);
        retired++;
        retired_at = now;
        ex.pop_front();
      }
    }

    // ---- EX: wrong guesses ----
    const bool redirect = !stall && (p == redirect_p || p == trap_p) && now >= ex_free;
    // ---- ID ----
    if (!stall && now + 1 >= ex_free && p + 1 >= id_wait && !redirect) {
      int issued = 0;
      const Inst* older = nullptr;
      while (issued < cfg.lanes && !id.empty() && id.front().ready <= now) {
        const size_t i = id.front().index;
        const Inst& x = in[i];
        if (older) {
          if (!PlainPair(older->cls) || !PlainPair(x.cls)) break;
          if (older->cls != kAlu && x.cls != kAlu) break;
          if (Depends(x, *older)) break;
        }
        if (std::max({ready[x.rs1], ready[x.rs2], ready[x.rs3]}) > p + 1) break;
        int latency = 1;
        if (x.cls == kLoad || x.cls == kAmo) latency = cfg.load;
        if (x.cls == kMul) latency = cfg.mul;
        if (x.cls == kMulh) latency = cfg.mulh;
        if (x.rd) ready[x.rd] = p + 1 + latency;
        int busy = 1;
        if (x.cls == kDiv) busy = int(x.aux);
        if (x.cls == kFp) busy = FpCycles(x);
        if (x.cls == kVector) busy = int(VectorCycles(in, i));
        if (busy > 1) ex_free = now + 1 + busy;
        if (PrivilegedCsrWrite(x)) id_wait = p + 3;
        ex.push_back({i, p + 1});
        if (guess[i].wrong || x.cls == kSystem) redirect_p = p + 1;
        const bool trapped = i + 1 < n && in[i + 1].trap;
        if (trapped) trap_p = p + busy + cfg.load + 1;  // the trap waits for a long operation
        if (WritesSatp(x)) asid = x.aux >> 44 & 0xffff;
        if (IsSfence(x.insn)) Fence(&tlb, x, asid);
        if (!cfg.btbkeep && (trapped || EmptiesTargets(x)))
          targets = MakeCache(targets.sets, targets.ways);
        // The counters learn when a branch leaves EX.
        if (!timed) Train(&pred, x, guess[i]);
        older = &x;
        id.pop_front();
        issued++;
        if (busy > 1 || !PlainPair(x.cls)) break;
      }
    }

    // ---- Instruction cache: answer to last cycle's request ----
    bool answer = false;
    if (ic.lookup != kNever) {
      if (Find(&ic.tags, ic.lookup)) {
        answer = true;
      } else {
        seen.imiss++;
        ic.miss = ic.lookup;
        ic.requested = false;
      }
      ic.lookup = kNever;
    } else if (ic.miss != kNever) {
      if (!ic.requested) {
        uint64_t last;
        if (Send(&bus, now, &last, false, ic.miss)) {
          ic.requested = true;
          ic.replay_at = last + 2;
        }
      } else if (now == ic.replay_at) {
        Insert(&ic.tags, ic.miss);
        ic.miss = kNever;
        answer = true;
      }
    }
    const bool icache_ready = ic.miss == kNever;
    if (answer) {
      if (stray_target != kNever) Insert(&targets, stray_target);
      stray_target = kNever;
      if (!drop) have[pending_slot] = true;
      pending = drop = false;
    }

    // ---- IF ----
    bool jump = false, moved = false;
    if (f < n && !wrong_path && now >= fetch_from) {
      const Inst& x = in[f];
      const uint64_t dw = Tagged(x.pc, asid) >> 3;
      const uint64_t page = Tagged(x.pc, asid) >> 12;
      const bool last_dw = (x.pc >> 3 & 0x1ff) == 0x1ff;
      const bool hit = Find(&targets, dw);
      const bool translated = !cfg.mem.tlb || x.priv == 3 ||
                              Find(&tlb.first, PageOf(x.pc, asid));
      if (!translated && !walk.active) start_walk(true, x.pc, now);
      const bool from_target = hit && !have[0];
      const bool page_ok = hit || checked_page == page;
      const bool held0 = have[0] && !(answer && pending_slot == 0);
      if (from_target) have[0] = true;
      if (translated) checked_page = page;

      const bool crosses = (x.pc & 7) + x.len > 8;
      const int slot_needed = straddle ? 1 : 0;
      bool complete = translated && have[0] && (!crosses || (have[1] && (straddle || (page_ok && !last_dw))));
      const bool enter_straddle = translated && have[0] && crosses && !complete && !straddle;

      // Room in ID after this cycle's issue.
      const int room = cfg.queue + cfg.lanes * cfg.front - int(id.size());
      int given = 0;
      // A guess that leaves the straight line stops the prefetch, as soon as
      // the first half of the instruction is there and whether or not it moves.
      bool taken_seen = translated && have[0] && looks_taken(x, false);
      if (complete && !taken_seen && !straddle && page_ok && cfg.lanes > 1 && f + 1 < n &&
          x.cls != kJalr && x.next == x.pc + x.len) {
        const uint64_t end = (in[f + 1].pc + in[f + 1].len - 1) >> 3, base = x.pc >> 3;
        if (end == base || (end == base + 1 && !last_dw && have[1]))
          taken_seen = looks_taken(in[f + 1], x.cls == kBranch);
      }
      size_t g = f;
      if (complete) {
        // Up to `lanes` instructions; the first one stops at a guess that
        // leaves the straight line or at any indirect jump.
        for (int lane = 0; lane < cfg.lanes && g < n; lane++) {
          const Inst& y = in[g];
          if (lane > 0) {
            if (straddle || !page_ok || y.trap) break;
            const uint64_t end = (y.pc + y.len - 1) >> 3, base = x.pc >> 3;
            if (end > base + 1 || (end == base + 1 && (last_dw || !have[1]))) break;
          }
          if (stall || redirect || given >= room) break;
          if (timed_jumps && y.cls == kJalr) {
            guess[g].taken = y.ret ? jumps.Return() != 0 : jumps.known;
            const uint64_t to = y.ret ? jumps.Return() : jumps.to;
            guess[g].wrong = !guess[g].taken || to != y.next;
          } else if (timed && y.cls == kBranch) {
            guess[g].taken = pred.ahead.Guess(y.pc, !handed.empty());
            guess[g].wrong = guess[g].taken != y.taken;
            handed.push_back(guess[g].taken);
          } else {
            guess[g] = Predict(&pred, y);
          }
          if (y.cls == kJal || ((y.cls == kBranch || y.cls == kJalr) && guess[g].taken))
            jump_step.jump = true;
          if (y.cls == kJal || y.cls == kJalr) {
            jump_step.call = y.call;
            jump_step.ret = y.ret;
            jump_step.indirect = y.cls == kJalr && !y.ret;
            jump_step.after = y.pc + y.len;
          }
          given++;
          g++;
          const bool predicted_taken =
              y.cls == kJal || y.ret || (y.cls == kBranch && (guess[g - 1].wrong != y.taken)) ||
              (y.cls == kJalr && cfg.pred.indirect && !guess[g - 1].wrong);
          id.push_back({g - 1, now + 1 + cfg.front});
          if (guess[g - 1].wrong || y.cls == kSystem || (g < n && in[g].trap)) {
            wrong_path = true;
            lost_pc = y.pc + y.len;
            strays = 0;
            const bool wrong_target = timed_jumps && y.cls == kJalr && !y.ret && guess[g - 1].taken;
            if (guess[g - 1].wrong && (y.cls == kBranch || wrong_target)) {
              // Fetch goes on at the wrong address until EX notices.
              strays = 3;
              stray = dw + 1 + (have[1] || (pending && !drop && pending_slot == 1));
              if (!y.taken || wrong_target) {
                stray = Tagged(wrong_target ? jumps.to : y.pc + BranchOffset(y.insn), asid) >> 3;
                if (Find(&targets, stray)) stray++;
                else stray_target = stray;
              }
            }
            break;
          }
          if (predicted_taken) {
            jump = true;
            break;
          }
          if (y.cls == kJalr) break;
        }
      }
      if (at_target && !hit && have[0] && page_ok && translated) Insert(&targets, dw);

      // Requests, from what was known at the start of the cycle.
      const bool need_held = slot_needed ? have[1] && !(answer && pending_slot == 1) : held0 || from_target;
      const bool covered = need_held || (pending && !drop && pending_slot == slot_needed) ||
                           (answer && !drop && pending_slot == slot_needed && have[slot_needed]);
      const bool ahead_free = !have[1] && !(pending && !drop && pending_slot == 1);
      bool request = false;
      int request_slot = 0;
      if (translated && icache_ready && !pending) {
        if (!covered) {
          request = true;
          request_slot = slot_needed;
        } else if (!straddle && ahead_free && !last_dw && page_ok && !taken_seen) {
          request = true;
          request_slot = 1;
        }
      }
      if (request) {
        ic.lookup = (dw + request_slot) >> (kLineShift - 3);
        pending = true;
        drop = false;
        pending_slot = request_slot;
      }

      if (given > 0) {
        straddle = false;
        moved = !jump && !wrong_path && g < n && Tagged(in[g].pc, asid) >> 3 != dw;
        f = g;
      } else if (enter_straddle && !stall && !redirect && room > 0) {
        straddle = true;
      }
      if (jump || wrong_path) {
        have[0] = have[1] = false;
        if (pending) drop = true;
        at_target = true;
        straddle = false;
        fetch_from = now + 1;
      } else if (moved) {
        have[0] = have[1];
        have[1] = false;
        if (pending) {
          if (pending_slot == 1) pending_slot = 0;
          else drop = true;
        }
        at_target = false;
      }
    }
    else if (wrong_path && strays > 0 && now >= fetch_from && icache_ready && !pending) {
      ic.lookup = stray++ >> (kLineShift - 3);
      strays--;
      pending = drop = true;
    }
    step.redirect = jump_step.redirect = redirect;
    step.trap = jump_step.trap = redirect && p == trap_p;
    if (timed_jumps) jumps.Clock(jump_step);
    if (timed) {
      pred.ahead.Clock(step);
      for (bool taken : handed) pred.ahead.Give(taken);
    }
    if (redirect) {
      if (p == trap_p) trap_p = kNever;
      if (p == redirect_p) redirect_p = kNever;
      if (trap_p == kNever && redirect_p == kNever) {
        wrong_path = false;
        fetch_from = now + 1;
        at_target = true;
      }
    }
    if (!stall) {
      p++;
      mem_done = kNever;
    }
  }

  for (const Region& g : t.regions) {
    r.cycles.push_back(r.retire[g.last] - r.retire[g.first]);
    r.rtl.push_back(in[g.last].rtl - in[g.first].rtl);
    r.insts.push_back(g.last - g.first);
    for (size_t i = g.first; i < g.last; i++) r.wrong += guess[i].wrong;
  }
  return r;
}
