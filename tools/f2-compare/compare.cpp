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
Score run(const string& line, const string& mode, uint64_t nominal, bool pgo) {
  const bool scored = mode == "performance";
  const string pattern = (pgo ? "pgo-" : "") + mode + R"( mcycle=([1-9][0-9]{0,15}) minstret=([1-9][0-9]{0,15}) measured_Hz=([0-9]{9}\.[0-9]) bound_ppm=([0-9]{1,4}\.[0-9]{3}))" +
      (scored ? R"( CoreMark/MHz=([0-9]{1,4}\.[0-9]{6}) CoreMark/s=([0-9]{1,4}\.[0-9]{6}))" : "");
  std::smatch m;
  require(std::regex_match(line, m, std::regex(pattern)), "malformed " + mode + " record");
  const uint64_t cycles = std::stoull(m[1]), retired = std::stoull(m[2]);
  require(retired <= 2 * cycles, "impossible two-lane retirement count in " + mode);
  const double hz = std::stod(m[3]), error = std::stod(m[4]) * 1e-6;
  require(error > 0 && hz + 0.05 <= nominal * 1.001 * (1 - error) &&
              hz - 0.05 >= nominal * 0.999 * (1 + error), "clock or uncertainty outside bounds");
  require(cycles >= 10 * nominal && cycles * (1 - error) >= 10 * (hz + 0.05), "short " + mode + " run");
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
  json board = {};
};

// The clock ratio is fixed in the routed design. Relabeling an existing
// checkpoint, package or FPGA image cannot establish a different clock.
void check_clock_change(const Image& a, const Image& b) {
  for (const auto* image : {&a, &b}) {
    const auto& board = image->board;
    for (string key : {"agfi", "afi"})
      require(std::regex_match(board.at(key).get<string>(), std::regex(key + "-[0-9a-f]{17}")),
              "invalid " + key);
    if (board.contains("calibration_hz"))
      require(board.at("calibration_hz") == board.at("measured_hz"), "conflicting board calibration");
  }
  for (string key : {"routed_dcp_sha256", "package_sha256", "agfi", "afi"})
    require(a.board.at(key) != b.board.at(key), "reused " + key + " across fixed clocks");
}

// The D128 release records both cache modes, a separate board calibration
// and the route timing. Its source block identifies a Git tree.
void check_board(const json& board, uint64_t hz) {
  const json expected = {{"platform", "AWS F2"}, {"shell", "0x10212415"}, {"hdk", "2.3.5"},
                         {"vivado", "2025.2"}, {"core_hz", hz}, {"issue_lanes", 2}, {"sv39", true},
                         {"vectors", false}, {"l1i_kib", 64}, {"l1d_kib", 128},
                         {"l2_kib", 4096}, {"l2_activation", "--l2"}};
  for (const auto& field : expected.items()) {
    const auto& actual = board.at(field.key());
    require(actual == field.value() && (!field.value().is_number_integer() || actual.is_number_unsigned()),
            "unsupported board setting " + field.key());
  }
  const auto clock = board.at("measured_hz").get<double>();
  require(std::abs(clock - hz) <= 0.001 * hz, "board calibration outside bounds");
  const auto& timing = board.at("timing");
  require(std::abs(timing.at("period_ns").get<double>() - 1e9 / hz) <= 0.0005, "unexpected route period");
  for (string key : {"wns_ns", "whs_ns", "wpws_ns", "ddr4_min_skew_slack_ns"})
    require(timing.at(key).is_number() && timing.at(key).get<double>() >= 0, "invalid or negative " + key);
  for (string key : {"setup_failing_endpoints", "hold_failing_endpoints", "pulse_failing_endpoints", "routing_errors"})
    require(timing.at(key).is_number_unsigned() && timing.at(key) == 0, "nonzero or invalid " + key);
  require(timing.at("fully_routed_nets").is_number_unsigned() && timing.at("fully_routed_nets") > 0,
          "no routed nets");
}

Image read(const string& dir, const string& cache, uint64_t hz) {
  const json release = manifest(dir);
  const auto& source = release.at("source");
  const auto commit = source.at("commit").get<string>();
  const std::regex git_id("[0-9a-f]{40}");
  require(std::regex_match(commit, git_id), "invalid source revision");
  if (cache.empty() || source.contains("repository"))
    require(source.at("repository") == "bubblebabyboi/slopcore", "wrong repository");
  if (!cache.empty()) require(std::regex_match(source.at("tree").get<string>(), git_id), "invalid source tree");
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
  const auto& cm = release.at("coremark");
  require(cm.size() == 4 && cm.at("compiler") == "GCC 16.2.0 -O3, profile-guided optimization" &&
              cm.at("iterations").is_number_unsigned() && cm.at("iterations") == 25000, "unsupported CoreMark settings");
  if (!cache.empty()) {
    require(!host.empty(), "missing host checksum");
    check_board(board, hz);
    struct Pair { Score validation, performance; };
    auto pair = [&](const string& mode) {
      const auto& records = cm.at("cache_" + mode);
      require(records.is_array() && records.size() == 2, "missing cache_" + mode + " pair");
      return Pair{run(records[0].get<string>(), "validation", hz, true),
                  run(records[1].get<string>(), "performance", hz, true)};
    };
    auto on = pair("on"), off = pair("off");
    require(on.validation.retired == off.validation.retired && on.performance.retired == off.performance.retired,
            "instruction counts differ between L2 modes");
    const auto& selected = cache == "on" ? on : off;
    return {commit, dcp, host, hashes(dir), selected.validation, selected.performance, board};
  }
  for (string key : {"developer_cl", "package_sha256", "routed_dcp_sha256"}) board.erase(key);
  require(board == json{{"platform", "AWS F2 Small Shell"}, {"shell", "0x10212415"}, {"hdk", "2.3.5"},
                        {"vivado", "2025.2"}, {"core_hz", 250000000}, {"issue_lanes", 2},
                        {"sv39", true}, {"vectors", false}, {"l2_kib", 0}}, "unsupported board configuration");
  return {commit, dcp, host, hashes(dir), run(cm.at("validation").get<string>(), "validation", hz, false),
          run(cm.at("performance").get<string>(), "performance", hz, false)};
}

void show(const Image& image) {
  const auto& s = image.performance;
  std::cout << image.commit << " dcp=" << image.dcp << " mcycle=" << s.cycles
            << " measured_MHz=" << std::setprecision(7) << s.hz / 1e6
            << " CoreMark/MHz=" << std::setprecision(6) << s.per_mhz << " CoreMark/s=" << s.per_s << '\n';
}
}  // namespace

int main(int argc, char** argv) try {
  const string usage = "usage: f2-compare [--d128 on|off BASE_HZ CANDIDATE_HZ] "
                       "[--host-pins BASE_SHA256 CANDIDATE_SHA256] [--exact-cycles] BASELINE_DIR CANDIDATE_DIR";
  auto clock = [](const string& text) {
    require(text == "250000000" || text == "266666667", "unsupported nominal clock");
    return std::stoull(text);
  };
  string cache, base_host, candidate_host;
  uint64_t base_hz = 250000000, candidate_hz = base_hz;
  bool exact = false;
  int i = 1;
  while (i < argc && string(argv[i]).rfind("--", 0) == 0) {
    const string flag = argv[i++];
    if (flag == "--d128" && cache.empty() && i + 3 <= argc) {
      cache = argv[i++];
      require(cache == "on" || cache == "off", usage);
      base_hz = clock(argv[i++]);
      candidate_hz = clock(argv[i++]);
    } else if (flag == "--host-pins" && base_host.empty() && i + 2 <= argc) {
      base_host = argv[i++];
      candidate_host = argv[i++];
      require(!base_host.empty() && !candidate_host.empty(), usage);
    } else if (flag == "--exact-cycles" && !exact) {
      exact = true;
    } else throw std::runtime_error(usage);
  }
  require(argc - i == 2 && (base_host.empty() || base_hz != candidate_hz), usage);
  const auto a = read(argv[i], cache, base_hz), b = read(argv[i + 1], cache, candidate_hz);
  if (base_hz != candidate_hz) check_clock_change(a, b);
  if (base_host.empty()) require(a.host == b.host, "host executables differ or one checksum is missing");
  else require(a.host == base_host && b.host == candidate_host, "host checksum differs from expected pin");
  require(a.kit == b.kit, "CoreMark binaries or compiler flags differ");
  // check_f2.sh requires zero traps. The identical bare-metal code between
  // the two serialized rdinstret reads must retire the same instructions.
  require(a.validation.retired == b.validation.retired, "validation instruction counts differ");
  require(a.performance.retired == b.performance.retired, "performance instruction counts differ");
  if (exact) require(a.validation.cycles == b.validation.cycles && a.performance.cycles == b.performance.cycles,
                     "validation or performance cycles differ");
  if (!cache.empty()) std::cout << "D128 L2=" << cache << " nominal_Hz=" << base_hz << "," << candidate_hz
                                << " validation_mcycle=" << a.validation.cycles << "," << b.validation.cycles << '\n';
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
