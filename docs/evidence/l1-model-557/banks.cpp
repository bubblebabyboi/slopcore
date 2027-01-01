// Compare early bank selections against the recorded physical address.
// Retired load order only. These guesses cannot authorize a cache hit.
#include "model.h"

#include <array>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unordered_map>

namespace {
using U = uint64_t;
constexpr U kInstructions = 13333335;  // The 45 unmarked inputs in inputs.sha256.
constexpr U kDelay = 8;
struct Update {
  U pc, base, page, hash;
  unsigned bank;
  bool valid;
};

template <unsigned N> struct Banks {
  std::array<Update, kDelay> queue{};
  std::array<unsigned, N> pc{}, base{}, page{}, hash{};
  U wrong[2][5]{};
  U loads = 0, missing = 0;
  void Tick(U n) {
    auto& u = queue[n % kDelay];
    if (u.valid) {
      pc[u.pc] = base[u.base] = page[u.page] = hash[u.hash] = u.bank;
      u.valid = false;
    }
  }
  void Load(U n, U address, U effective, U reg, U physical, bool measure) {
    const Update u{(address >> 1) & (N - 1), (reg >> 12) & (N - 1), (effective >> 12) & (N - 1),
                   ((effective >> 12) ^ (effective >> 21)) & (N - 1),
                   unsigned(physical >> 12) & 3, true};
    queue[n % kDelay] = u;
    if (!measure) return;
    ++loads;
    const unsigned guess[] = {unsigned(effective >> 12) & 3, pc[u.pc], base[u.base], page[u.page], hash[u.hash]};
    for (int i = 0; i < 5; ++i) {
      const unsigned diff = guess[i] ^ u.bank;
      wrong[0][i] += diff & 1;
      wrong[1][i] += diff != 0;
    }
  }
};

bool Run(const std::string& path) {
  TraceFile file = OpenTrace(path);
  std::unordered_map<U, U> pages;
  Banks<128> b;
  Banks<512> large;
  U n = 0, asid = 0;
  bool marked = false;
  for (Record r; Read(&file, &r);) {
    if (r.info & kPageRecord) {
      pages[r.pc] = r.aux;
      continue;
    }
    marked |= PerfMark(r) != 0;
    const Inst x = Decode(r.pc, r.insn);
    if (WritesSatp(x)) asid = (r.aux >> 44) & 65535;
    b.Tick(n);
    large.Tick(n);
    if (x.cls == kLoad && ((r.info >> 24) & 3) != 3) {
      const bool measure = n >= kInstructions / 4 && n < kInstructions - 1;
      const auto it = pages.find(Tagged(r.aux, asid) & ~U{4095});
      if (it == pages.end()) b.missing += measure;
      else {
        const U reg = r.aux - ImmOf(r.insn);
        b.Load(n, r.pc, r.aux, reg, it->second, measure);
        large.Load(n, r.pc, r.aux, reg, it->second, measure);
      }
    }
    ++n;
  }
  Close(&file);
  if (marked || n != kInstructions || b.missing || !b.loads) {
    std::fprintf(stderr, "Unexpected trace or missing measured load mapping in %s\n", path.c_str());
    return false;
  }
  const auto start = path.find_last_of('/') + 1;
  std::printf("%s\t%llu", path.substr(start, path.size() - start - 7).c_str(), (unsigned long long)b.loads);
  for (const auto* results : {b.wrong, large.wrong})
    for (int i = 0; i < 2; ++i)
      for (U count : results[i]) std::printf("\t%llu", (unsigned long long)count);
  std::puts("");
  return true;
}

bool Check() {
  Banks<128> b;
  // Tagless guesses start at zero. Low bank bit correct, high one wrong.
  b.Load(0, 4, 4096, 4092, 8192, true);
  for (U i = 1; i < kDelay; ++i) b.Tick(i);
  if (b.pc[2] || b.base[0] || b.page[1] || b.wrong[0][1] || b.wrong[1][1] != 1) return false;
  b.Tick(kDelay);
  if (b.pc[2] != 2 || b.base[0] != 2 || b.page[1] != 2 || b.hash[1] != 2) return false;
  // Different virtual pages can point at the same physical page.
  b.Load(kDelay, 4, 12288, 12288, 8192, true);
  if (b.wrong[1][0] != 2 || b.wrong[1][1] != 1 || b.wrong[1][2] != 2 || b.wrong[1][3] != 2) return false;
  // A remap can invalidate every guess. The translated bank always wins.
  b.Tick(2 * kDelay);
  b.Load(2 * kDelay, 4, 12288, 12288, 0, true);
  if (b.wrong[1][0] != 3 || b.wrong[1][1] != 2 || b.wrong[1][2] != 3 || b.wrong[1][3] != 3) return false;
  // Page 513 conflicts with page 1 unless the higher bits enter the index.
  b.Load(2 * kDelay + 1, 8, 513 * 4096, 513 * 4096, 8192, true);
  return b.wrong[1][3] == 3 && b.wrong[1][4] == 4;
}
}  // namespace

int main(int argc, char** argv) {
  if (!Check()) return 1;
  if (argc == 2 && std::string(argv[1]) == "--check") return 0;
  if (argc < 2) return 2;
  std::printf("window\tloads");
  for (int rows : {128, 512})
    for (int kib : {64, 128})
      for (const char* key : {"va", "pc", "base", "page", "hash"})
        std::printf("\t%s_%dK_%d", key, kib, rows);
  std::puts("");
  for (int i = 1; i < argc; ++i)
    if (!Run(argv[i])) return 1;
}
