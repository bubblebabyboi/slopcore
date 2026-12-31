// Turn one crypto_lib_64k UART capture into paired cycles per input byte.
#include <array>
#include <charconv>
#include <cstdint>
#include <iomanip>
#include <iostream>
#include <string>
#include <string_view>

static bool take(std::string_view& line, std::string_view prefix) {
  if (line.substr(0, prefix.size()) != prefix) return false;
  line.remove_prefix(prefix.size());
  return true;
}

static bool counter(std::string_view& line, uint64_t& value) {
  const auto end = line.data() + line.size();
  auto parsed = std::from_chars(line.data(), end, value);
  if (parsed.ec != std::errc{} || !value) return false;
  line.remove_prefix(parsed.ptr - line.data());
  return true;
}

static bool read_run(std::array<uint64_t, 48>& cycles) {
  std::string line;
  auto next = [&]() {
    if (!std::getline(std::cin, line)) return false;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    return true;
  };
  for (unsigned id = 0; id < cycles.size(); ++id) {
    if (!next()) return false;
    std::string_view rest = line;
    uint64_t insns;
    if (!take(rest, "SLOP PERF region=" + std::to_string(id) + " cycles=") ||
        !counter(rest, cycles[id]) || !take(rest, " instret=") ||
        !counter(rest, insns) || !rest.empty()) return false;
  }
  return next() && line == "CRYPTO_LIB bytes=64,1024,65536 calls=4" &&
         next() && line == "CRYPTO_LIB CHECK OK: plain C and the library agree" &&
         next() && line == "SLOP TEST PASS crypto_lib_64k" && !next() && std::cin.eof();
}

int main() {
  std::array<uint64_t, 48> cycles;
  if (!read_run(cycles)) {
    std::cerr << "Expected one complete crypto_lib_64k UART run with regions 0..47\n";
    return 1;
  }
  constexpr const char* names[] = {"SHA-256", "SHA-512", "HMAC-SHA-256", "AES-128-CTR",
                                   "AES-256-CTR", "AES-128-GCM", "AES-256-GCM", "CRC-32"};
  constexpr unsigned sizes[] = {64, 1024, 65536};
  std::cout << "function,bytes,c_cycles_per_byte,sdk_cycles_per_byte,sdk_speedup\n"
            << std::fixed << std::setprecision(5);
  for (unsigned id = 0; id < cycles.size(); id += 2) {
    const unsigned bytes = sizes[id / 2 % 3];
    const double c = cycles[id], sdk = cycles[id + 1];
    std::cout << names[id / 6] << ',' << bytes << ',' << c / (4 * bytes)
              << ',' << sdk / (4 * bytes) << ',' << c / sdk << '\n';
  }
}
