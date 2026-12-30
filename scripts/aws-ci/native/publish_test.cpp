#include "publish.hpp"
#include <iostream>

using ci::json;
using std::string;
using ci::publisher::job;
using ci::publisher::report;

static const string sha = "0123456789012345678901234567890123456789";
static constexpr long long now = 1798659000000LL;

static void require(bool ok) {
  if (!ok) throw std::runtime_error("Unexpected badge result");
}

static json build(const string& name, const string& status = "SUCCEEDED") {
  auto r = ci::build_request("test", name, sha);
  string project = r.at("projectName");
  auto settings = r.at("environmentVariablesOverride");
  settings.push_back({{"name", "CI_SUITE"}, {"value", project.substr(12)}});
  return {{"projectName", project}, {"source", {{"location", "https://github.com/bubblebabyboi/slopcore.git"}}},
          {"environment", {{"environmentVariables", settings}}}, {"sourceVersion", sha}, {"resolvedSourceVersion", sha},
          {"buildStatus", status}, {"buildComplete", status != "IN_PROGRESS"}, {"startTime", 0}, {"endTime", 120}};
}

static json fixture() {
  json records;
  const auto lanes = ci::groups();
  for (const auto& [name, list] : lanes.items()) {
    json builds;
    for (const string lane : list) builds[lane] = build(lane);
    records[name] = {{"sha", sha}, {"time", "1970-01-01T00:00:00.000Z"}, {"builds", builds}};
  }
  return records;
}

static string logs(const json& b) {
  return b.at("projectName") == "slopcore-ci-evidence" ?
      "slop-ci: F2 Debian 23/23\nslop-ci: LICENSE GPLv3\nslop-ci: PASS evidence" : "";
}

static void rtl_refresh() {
  const string current(40, 'a');
  auto check = [&](bool resolve, const json& builds, const string& state) {
    json data = {{"rtl", fixture().at("rtl")}};
    auto read = [&](const string& path) -> json {
      require(path == "/commits/main");
      if (!resolve) throw std::runtime_error("GitHub unavailable");
      return {{"sha", current}};
    };
    auto fetch = [&]() -> json {
      if (builds.is_null()) throw std::runtime_error("CodeBuild unavailable");
      return builds;
    };
    try { ci::publisher::refresh_rtl(data, read, fetch); }
    catch (const std::runtime_error&) { require(!resolve || builds.is_null()); }
    auto rtl = report(data, logs, now)["badges"][0];
    require(rtl["sha"] == (resolve ? current : sha) && rtl["state"] == state);
    if (state == "unknown") require(rtl["time"].is_null());
  };
  check(false, nullptr, "passing");
  check(true, nullptr, "unknown");
  check(true, json::array({build("rtl")}), "unknown");
  auto run = build("rtl");
  run["sourceVersion"] = run["resolvedSourceVersion"] = current;
  check(true, json::array({run}), "passing");
}

int main() {
  rtl_refresh();
  // Every one of the 17 core jobs matters.
  auto data = fixture();
  data["act"]["builds"] = json::object();
  auto& core = data["core"]["builds"];
  require(core.size() == 17);
  core["scalar-v1"] = build("scalar-v1", "IN_PROGRESS");
  require(report(data, logs, now)["badges"][1]["value"] == "running 16/17");
  for (auto& [name, b] : core.items()) {
    b = build(name, "FAILED");
    require(report(data, logs, now)["badges"][1]["state"] == "failing");
    b = build(name);
  }
  require(report(data, logs, now)["badges"][1]["state"] == "passing");
  core.erase("unit");
  require(report(data, logs, now)["badges"][1]["state"] == "unknown");

  // The requested revision, core, test scope and project must all match.
  require(job("rtl", build("vector"), sha)["state"] == "unknown");
  require(job("scalar", build("scalar-v1"), sha)["state"] == "unknown");
  require(job("act", build("act-scalar"), sha)["state"] == "unknown");
  auto changed = build("rtl");
  changed["resolvedSourceVersion"] = string(40, 'f');
  require(job("rtl", changed, sha)["state"] == "unknown");
  changed = build("unit");
  changed["buildComplete"] = false;
  require(job("unit", changed, sha)["state"] == "unknown");
  for (const auto status : {"FAULT", "STOPPED", "TIMED_OUT"})
    require(job("rtl", build("rtl", status), sha)["state"] == "failing");

  // Missing logs must never manufacture counts, a licence or a hardware pass.
  auto result = report(fixture(), logs, now);
  require(result["badges"][0]["jobs"][0]["minutes"] == 2);
  size_t i = 0;
  for (const auto value : {"passing", "passing", "unknown", "unknown", "Debian 23/23", "GPLv3"})
    require(result["badges"][i++]["value"] == value);
  result = report(fixture(), [](const json&) { return string(); }, now);
  for (i = 2; i < 6; ++i) require(result["badges"][i]["value"] == "unknown");
  result = report({}, logs, now);
  for (const auto& badge : result.at("badges")) require(badge.at("state") == "unknown");
  std::cout << "CI report checks passed\n";
  return 0;
}
