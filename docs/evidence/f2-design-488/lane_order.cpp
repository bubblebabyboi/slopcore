// Compare complete eight-word writes with seven accepted continuations.
// Each number names a distinct 64-bit source word. This is a word-order
// check only. No claim about RTL handshakes or incomplete lines.
#include <algorithm>
#include <array>
#include <cstdio>

int main() {
  int checked = 0;
  for (unsigned mask = 0; mask < (1u << 16); ++mask) {
    unsigned left = 7;
    std::array<unsigned, 8> old{}, local{};
    // Both designs initially broadcast word 0 to all eight slots.
    for (unsigned i = 0; i < 16; ++i) {
      if ((mask & (1u << i)) == 0) continue;
      if (!left) { left = 8; break; }
      const unsigned data = i + 1;
      std::move(old.begin() + 1, old.end(), old.begin());
      old.back() = data;
      local[8 - left] = data;
      --left;
    }
    if (left) continue;
    if (old != local) return 1;
    ++checked;
  }
  std::printf("%d complete write patterns matched\n", checked);
  return checked == 11440 ? 0 : 1;
}
