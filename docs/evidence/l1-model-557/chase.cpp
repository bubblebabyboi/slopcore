// Compare the model's dependent load latency with the warmed micro_dmem
// loop. Synthetic addresses, one line per node, no setup or timer overhead.
#include "config.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <vector>

namespace {
uint64_t state = 0x9e3779b97f4a7c15ULL;
uint64_t Random() {
  state ^= state >> 12;
  state ^= state << 25;
  state ^= state >> 27;
  return state * 0x2545f4914f6cdd1dULL;
}

Trace Chase(unsigned kib) {
  const unsigned lines = kib * 16, warm = lines * (kib <= 32 ? 8 : 1);
  std::vector<unsigned> next(lines);
  for (unsigned i = 0; i < lines; ++i) next[i] = i;
  for (unsigned i = lines - 1; i; --i) std::swap(next[i], next[Random() % i]);
  Trace t;
  auto emit = [&](unsigned off, unsigned insn, uint64_t aux = 0) {
    Inst x = Decode(0x80001280 + off, insn);
    x.priv = 3;
    x.aux = aux;
    t.insts.push_back(x);
  };
  unsigned node = 0;
  // Compare first-load retirement to first-load retirement after 64 trips.
  for (unsigned n = 0; n < warm + 4096 + 64; n += 64) {
    for (unsigned j = 0; j < 64; ++j) {
      emit(j * 4, 0x0005b583, 0x81000000 + node * 64);  // ld a1,0(a1)
      node = next[node];
    }
    emit(256, 0xfff50513);  // addi a0,a0,-1
    emit(260, 0xee051ee3);  // bnez a0,k_chase
  }
  t.regions.push_back({"chase", warm / 64 * 66, (warm / 64 + 64) * 66});
  Link(&t);
  return t;
}
}  // namespace

int main() {
  std::puts("KiB\tlat\tl2lat\tutlb2m\tbypassed_cycles_per_load\tenabled_cycles_per_load");
  for (unsigned kib : {1, 2, 4, 8, 12, 16, 20, 24, 32, 64, 128, 256, 2048}) {
    const Trace t = Chase(kib);
    struct Settings { int lat, hit, blocks; };
    for (auto [lat, hit, blocks] : {Settings{40, 8, 0}, {120, 8, 0}, {84, 11, 0}, {84, 11, 32}}) {
      std::printf("%u\t%d\t%d\t%d", kib, lat, hit, blocks);
      for (const char* preset : {"f2-v1-bypass", "f2-v1-l2"}) {
        Config c = FromPreset(preset);
        c.out.mem.lat = lat;
        c.out.mem.l2lat = hit;
        c.out.utlb2m = blocks;
        const auto r = Run(t, c);
        std::printf("\t%.4f", r.cycles.at(0) / 4096.0);
      }
      std::puts("");
    }
  }
}
