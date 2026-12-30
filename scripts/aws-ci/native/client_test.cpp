// Offline only. The injected callback sees the same JSON as the AWS client.
#include "client.hpp"
#include <cstdlib>
#include <iostream>
#include <set>

namespace {
using ci::json;
using ci::client::run;
using std::string;
const string sha(40, 'a'), wrong(40, 'b');
constexpr long long now = 1735689600000LL; // 2025-01-01 UTC

void check(bool ok) {
  if (!ok) std::abort();
}
template<class F> void rejects(F f) {
  try { f(); } catch (const std::runtime_error&) { return; }
  std::abort();
}

void submissions() {
  auto lanes = ci::dispatcher::scheduled();
  lanes.insert(lanes.end(), {"debian", "debian-v1", "compliance"});
  std::set<string> tokens;
  for (const auto& lane : lanes) {
    auto planned = run("plan", sha, lane, now, {});
    const auto job = json::parse(planned.text);
    const string key = job.at("idempotencyToken");
    check(planned.code == 0 && job == ci::build_request(key, lane, sha));
    check(key.size() <= 64 && tokens.insert(key).second);
    if (lane.rfind("spike-", 0) == 0) check(key.rfind("night-2025-01-01-", 0) == 0);
    const string name = job.at("projectName"), id = name + ":abc-123";
    auto started = run("submit", sha, lane, now, [&](const string& service, const string& action, const json& args) {
      check(service == "codebuild" && action == "StartBuild" && args == job);
      return json{{"build", {{"id", id}, {"projectName", name}, {"sourceVersion", sha}}}};
    });
    check(started.code == 0 && started.text == id);
  }
  rejects([]{ run("submit", sha, "rtl", now, [](auto&, auto&, auto&) {
    return json{{"build", {{"id", "slopcore-ci-rtl:abc"}, {"projectName", "slopcore-ci-rtl"}, {"sourceVersion", wrong}}}};
  }); });
  // An empty callback would throw bad_function_call if validation ever tried to use it.
  rejects([]{ run("submit", "main", "rtl", now, {}); });
  rejects([]{ run("submit", sha, "other", now, {}); });
  rejects([]{ run("status", sha, "other:abc", now, {}); });
  rejects([]{ run("status", sha, "slopcore-ci-invalid:abc", now, {}); });
  rejects([]{ run("status", sha, "slopcore-ci-rtl:", now, {}); });
  rejects([]{ run("status", sha, "slopcore-ci-rtl:abc\nxyz", now, {}); });
}

void results() {
  const string name = "slopcore-ci-linux", id = name + ":abc-123";
  const json row = {{"id", id}, {"projectName", name}, {"sourceVersion", sha}, {"resolvedSourceVersion", sha},
    {"buildComplete", true}, {"buildStatus", "SUCCEEDED"},
    {"source", {{"type", "GITHUB"}, {"location", "https://github.com/bubblebabyboi/slopcore.git"}}},
    {"environment", {{"privilegedMode", false}, {"environmentVariables", {{{"name", "CI_SUITE"}, {"value", "linux"}}}}}}};
  auto lookup = [&](const json& rows) {
    return run("status", sha, id, now, [&](const string& service, const string& action, const json& args) {
      check(service == "codebuild" && action == "BatchGetBuilds" && args.at("ids") == json::array({id}));
      return json{{"builds", rows}};
    });
  };
  auto good = lookup(json::array({row}));
  check(good.code == 0 && good.text == "SUCCEEDED");
  auto pending = row;
  pending["buildComplete"] = false;
  pending["buildStatus"] = "IN_PROGRESS";
  pending.erase("resolvedSourceVersion");
  check(lookup(json::array({pending})).code == 3);
  auto unresolved = row;
  unresolved.erase("resolvedSourceVersion");
  rejects([&]{ lookup(json::array({unresolved})); });
  auto duplicate = row;
  auto& vars = duplicate["environment"]["environmentVariables"];
  vars.push_back(json(vars.front()));
  rejects([&]{ lookup(json::array({duplicate})); });
  for (const auto* state : {"FAILED", "STOPPED", "TIMED_OUT", "FAULT"}) {
    auto failed = row;
    failed["buildStatus"] = state;
    check(lookup(json::array({failed})).code == 1);
  }
  for (const auto& patch : json::array({{{"id", name + ":other"}}, {{"projectName", "slopcore-ci-rtl"}},
      {{"sourceVersion", wrong}}, {{"resolvedSourceVersion", wrong}}, {{"buildComplete", false}},
      {{"buildStatus", "IN_PROGRESS"}}, {{"buildStatus", "UNKNOWN"}}, {{"environment", {{"privilegedMode", true}}}},
      {{"source", {{"type", "GITHUB"}, {"location", "other"}}}}})) {
    auto bad = row;
    bad.update(patch);
    rejects([&]{ lookup(json::array({bad})); });
  }
  rejects([&]{ lookup(json::array()); });
  rejects([&]{ lookup(json::array({row, row})); });
}
} // namespace

int main() {
  submissions();
  results();
  std::cout << "CodeBuild client tests passed\n";
}
