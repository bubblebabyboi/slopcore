// Offline request, plan, receipt and retry tests.
#include "pr.hpp"
#include <cstdlib>
#include <fstream>
#include <iostream>

using ci::json;
using namespace ci::pull;

namespace {
void verify(bool ok, int line) {
  if (!ok) {
    std::cerr << "PR test failed at line " << line << '\n';
    std::abort();
  }
}
#define CHECK(...) verify((__VA_ARGS__), __LINE__)

template<class F> void rejects(F f) {
  try { f(); } catch (const std::exception&) { return; }
  CHECK(false);
}

void paths() {
  auto expect = [](Names files, Names want = {}) {
    auto got = plan(files);
    want.insert(want.end(), {"rtl", "vector"});
    std::sort(want.begin(), want.end());
    std::sort(got.begin(), got.end());
    CHECK(got == want);
  };
  expect({"README.md", "docs/LINUX.md", "scripts/aws-ci/README.md", "LICENSE"});
  expect({"new directory/new file"}, {"unit", "scalar", "reference"});
  expect({"tools/random-programs/generate.cpp"}, {"scalar", "reference"});
  expect({"tb/cpp/axi_bridge_tb.cpp"}, {"unit"});
  expect({"rtl/ooo/slop_ooo_slow.sv"}, {"unit", "scalar", "reference", "crypto", "formal"});
  expect({"rtl/core/slop_pkg.sv"}, {"unit", "scalar", "reference", "sdk", "soc", "formal"});
  expect({"rtl/fpga/slop_fpga_top.sv"}, {"unit", "crypto", "soc"});

  Names core{"unit", "scalar", "reference", "sdk", "crypto", "soc"};
  for (auto file : {".github/workflows/core-regression.yml", ".github/workflows/directed.yml",
                    ".github/actions/tools/action.yml", "scripts/ci_plan.sh", "scripts/aws-ci/native/pr.hpp"})
    expect({file}, core);
  core.push_back("formal");
  expect({"sim/Makefile"}, core);

  auto needs = [](const Names& files, const Names& lanes) {
    for (const auto& file : files) {
      const auto got = plan({file});
      for (const auto& lane : lanes)
        CHECK(std::find(got.begin(), got.end(), lane) != got.end());
    }
  };
  needs({".github/workflows/clean-install.yml", "Makefile", "scripts/install_deps.sh",
         "scripts/setup.sh", "fpga/test/mmcm/run.sh"}, {"clean"});
  needs({".github/workflows/formal.yml", "scripts/install_formal.sh", "fpga/test/ram.ys",
         "tb/formal/new.sv", "rtl/ooo/new.sv", "rtl/core/slop_cache_pkg.sv", "rtl/fpga/slop_l2cache.sv"}, {"formal"});
  // The proof runner checks its inputs against this list. Exercise the
  // same list against the actual PR planner, including directory globs.
  std::ifstream manifest(".github/workflows/formal.yml");
  std::string line;
  while (std::getline(manifest, line) && line != "# paths:") {}
  size_t patterns = 0;
  while (std::getline(manifest, line) && !line.empty()) {
    CHECK(line.rfind("#   - \"", 0) == 0 && line.back() == '"');
    auto file = line.substr(7, line.size() - 8);
    const auto wildcard = file.find('*');
    if (wildcard != string::npos) {
      CHECK(file.substr(wildcard) == "**");
      file.replace(wildcard, 2, "future.sv");
    }
    needs({file}, {"formal"});
    ++patterns;
  }
  CHECK(patterns >= 29);
  needs({".github/workflows/debian-qemu.yml", "sw/linux/new.dts", "tools/linux-check/main.cpp",
         "scripts/build_dtbs.sh", "scripts/build_debian_rootfs.sh", "scripts/qemu_slop_boot.sh",
         "sw/sdk/include/slop_time.h", "sw/sdk/include/slop_crypto.h", "sw/sdk/include/slop_crypto_ext.h",
         "sw/sdk/lib/slop_crypto_lib.c", "sw/examples/aes/a.c", "sw/examples/crypto_instr/a.c"}, {"debian", "debian-v1"});
  expect({"sw/linux/slop.dts"}, {"debian", "debian-v1"});
  expect({"fpga/test/ram.ys"}, {"soc", "clean", "formal"});
  expect({"sw/sdk/include/slop_crypto.h", "sw/examples/aes/test.c", "fpga/host/a.c", "sw/linux/slop.dts"},
         {"sdk", "crypto", "soc", "debian", "debian-v1"});
  expect({"scripts/qemu_slop_boot.sh"}, {"sdk", "crypto", "debian", "debian-v1"});
  CHECK(plan({"README.md"}, true) == ci::all());
  Names want = ci::all();
  want.insert(want.end(), {"clean", "formal", "debian", "debian-v1"});
  CHECK(plan({"Makefile", "tb/formal/a.sv", "scripts/build_dtbs.sh", "sim/Makefile"}, true) == want);
  for (const auto& bad : Names{"", "/docs", "a/../b", "a//b", "a/.", string("a\0b", 3)})
    rejects([&]{ plan({"README.md", bad}); });
}

const string head(40, 'a'), merge(40, 'b'), base(40, 'c');
const json repo = {{"id", 1416198669}};
const json pull = {{"number", 101}, {"state", "open"}, {"draft", false}, {"user", {{"id", 29047827}}},
                   {"labels", json::array()}, {"head", {{"sha", head}, {"repo", repo}}},
                   {"base", {{"repo", repo}}}, {"merge_commit_sha", merge}, {"mergeable", true}, {"changed_files", 2}};
const json input = candidate(pull);

json read(const string& path) {
  if (path == "/pulls/101") return pull;
  if (path == "/commits/" + merge) return {{"sha", merge}, {"parents", {{{"sha", base}}, {{"sha", head}}}}};
  if (path == "/pulls/101/files?per_page=100&page=1")
    return json::array({{{"filename", "docs/readme.md"}},
      {{"status", "renamed"}, {"previous_filename", "rtl/core/slop_alu.sv"}, {"filename", "docs/file.md"}}});
  throw runtime_error("Unexpected GitHub request");
}

void discovery() {
  CHECK(input.at("id") == "pr-101-" + merge + "-short");
  for (const json& patch : json::array({{{"user", {{"id", 0}}}}, {{"draft", true}}, {{"state", "closed"}},
      {{"merge_commit_sha", nullptr}}, {{"head", {{"repo", {{"id", 1}}}, {"sha", head}}}},
      {{"base", {{"repo", nullptr}}}}, {{"number", 0}}, {{"labels", nullptr}}})) {
    json p = pull;
    p.update(patch);
    CHECK(candidate(p).is_null());
  }
  auto p = pull;
  p["labels"] = {{{"name", "full-regression"}}};
  CHECK(candidate(p).at("id") == "pr-101-" + merge + "-full");
  Controller ctrl{"table", read, {}, {}, {}};
  auto record = ctrl.discover(input);
  CHECK(record.at("base") == base);
  CHECK(record.at("lanes") == plan({"rtl/core/slop_alu.sv"}));

  for (string fault : {"partial", "stale", "changed", "duplicate", "rename", "conflict"}) {
    int calls = 0;
    ctrl.read = [&](const string& path) {
      json data = read(path);
      if (path == "/pulls/101") {
        if (fault == "changed" && ++calls == 2) data["merge_commit_sha"] = base;
        if (fault == "conflict") data["mergeable"] = false;
      } else if (path.find("/commits/") == 0) {
        if (fault == "stale") data["parents"][1]["sha"] = base;
      } else {
        if (fault == "partial") data.clear();
        if (fault == "duplicate") data[1]["filename"] = data[0]["filename"];
        if (fault == "rename") data[1].erase("previous_filename");
      }
      return data;
    };
    rejects([&]{ ctrl.discover(input); });
  }
  ctrl.read = [](const string& path) {
    if (path == "/pulls/101/files?per_page=100&page=2") return json::array({{{"filename", "Makefile"}}});
    json data = read(path);
    if (path == "/pulls/101") data["changed_files"] = 101;
    if (data.is_array())
      for (int i = 2; i < 100; ++i) data.push_back({{"filename", "docs/" + std::to_string(i)}});
    return data;
  };
  CHECK(ctrl.discover(input).at("lanes") == plan({"rtl/core/slop_alu.sv", "Makefile"}));
}

json result(const json& job) {
  string project = job.at("projectName");
  auto env = job.at("environmentVariablesOverride");
  env.push_back({{"name", "CI_SUITE"}, {"value", project.substr(12)}});
  return {{"id", project + ":" + job.at("idempotencyToken").get<string>()}, {"projectName", project},
          {"buildComplete", true}, {"buildStatus", "SUCCEEDED"}, {"sourceVersion", job.at("sourceVersion")},
          {"resolvedSourceVersion", job.at("sourceVersion")},
          {"source", {{"type", "GITHUB"}, {"location", "https://github.com/bubblebabyboi/slopcore.git"}}},
          {"environment", {{"privilegedMode", false}, {"environmentVariables", env}}}};
}

void receipts() {
  auto record = Controller{"table", read, {}, {}, {}}.discover(input);
  CHECK(evaluate(record, json::array()).at("state") == "pending");
  json rows = json::array();
  std::set<string> keys;
  for (bool full : {false, true}) {
    if (full) {
      record["lanes"] = plan({"Makefile", "tb/formal/a.sv", "scripts/build_dtbs.sh"}, true);
      record["full"] = true;
      rows.clear();
    }
    for (size_t i = 0; i < record.at("lanes").size(); ++i) {
      const auto job = request(record, i);
      string lane = record.at("lanes").at(i);
      const string key = job.at("idempotencyToken");
      CHECK(key.size() <= 64 && keys.insert(key).second);
      CHECK(job.at("sourceVersion") == merge);
      if (lane == "scalar") {
        const auto& vars = job.at("environmentVariablesOverride");
        CHECK(std::any_of(vars.begin(), vars.end(), [](const json& v) { return v.at("name") == "CI_COMPLETE"; }) == full);
      }
      rows.push_back(result(job));
      record["builds"][lane] = rows.back().at("id");
    }
    CHECK(evaluate(record, rows).at("state") == "success");
  }
  for (auto status : {"IN_PROGRESS", "FAILED", "STOPPED", "TIMED_OUT", "FAULT"}) {
    auto changed = rows;
    changed[0]["buildStatus"] = status;
    CHECK(evaluate(record, changed).at("state") == (string(status) == "IN_PROGRESS" ? "pending" : "failure"));
  }
  for (const json& patch : json::array({{{"sourceVersion", head}}, {{"resolvedSourceVersion", base}},
    {{"projectName", "other"}}, {{"buildComplete", false}}, {{"source", {{"type", "GITHUB"}, {"location", "other"}}}},
    {{"environment", {{"privilegedMode", false}, {"environmentVariables", json::array()}}}},
    {{"environment", {{"privilegedMode", true}}}}})) {
    auto changed = rows;
    changed[0].update(patch);
    CHECK(evaluate(record, changed).at("state") == "error");
  }
  auto partial = record;
  partial["lanes"] = {"rtl", "vector"};
  partial["builds"] = json::object();
  CHECK(evaluate(partial, rows).at("state") == "error");
  for (size_t i = 0; i < rows.size(); ++i) {
    if (record["lanes"][i] != "act" && record["lanes"][i] != "act-v1") continue;
    auto changed = rows;
    changed[i]["environment"]["environmentVariables"].push_back({{"name", "CI_SHARD"}, {"value", "scalar"}});
    CHECK(evaluate(record, changed).at("state") == "error");
  }
  auto duplicate = rows;
  auto& vars = duplicate[0]["environment"]["environmentVariables"];
  vars.push_back(json(vars.front()));
  CHECK(evaluate(record, duplicate).at("state") == "error");
  rows.erase(0);
  CHECK(evaluate(record, rows).at("state") == "error");
}

void retries(bool fail) {
  json ledger = json::object(), rows = json::array();
  size_t starts = 0;
  auto invoke = [&](const string& service, const string& action, const json& args) -> json {
    if (service == "dynamodb") {
      CHECK(args.at("TableName") == "table");
      if (action == "GetItem") {
        CHECK(args.at("ConsistentRead") == true && args.at("Key").at("id").at("S") == input.at("id"));
        return ledger;
      }
      CHECK(action == "PutItem");
      ledger["Item"] = args.at("Item");
      CHECK(ledger.at("Item").at("id").at("S") == input.at("id"));
      CHECK(ledger.at("Item").at("expires").at("N") == "2592001");
      return json::object();
    }
    CHECK(service == "codebuild");
    if (action == "StartBuild") {
      if (++starts == 1) throw runtime_error("capacity");
      rows.push_back(result(args));
      if (fail && starts == 2) rows.back()["buildStatus"] = "FAILED";
      return {{"build", rows.back()}};
    }
    CHECK(action == "BatchGetBuilds" && args.at("ids").size() == rows.size());
    return {{"builds", rows}};
  };
  auto api = [](const string& path) {
    if (path == "/pulls?state=open&per_page=100&page=1") return json::array({nullptr, pull});
    return read(path);
  };
  Controller ctrl{"table", api, invoke, []{ return 1234LL; }, [](const string&){}};
  CHECK(ctrl.run().at(0).at(1) == (fail ? "failure" : "pending"));
  CHECK(ctrl.run().at(0).at(1) == (fail ? "failure" : "success"));
  CHECK(ctrl.run().at(0).at(1) == (fail ? "failure" : "success"));
  auto stored = json::parse(ledger.at("Item").at("result").at("S").get<string>());
  CHECK(starts == stored.at("lanes").size() + 1 && rows.size() == stored.at("lanes").size());
  CHECK(ci::valid_plan(stored, true));
  if (fail) return;
  CHECK(stored.at("updated") == 1234 && stored.at("head") == head && stored.at("base") == base);
  auto missing = stored;
  missing["builds"].erase("rtl");
  ledger["Item"]["result"]["S"] = missing.dump();
  CHECK(ctrl.run().at(0).at(1) == "error");
  stored["head"] = merge;
  ledger["Item"]["result"]["S"] = stored.dump();
  CHECK(ctrl.run().at(0).at(1) == "unconfirmed");
}
} // namespace

int main() {
  paths();
  discovery();
  receipts();
  retries(false);
  retries(true);
  std::cout << "PR controller tests passed\n";
}
