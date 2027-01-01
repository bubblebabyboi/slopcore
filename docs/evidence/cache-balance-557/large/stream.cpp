#include "stream.h"
#include <algorithm>
#include <cinttypes>
#include <cstdio>
#include <unordered_map>

// Same record decoding and last 128 stores as LoadTrace / Link in trace.cpp.
// A single producer publishes fully linked blocks to all the timing runs.
void Stream::Produce(const std::string& path) {
  TraceFile file = OpenTrace(path);
  std::unordered_map<uint64_t,uint64_t> pages;
  uint64_t asid = 0, missing_i = 0, missing_d = 0;
  auto read = [&]() {
    Record r;
    while (Read(&file, &r)) {
      if (r.info & kPageRecord) {
        if (physical) pages[r.pc] = r.aux;
        continue;
      }
      if (PerfMark(r)) Fail("unmarked traces only");
      return r;
    }
    Fail("short trace");
  };
  struct Store { uint64_t start, end; size_t index; };
  std::array<Store, 128> stores{};
  size_t count = 0;
  uint64_t cycle = 0;
  Record next = read();
  for (size_t base = 0; base < n; base += kBlock) {
    for (size_t j = 0; j < readers; ++j) {
      while (base + 2 * kBlock > consumed[j].load() + kBuffer)
        std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
    const size_t limit = std::min(n, base + kBlock);
    for (size_t i = base; i < limit; i++) {
      const Record r = next;
      Inst x = Decode(r.pc, r.insn);
      x.aux = r.aux;
      x.rtl = cycle += r.info & 0xffffff;
      x.priv = r.info >> 24 & 3;
      x.trap = r.info >> 26 & 1;
      x.io = (x.cls == kLoad || x.cls == kStore || x.cls == kAmo) &&
             x.priv == 3 && r.aux < 0x80000000u;
      // Mapping records precede the instruction to which they apply. Resolve
      // cache lines now, before the one-instruction lookahead updates pages.
      // Keep virtual addresses for the TLB, control flow and store forwarding.
      if (physical) {
        auto line = [&](uint64_t va, bool& missing) {
          if (x.priv == 3) return va >> kLineShift;
          const uint64_t key = Tagged(va,asid);
          const auto it = pages.find(key & ~UINT64_C(4095));
          if (it == pages.end()) missing = true;
          return (it == pages.end() ? key : it->second | (key & 4095)) >> kLineShift;
        };
        bool mi = false, md = false;
        Lines& l = lines[i % kBuffer];
        l.first = line(x.pc,mi);
        l.last = line(x.pc + x.len - 1,mi);
        l.data = 0;
        if (!x.io && (x.cls == kLoad || x.cls == kStore || x.cls == kAmo))
          l.data = line(x.aux,md);
        if (i >= n/4 && i+1<n) { missing_i += mi; missing_d += md; }
        if (WritesSatp(x)) asid = x.aux >> 44 & 0xffff;
      }
      if (i + 1 < n) next = read();
      x.next = i + 1 < n ? next.pc : x.pc + x.len;
      x.taken = x.next != x.pc + x.len;
      if (x.cls == kStore) stores[count++ % 128] = {x.aux, x.aux + x.size, i};
      if (x.cls == kLoad) {
        const size_t oldest = count > 128 ? count - 128 : 0;
        for (size_t k = count; k-- > oldest;) {
          const Store& s = stores[k % 128];
          if (s.start >= x.aux + x.size || x.aux >= s.end) continue;
          x.store = uint32_t(i - s.index);
          x.covered = s.start <= x.aux && x.aux + x.size <= s.end;
          break;
        }
      }
      decoded[i % kBuffer] = x;
    }
    ready.store(limit);
    if ((base >> 16) % 512 == 0) std::fprintf(stderr, "%zu/%zu\n",limit,n);
  }
  for (Record r; Read(&file, &r);) if (!(r.info & kPageRecord)) Fail("long trace");
  Close(&file);
  if (physical) std::fprintf(stderr, "unmapped %" PRIu64 " %" PRIu64 "\n",missing_i,missing_d);
}

int main(int argc, char** argv) {
  if (argc != 4 && (argc != 5 || std::string(argv[4])!="physical"))
    Fail("expected FILE NAME INSTRUCTIONS_INCLUDING_SATP [physical]");
  size_t n = std::stoull(argv[3]);
  if (n < 2 || n > 1000000000) Fail("length");
  Trace t;
  t.name = argv[2];
  t.regions.push_back({t.name,n/4,n-1});
  std::vector<Config> configs;
  for (int i : {64,128}) {
    for (int mb : {2,4,8}) {
      Config c = FromPreset("f2-v1-l2");
      auto set = [&](const char* key, int v) {
        Set(&c, key, std::to_string(v));
        c.label += " " + std::string(key) + "=" + std::to_string(v);
      };
      set("icache",i); set("dcache",128); set("l2",1024*mb); set("lat",84);
      set("l2lat",mb==8 ? 12 : 11); set("utlb2m",32);
      configs.push_back(c);
    }
  }
  Stream stream(n,configs.size(),argc==5);
  std::vector<Result> results(configs.size());
  std::vector<std::thread> workers;
  for (size_t i=0; i<configs.size(); ++i) workers.emplace_back([&,i]() {
    results[i] = StreamOoo(t,configs[i].out,Cursor{stream,i});
  });
  stream.Produce(argv[1]);
  for (auto& worker : workers) worker.join();
  for (size_t i=0; i<configs.size(); ++i) {
    const auto& r = results[i];
    std::printf("%s\t%s",configs[i].label.c_str(),argv[2]);
    for (uint64_t value : {r.insts.at(0),r.cycles.at(0),r.imiss,r.dmiss,r.l2_hits,r.l2_misses,
                           r.dirty_evictions,r.walks}) std::printf("\t%" PRIu64,value);
    std::puts("");
  }
}
