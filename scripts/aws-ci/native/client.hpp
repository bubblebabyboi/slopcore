#pragma once
#include "dispatch.hpp"

// Use the deployed controller's project map. The command line cannot
// override the source, buildspec, credentials, or environment variables.
namespace ci::client {
using std::string;
using std::runtime_error;

struct Result {
  int code;
  string text;
};
using Call = std::function<json(const string&, const string&, const json&)>;

inline json plan(const string& sha, const string& lane, long long now) {
  auto lanes = dispatcher::scheduled();
  lanes.insert(lanes.end(), {"debian", "debian-v1", "compliance"});
  const auto pos = std::find(lanes.begin(), lanes.end(), lane);
  if (pos == lanes.end()) throw runtime_error("Unknown CodeBuild lane");

  // Repeating the same request within the CodeBuild idempotency window
  // uses one receipt. Spike also needs the UTC date to rotate the seeds.
  string prefix = "board-";
  if (lane.rfind("spike-", 0) == 0) {
    std::time_t seconds = now / 1000;
    std::tm utc{};
    char day[16];
    if (!gmtime_r(&seconds, &utc) || !std::strftime(day, sizeof day, "%Y-%m-%d", &utc))
      throw runtime_error("Missing UTC date");
    prefix = string("night-") + day + "-b";
  }
  return build_request(prefix + sha + "-" + std::to_string(pos - lanes.begin()), lane, sha);
}

inline string project(const string& id, const string& sha, long long now) {
  const string prefix = "slopcore-ci-";
  const auto colon = id.find(':');
  if (id.rfind(prefix, 0) || colon == string::npos || colon == id.size() - 1 ||
      id.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_", colon + 1) != string::npos)
    throw runtime_error("Expected a Slopcore CodeBuild project:id");
  const auto name = id.substr(0, colon);
  auto lane = name.substr(prefix.size());
  if (lane == "linux") lane = "linux-default";
  if (lane == "spike") lane = "spike-inorder";
  if (plan(sha, lane, now).at("projectName") != name) throw runtime_error("Unknown CodeBuild project");
  return name;
}

inline Result status(const json& b, const string& id, const string& name, const string& sha) {
  const auto& src = b.at("source");
  const auto& env = b.at("environment");
  if (b.at("id") != id || b.at("projectName") != name || b.at("sourceVersion") != sha ||
      (b.contains("resolvedSourceVersion") && b.at("resolvedSourceVersion") != sha) ||
      src.at("type") != "GITHUB" || src.at("location") != "https://github.com/bubblebabyboi/slopcore.git" ||
      env.at("privilegedMode") != false)
    throw runtime_error("Unverified CodeBuild source or project");
  bool suite = false;
  for (const auto& var : env.at("environmentVariables")) {
    if (var.at("name") != "CI_SUITE") continue;
    if (suite || var.at("value") != name.substr(12)) throw runtime_error("Unexpected CI_SUITE");
    suite = true;
  }
  if (!suite) throw runtime_error("Missing CI_SUITE");

  const string state = b.at("buildStatus");
  if (state == "IN_PROGRESS" && b.at("buildComplete") == false) return {3, state};
  if (b.at("buildComplete") != true) throw runtime_error("Inconsistent completion flag");
  if (state == "SUCCEEDED" && b.contains("resolvedSourceVersion")) return {0, state};
  if (state == "FAILED" || state == "FAULT" || state == "STOPPED" || state == "TIMED_OUT")
    return {1, state};
  throw runtime_error("Unverified build status");
}

inline Result run(const string& command, const string& sha, const string& target,
                  long long now, const Call& call) {
  if (!dispatcher::valid_sha(sha)) throw runtime_error("Expected a full lowercase commit SHA");
  if (command == "status") {
    const auto name = project(target, sha, now);
    const auto reply = call("codebuild", "BatchGetBuilds", {{"ids", json::array({target})}});
    const auto& builds = reply.at("builds");
    if (!builds.is_array() || builds.size() != 1 || (reply.contains("buildsNotFound") && !reply.at("buildsNotFound").empty()))
      throw runtime_error("Missing or ambiguous build");
    return status(builds.at(0), target, name, sha);
  }
  if (command != "plan" && command != "submit") throw runtime_error("Expected plan, submit or status");
  const auto job = plan(sha, target, now);
  if (command == "plan") return {0, job.dump()};
  const auto reply = call("codebuild", "StartBuild", job);
  const auto& build = reply.at("build");
  const string id = build.at("id");
  if (project(id, sha, now) != job.at("projectName") || build.at("projectName") != job.at("projectName") ||
      build.at("sourceVersion") != sha) throw runtime_error("Mismatched CodeBuild receipt");
  return {0, id};
}
} // namespace ci::client
