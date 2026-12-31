// Offline comparison of two already verified scalar F2 release bundles.
#include <nlohmann/json.hpp>

#include <cmath>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <map>
#include <regex>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using nlohmann::json;
using std::string;

void require(bool ok, const string& reason) {
  if (!ok) throw std::runtime_error(reason);
}

json manifest(const string& dir) {
  std::ifstream in(dir + "/manifest.json");
  require(in.good(), "missing manifest.json");
  // The JSON reader can stop at a raw NUL and ignore a second document.
  string contents;
  require(std::getline(in, contents, '\0') && in.eof(), "invalid manifest.json");
  // Do not let the last of two conflicting settings silently win.
  std::vector<std::set<string>> keys;
  return json::parse(contents, [&](int, json::parse_event_t event, json& value) {
    using Event = json::parse_event_t;
    if (event == Event::object_start) keys.emplace_back();
    if (event == Event::key) require(keys.back().insert(value.get<string>()).second, "duplicate JSON key");
    if (event == Event::object_end) keys.pop_back();
    return true;
  });
}

using Hashes = std::map<string, string>;

Hashes hashes(const string& dir) {
  std::ifstream in(dir + "/coremark-250-o3-pgo/SHA256SUMS");
  const std::regex entry(R"(([0-9a-f]{64})  (?:\./)?([A-Za-z0-9._-]+))");
  Hashes files;
  string line;
  while (std::getline(in, line)) {
    std::smatch m;
    require(std::regex_match(line, m, entry) && files.emplace(m[2], m[1]).second, "invalid kit SHA256SUMS");
  }
  Hashes selected;
  for (string name : {"pgo-validation.bin", "pgo-performance.bin", "pgo-validation.flags", "pgo-performance.flags"}) {
    require(in.eof() && files.count(name), "missing kit checksum for " + name);
    selected[name] = files.at(name);
  }
  return selected;
}

struct Score {
  uint64_t cycles, retired;
  double hz, per_mhz, per_s;
};

// Match the aggregate printed by sw/bench/coremark/check_f2.sh. Its bound
// already includes the extra 0.001 ppm allowance for host log rounding.
Score run(const json& coremark, const string& mode) {
  const bool scored = mode == "performance";
  const string pattern = mode + R"( mcycle=([1-9][0-9]{0,15}) minstret=([1-9][0-9]{0,15}) measured_Hz=([0-9]{9}\.[0-9]) bound_ppm=([0-9]{1,4}\.[0-9]{3}))" +
      (scored ? R"( CoreMark/MHz=([0-9]{1,4}\.[0-9]{6}) CoreMark/s=([0-9]{1,4}\.[0-9]{6}))" : "");
  const auto line = coremark.at(mode).get<string>();
  std::smatch m;
  require(std::regex_match(line, m, std::regex(pattern)), "malformed " + mode + " record");
  const uint64_t cycles = std::stoull(m[1]), retired = std::stoull(m[2]);
  require(retired <= 2 * cycles, "impossible two-lane retirement count in " + mode);
  const double hz = std::stod(m[3]), error = std::stod(m[4]) * 1e-6;
  require(error > 0 && hz + 0.05 <= 250000000 * 1.001 * (1 - error) &&
              hz - 0.05 >= 250000000 * 0.999 * (1 + error), "clock or uncertainty outside bounds");
  require(cycles >= 2500000000ULL && cycles * (1 - error) >= 10 * (hz + 0.05), "short " + mode + " run");
  const double per_mhz = 25000 * 1e6 / cycles, per_s = 25000 * hz / cycles;
  if (scored)
    require(std::abs(per_mhz - std::stod(m[5])) <= 0.0000005 &&
            std::abs(per_s - std::stod(m[6])) <= 0.0000005, "published score disagrees with measurements");
  return {cycles, retired, hz, per_mhz, per_s};
}

struct Image {
  string commit, dcp, host;
  Hashes kit;
  Score validation, performance;
};

Image read(const string& dir) {
  const json release = manifest(dir);
  const auto& source = release.at("source");
  const auto commit = source.at("commit").get<string>();
  require(source.at("repository") == "bubblebabyboi/slopcore" && std::regex_match(commit, std::regex("[0-9a-f]{40}")),
          "invalid source revision");
  auto board = release.at("board");
  const auto dcp = board.at("routed_dcp_sha256").get<string>();
  string host;
  if (release.contains("host")) {
    host = release.at("host").at("tested_ubuntu_executable_sha256").get<string>();
    require(std::regex_match(host, std::regex("[0-9a-f]{64}")), "invalid host checksum");
  }
  for (string key : {"package_sha256", "routed_dcp_sha256"})
    require(std::regex_match(board.at(key).get<string>(), std::regex("[0-9a-f]{64}")), "invalid " + key);
  for (string key : {"core_hz", "issue_lanes", "l2_kib"})
    require(board.at(key).is_number_unsigned(), "expected integer " + key);
  require(!board.at("developer_cl").get<string>().empty(), "missing developer_cl");
  for (string key : {"developer_cl", "package_sha256", "routed_dcp_sha256"}) board.erase(key);
  require(board == json{{"platform", "AWS F2 Small Shell"}, {"shell", "0x10212415"}, {"hdk", "2.3.5"},
                        {"vivado", "2025.2"}, {"core_hz", 250000000}, {"issue_lanes", 2},
                        {"sv39", true}, {"vectors", false}, {"l2_kib", 0}}, "unsupported board configuration");
  const auto& cm = release.at("coremark");
  require(cm.size() == 4 && cm.at("compiler") == "GCC 16.2.0 -O3, profile-guided optimization" &&
              cm.at("iterations").is_number_unsigned() && cm.at("iterations") == 25000, "unsupported CoreMark settings");
  return {commit, dcp, host, hashes(dir), run(cm, "validation"), run(cm, "performance")};
}

void show(const Image& image) {
  const auto& s = image.performance;
  std::cout << image.commit << " dcp=" << image.dcp << " mcycle=" << s.cycles
            << " measured_MHz=" << std::setprecision(7) << s.hz / 1e6
            << " CoreMark/MHz=" << std::setprecision(6) << s.per_mhz << " CoreMark/s=" << s.per_s << '\n';
}
}  // namespace

int main(int argc, char** argv) try {
  require(argc == 3, "usage: f2-compare BASELINE_DIR CANDIDATE_DIR");
  const auto a = read(argv[1]), b = read(argv[2]);
  require(a.host == b.host, "host executables differ or one checksum is missing");
  require(a.kit == b.kit, "CoreMark binaries or compiler flags differ");
  // check_f2.sh requires zero traps. The identical bare-metal code between
  // the two serialized rdinstret reads must retire the same instructions.
  require(a.validation.retired == b.validation.retired, "validation instruction counts differ");
  require(a.performance.retired == b.performance.retired, "performance instruction counts differ");
  std::cout << std::fixed;
  show(a);
  show(b);
  std::cout << std::showpos << std::setprecision(3)
            << "change CoreMark/MHz=" << 100 * (b.performance.per_mhz / a.performance.per_mhz - 1)
            << "% CoreMark/s=" << 100 * (b.performance.per_s / a.performance.per_s - 1) << "%\n";
} catch (const std::exception& e) {
  std::cerr << "f2-compare: " << e.what() << '\n';
  return 1;
}
