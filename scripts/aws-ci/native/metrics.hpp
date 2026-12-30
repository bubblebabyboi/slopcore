#pragma once
// Validate worker records in order. Ignore compiler and CodeBuild output.
#include <algorithm>
#include <cstdint>
#include <deque>
#include <map>
#include <regex>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>

namespace ci::metrics {
using std::string;
using Names = std::set<string>;
using Logs = std::map<string, string>;
struct Counts {
  uint64_t passed, total, waived;
};

inline void check(bool ok) {
  if (!ok) throw std::runtime_error("Incomplete or inconsistent test results");
}

inline uint64_t count(const string& digits) {
  auto n = std::stoull(digits);
  check(n <= 9007199254740991ULL);
  return n;
}

struct Records {
  std::deque<string> lines;

  Records(const string& log, std::initializer_list<const char*> prefixes) {
    std::istringstream input(log);
    for (string line; std::getline(input, line);) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      for (auto prefix : prefixes) {
        if (line.rfind(prefix, 0) == 0) {
          check(line.size() <= 4096);
          lines.push_back(std::move(line));
          break;
        }
      }
    }
  }
  bool starts(const string& prefix) const {
    return !lines.empty() && lines.front().rfind(prefix, 0) == 0;
  }
  string take() {
    check(!lines.empty());
    string line = std::move(lines.front());
    lines.pop_front();
    return line;
  }
  void finish(const string& marker) { check(take() == marker && lines.empty()); }
};

// Two full runs and the reference smoke subset for each vector setting.
inline Counts isa(const Logs& logs) {
  static const std::regex pass(R"(^PASS (rv64\w+-p-[\w-]+) \([1-9]\d* cycles\)$)");
  const string title = "riscv-tests rv64ui+um+ua+uf+ud+uc+mi+si: ";
  Names full, smoke;
  for (int v : {0, 1}) {
    Records lines(logs.at(v ? "scalar-v1" : "scalar"),
                  {"slop-ci:", "PASS rv64", "SKIP rv64", "FAIL ", "riscv-tests rv64"});
    for (bool subset : {false, false, true}) {
      Names names;
      while (lines.starts("PASS rv64")) {
        std::smatch row;
        string line = lines.take();
        check(std::regex_match(line, row, pass) && names.insert(row[1]).second);
      }
      const string n = std::to_string(names.size());
      check(!names.empty() && lines.take() == title + n + "/" + n + " PASS, 0 FAIL");
      auto& previous = subset ? smoke : full;
      if (previous.empty()) previous = names;
      check(previous == names);
    }
    check(smoke.size() < full.size() && std::includes(full.begin(), full.end(), smoke.begin(), smoke.end()));
    lines.finish("slop-ci: PASS scalar " + std::to_string(v));
  }
  return {full.size(), full.size(), 0};
}

// Only failures explicitly allowed by sw/act4-core/waivers.txt can count.
inline bool allowed(const string& shard, const string& name) {
  static const Names scalar = {"PMPSm_cfg_A_tor_zero-00", "InterruptsS_wfi_timeout_S-00",
    "InterruptsSm_wfi_timeout_S-00", "InterruptsS_wfi_timeout_U-00", "InterruptsSm_wfi_timeout_U-00"};
  static const Names vector = {"SmV_vset-00", "SmV_vl_walk-01", "SmV_vl_walk-02", "SmV_vl_walk-03"};
  return (shard == "scalar" && scalar.count(name)) || (shard == "vector-int-a" && vector.count(name));
}

struct Shard {
  string extensions;
  uint64_t total;
  Names failures;
};

inline Shard shard_result(const Logs& logs, const string& shard, int vector) {
  const string v = std::to_string(vector);
  const string prefix = "slop-ci: ACT " + shard + " VECTOR=" + v + " ";
  Records lines(logs.at("act-" + shard + (vector ? "-v1" : "")),
                {"slop-ci:", "ELFs:", "ACT (slop-core)", "FAIL:", "FAIL ", "row-count mismatch"});
  static const std::regex elfs(R"(^ELFs: (\d+) in third_party/riscv-arch-test/work/slop-core-v([01])/elfs/$)");
  static const std::regex summary(R"(^ACT \(slop-core\): (\d+)/(\d+) PASS, (\d+) FAIL; rows=(\d+) unique=(\d+) elfs=(\d+); wall \d+s$)");
  const string start = prefix + "extensions=";
  check(lines.starts(start));
  string extensions = lines.take().substr(start.size());
  check(!extensions.empty() && extensions.back() != ',');
  std::smatch row;
  string line = lines.take();
  check(std::regex_match(line, row, elfs) && row[2] == v);
  uint64_t total = count(row[1]);
  check(total > 0);
  Names failures;
  const string waived = "FAIL (waived): ";
  for (const string bench : {"core_tb", "core_tb_fpga", "core_tb_ooo", "core_tb_ooo_fpga"}) {
    check(lines.take() == prefix + bench);
    line = lines.take();
    check(std::regex_match(line, row, summary));
    for (int i : {2, 4, 5, 6}) check(count(row[i]) == total);
    check(count(row[1]) + count(row[3]) == total);
    Names names;
    while (lines.starts(waived)) {
      string name = lines.take().substr(waived.size());
      check(allowed(shard, name) && names.insert(name).second);
    }
    if (bench == "core_tb") failures = names;
    check(names.size() == count(row[3]) && names == failures);
  }
  lines.finish("slop-ci: PASS act " + v);
  return {extensions, total, failures};
}

inline Counts act(const Logs& logs) {
  const auto scalar = shard_result(logs, "scalar", 0);
  Names extensions;
  uint64_t total = 0, waived = 0;
  static const std::regex valid(R"([a-zA-Z0-9]+)");
  for (const string shard : {"scalar", "vector-int-a", "vector-int-b", "vector-fp", "vector-mem-a", "vector-mem-b"}) {
    auto result = shard_result(logs, shard, 1);
    if (shard == "scalar")
      check(scalar.total == result.total && scalar.extensions == result.extensions && scalar.failures == result.failures);
    std::istringstream list(result.extensions);
    for (string name; std::getline(list, name, ',');)
      check(std::regex_match(name, valid) && extensions.insert(name).second);
    total += result.total;
    waived += result.failures.size();
    check(total <= 9007199254740991ULL);
  }
  return {total - waived, total, waived};
}
}  // namespace ci::metrics
