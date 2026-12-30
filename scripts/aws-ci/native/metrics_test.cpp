// Offline transcripts follow the worker line order and include unrelated noise.
#include "metrics.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <vector>

using namespace ci::metrics;
using std::to_string;
using List = std::vector<string>;

static void rejects(Counts (*measure)(const Logs&), const Logs& logs) {
  try { measure(logs); }
  catch (const std::exception&) { return; }
  throw std::runtime_error("Accepted invalid metrics");
}

static string change(string s, const string& from, const string& to, bool all = false) {
  auto pos = s.find(from);
  check(pos != string::npos);
  do {
    s.replace(pos, from.size(), to);
    pos = s.find(from, pos + to.size());
  } while (all && pos != string::npos);
  return s;
}

static void expect(Counts c, int passed, int total, int waived) {
  check(c.passed == uint64_t(passed) && c.total == uint64_t(total) && c.waived == uint64_t(waived));
}

static string scalar_log(int v, int size) {
  auto pass = [](int n) {
    string rows;
    for (int i = 0; i < n; ++i) rows += "PASS rv64ui-p-test_" + to_string(i) + " (912 cycles)\n";
    return rows + "riscv-tests rv64ui+um+ua+uf+ud+uc+mi+si: " + to_string(n) + "/" + to_string(n) + " PASS, 0 FAIL\n";
  };
  return pass(size) + "PASS [fpga] test.bin\n" + pass(size) + pass(2) + "slop-ci: PASS scalar " + to_string(v);
}

static void test_isa() {
  for (int n : {123, 7})
    expect(isa({{"scalar", scalar_log(0, n)}, {"scalar-v1", scalar_log(1, n)}}), n, n, 0);

  Logs logs = {{"scalar", scalar_log(0, 7)}};
  rejects(isa, logs);
  string s = scalar_log(1, 7), wrong_subset = s;
  wrong_subset.replace(s.rfind("test_1"), 6, "other");
  for (auto& bad : {scalar_log(1, 8), scalar_log(0, 7), change(s, "7/7", "6/7"),
                    change(s, "0 FAIL", "1 FAIL"), change(s, "PASS rv64", "FAIL rv64"),
                    change(s, "test_0", "test_1"), change(s, "test_0", "other", true),
                    s.substr(s.find("PASS [fpga]")), change(s, "2/2 PASS, 0 FAIL\n", ""),
                    s.substr(0, s.find("slop-ci:")), wrong_subset}) {
    logs["scalar-v1"] = bad;
    rejects(isa, logs);
  }
}

static std::map<string, string> config(const string& name) {
  auto dir = std::filesystem::path(__FILE__).parent_path() / "../../../sw/act4-core";
  if (!std::filesystem::exists(dir)) dir = "sw/act4-core";
  std::ifstream in(dir / (name + ".txt"));
  check(in.good());
  std::map<string, string> entries;
  for (string line; std::getline(in, line);) {
    if (line.empty() || line.front() == '#') continue;
    std::istringstream fields(line);
    string key, value;
    fields >> key >> value;
    check(!value.empty() && entries.emplace(key, value).second);
  }
  return entries;
}

static string shard_log(const string& shard, const string& extensions, int vector, size_t total, const List& failed) {
  const string v = to_string(vector), n = to_string(total);
  const string prefix = "slop-ci: ACT " + shard + " VECTOR=" + v + " ";
  string lines = prefix + "extensions=" + extensions + "\r\nELFs: " + n +
                 " in third_party/riscv-arch-test/work/slop-core-v" + v + "/elfs/\r\n";
  for (auto bench : {"core_tb", "core_tb_fpga", "core_tb_ooo", "core_tb_ooo_fpga"}) {
    lines += prefix + bench + "\r\n";
    for (const auto& name : failed) lines += name + ": CORE TB FAIL\r\n";
    lines += "ACT (slop-core): " + to_string(total - failed.size()) + "/" + n + " PASS, " +
             to_string(failed.size()) + " FAIL; rows=" + n + " unique=" + n + " elfs=" + n + "; wall 58s\r\n";
    for (const auto& name : failed) lines += "FAIL (waived): " + name + "\r\n";
  }
  return lines + "slop-ci: PASS act " + v + "\r\n[Container] Phase complete";
}

static void test_act() {
  const auto suites = config("suites");
  const auto& ext = suites.at("scalar");
  List scalar, vector_int;
  for (const auto& row : config("waivers"))
    (row.first.rfind("SmV_", 0) == 0 ? vector_int : scalar).push_back(row.first);
  check(scalar.size() == 5 && vector_int.size() == 4);
  auto fixture = [&](const List& failed) {
    Logs logs = {{"act-scalar", shard_log("scalar", ext, 0, 670, failed)}};
    for (const auto& [shard, extensions] : suites)
      logs["act-" + shard + "-v1"] = shard_log(shard, extensions, 1, shard == "scalar" ? 670 : 17,
          shard == "scalar" ? failed : shard == "vector-int-a" ? vector_int : List{});
    return logs;
  };
  auto logs = fixture(scalar);
  expect(act(logs), 746, 755, 9);
  expect(act(fixture({})), 751, 755, 4);
  for (const auto& lane : logs) {
    auto missing = logs;
    missing.erase(lane.first);
    rejects(act, missing);
  }

  string s = logs.at("act-scalar");
  List fewer(scalar.begin() + 1, scalar.end());
  for (auto& bad : {change(s, "core_tb_fpga", "core_tb"), change(s, "ACT scalar", "ACT smoke"),
                    change(s, "VECTOR=0", "VECTOR=1"), change(s, "ELFs: 670", "ELFs: 671"),
                    change(s, "665/670", "664/670"), change(s, "rows=670", "rows=669"),
                    change(s, "unique=670", "unique=669"), change(s, "elfs=670", "elfs=671"),
                    change(s, "PASS act 0", "PASS act 1"), s.substr(0, s.find("slop-ci: PASS")),
                    s + "\n" + s, shard_log("scalar", ext, 0, 669, scalar), shard_log("scalar", ext, 0, 670, fewer)}) {
    logs["act-scalar"] = bad;
    rejects(act, logs);
  }

  logs = fixture(fewer);
  s = logs.at("act-scalar");
  string line = "FAIL (waived): " + scalar[1];
  for (const auto& bad : {change(s, line, "FAIL: bogus"), change(s, line, ""), s + "\nFAIL: stray",
                          change(s, line, "FAIL (waived): " + scalar[0]), change(s, line, "FAIL (waived): " + scalar[2]),
                          change(s, line, "FAIL (waived): " + vector_int[0]), change(s, line, "FAIL (waived): unknown")}) {
    logs["act-scalar"] = bad;
    rejects(act, logs);
  }
  rejects(act, fixture({"unknown"}));
}

int main() {
  test_isa();
  test_act();
  std::cout << "CI ISA and ACT metrics checks passed\n";
}
