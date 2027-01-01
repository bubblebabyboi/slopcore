// Compile with C++17. Read windows.tsv on stdin and emit one row per
// program, configuration and reference split. Never average per-window IPC.
#include <algorithm>
#include <array>
#include <charconv>
#include <cstdint>
#include <iostream>
#include <map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using std::string;
using std::to_string;
void Require(bool ok, const string& why) {
  if (!ok) throw std::runtime_error(why);
}
uint64_t Number(const string& s) {
  uint64_t v;
  const auto end = s.data() + s.size();
  auto r = std::from_chars(s.data(), end, v);
  Require(r.ec == std::errc{} && r.ptr == end, "bad count " + s);
  return v;
}

struct Geometry {
  int lat, code, data, ways = 8, load = 3;
  bool bypass = false;
  string Label() const {
    string s = bypass ? "f2-v1-bypass" : "f2-v1-l2";
    if (lat == 84) {
      if (!bypass) s += " icache=" + to_string(code) + " dcache=" + to_string(data);
      return s + " lat=84 l2lat=11 utlb2m=32";
    }
    if (code == 128 || data == 128) s += " icache=" + to_string(code);
    if (code == 128 || data != 32)
      s += " dcache=" + to_string(data) + " dways=" + to_string(ways) + " load=" + to_string(load);
    return s + " lat=" + to_string(lat);
  }
};

std::vector<Geometry> Designs() {
  std::vector<Geometry> v;
  for (int lat : {40, 84, 120}) {
    v.push_back({lat, 64, 32, 8, 3, true});
    for (int i : {64, 128})
      for (int d : {32, 64, 128}) v.push_back({lat, i, d});
    if (lat == 84) continue;
    for (int d : {64, 128}) {
      v.push_back({lat, 64, d, 8, 4});
      for (int l : {3, 4}) v.push_back({lat, 64, d, d / 4, l});
    }
    v.push_back({lat, 128, 64, 8, 4});
  }
  return v;
}

using Counts = std::array<uint64_t, 8>;
using Rows = std::map<std::pair<string, string>, Counts>;
const std::vector<string> programs = {"boot", "gcc", "python", "gzip", "ssh"};
Rows Read() {
  string s;
  std::getline(std::cin, s);
  Require(s == "configuration\ttrace\tinstructions\tcycles\ticache_misses\tdcache_misses"
               "\tl2_hits\tl2_misses\tdirty_l1_evictions\twalks", "unexpected columns");
  Rows rows;
  while (std::getline(std::cin, s)) {
    std::istringstream row(s);
    string label, window, field;
    std::getline(row, label, '\t');
    std::getline(row, window, '\t');
    Counts r;
    for (auto& n : r) {
      Require(bool(std::getline(row, field, '\t')), "missing count");
      n = Number(field);
      Require(n < (1ULL << 40), "implausible count");
    }
    Require(row.eof() && r[0] == 10000001 && r[1] > 0, "window length or extra data");
    Require(label.find("bypass") != string::npos ? r[4] + r[5] == 0 : r[4] + r[5] == r[2] + r[3],
            "refill totals disagree");
    Require(rows.emplace(std::make_pair(label, window), r).second, "duplicate result");
  }
  Require(std::cin.eof() && rows.size() == Designs().size() * programs.size() * 9, "incomplete sweep");
  for (const auto& g : Designs())
    for (const auto& p : programs)
      for (int i = 1; i <= 9; ++i)
        Require(rows.count({g.Label(), p + "-" + to_string(i)}), "missing " + g.Label() + " " + p);
  return rows;
}

void Report(const Rows& rows, const string& program, Geometry g, Geometry reference) {
  Counts total{};
  uint64_t base = 0;
  int wins = 0, ties = 0;
  std::vector<double> gains;
  for (int w = 1; w <= 9; ++w) {
    string key = program + "-" + to_string(w);
    auto v = rows.at({g.Label(), key});
    uint64_t cycles = rows.at({reference.Label(), key})[1];
    base += cycles;
    wins += v[1] < cycles;
    ties += v[1] == cycles;
    gains.push_back(100 * (1 - double(v[1]) / cycles));
    for (size_t i = 0; i < v.size(); ++i) total[i] += v[i];
  }
  std::sort(gains.begin(), gains.end());
  const double per_k = 1000.0 / total[0];
  std::cout << program << '\t' << g.lat << '\t' << (g.bypass ? "off" : "on")
            << '\t' << g.code << '\t' << g.data << '\t' << g.ways << '\t' << g.load
            << '\t' << reference.code << '/' << reference.data << '\t' << reference.load
            << '\t' << total[1] << '\t' << double(total[0]) / total[1];
  for (size_t i = 2; i <= 6; ++i) std::cout << '\t' << total[i] * per_k;
  std::cout << '\t' << 100 * (1 - double(total[1]) / base)
            << '\t' << gains.front() << '\t' << gains[4] << '\t' << gains.back()
            << '\t' << wins << '\t' << ties << '\n';
}
}  // namespace

int main() try {
  auto rows = Read();
  std::cout << "program\tlat\tl2\ti_kib\td_kib\tdways\tload\tref_i_d\tref_load\tcycles\tipc"
               "\ti_mpki\td_mpki\tl2_hits_per_k\tl2_mpki\tdirty_per_k\tcycles_saved_pct"
               "\tmin_pct\tmedian_pct\tmax_pct\twins\tties\n";
  std::cout.setf(std::ios::fixed);
  std::cout.precision(5);
  for (const auto& g : Designs()) {
    for (const auto& p : programs) {
      Report(rows, p, g, {g.lat, 64, 32});
      if (g.code == 64 && g.data == 128 && g.ways == 8)
        Report(rows, p, g, {g.lat, 128, 64, 8, g.load});
    }
  }
  return std::cout ? 0 : 1;
} catch (const std::exception& e) {
  std::cerr << e.what() << '\n';
  return 1;
}
