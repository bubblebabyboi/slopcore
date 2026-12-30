#pragma once
// Only the scheduled publisher can overwrite the public files. Do not expose
// credentials, private logs or AWS identifiers in those files or in errors.
#include "native.hpp"
#include "dispatch.hpp"
#include "metrics.hpp"
#include "render.hpp"
#include <cmath>
#include <ctime>
#include <iomanip>
#include <optional>

namespace ci::publisher {
using std::string;
using std::to_string;

inline string iso(long long ms) {
  if (ms < 0 || ms > 253402300799999LL) throw std::runtime_error("Invalid timestamp");
  std::time_t seconds = ms / 1000;
  std::tm utc{};
  if (!gmtime_r(&seconds, &utc)) throw std::runtime_error("Invalid timestamp");
  std::ostringstream out;
  out << std::put_time(&utc, "%Y-%m-%dT%H:%M:%S") << '.' << std::setw(3) << std::setfill('0') << ms % 1000 << 'Z';
  return out.str();
}

inline json job(const string& name, const json& build, const string& sha) {
  json item = {{"name", name}, {"state", "unknown"}, {"minutes", nullptr}};
  if (!build.is_object()) return item;
  try {
    const auto expected = build_request("report", name, sha);
    const string project = expected.at("projectName");
    if (build.at("projectName") != project || build.at("sourceVersion") != sha ||
        build.at("source").at("location") != render::repo + ".git") return item;
    std::map<string, string> settings;
    for (const auto& e : build.at("environment").at("environmentVariables"))
      settings[e.at("name").get<string>()] = e.value("value", "");
    if (settings["CI_SUITE"] != project.substr(12) ||
        ((name == "act" || name == "act-v1") && !settings["CI_SHARD"].empty())) return item;
    for (const auto& e : expected.at("environmentVariablesOverride"))
      if (settings[e.at("name").get<string>()] != e.at("value")) return item;

    const string status = build.at("buildStatus");
    if (status == "IN_PROGRESS") {
      item["state"] = "running";
      return item;
    }
    if (status == "SUCCEEDED") {
      if (build.at("buildComplete") != true || build.at("resolvedSourceVersion") != sha) return item;
      item["state"] = "passing";
    } else if (status == "FAILED" || status == "FAULT" || status == "TIMED_OUT" || status == "STOPPED") {
      item["state"] = "failing";
    } else return item;
    // Raw CodeBuild timestamps are epoch seconds.
    if (build.contains("startTime") && build.at("startTime").is_number() &&
        build.contains("endTime") && build.at("endTime").is_number())
      item["minutes"] = (build.at("endTime").get<double>() - build.at("startTime").get<double>()) / 60;
  } catch (const json::exception&) {
    item["state"] = "unknown";
  }
  return item;
}

struct Detail { string note, title, path; };
inline const std::map<string, Detail> details = {
    {"rtl", {"RTL, host checks, lint and synthesis.", "RTL suite", ".github/workflows/regression.yml"}},
    {"core", {"Full core regression on main, with vectors off and on. The badge requires all 17 AWS builds for one commit.",
              "Core tests", ".github/workflows/core-regression.yml"}},
    {"isa", {"Unique test names checked on both scalar builds. The smoke subset is checked separately.",
             "ISA coverage", "docs/COMPLIANCE.md"}},
    {"act", {"Unique tests with vectors enabled. Each shard must agree on both cores and their FPGA variants. The scalar suite also runs without vectors.",
             "Documented exceptions", "sw/act4-core/waivers.txt"}},
    {"f2", {"CodeBuild verifies the saved Debian boot and test results from the 250 MHz F2 release. This checks the release record without flashing a new image.",
            "Hardware run", "docs/evidence/f2-250mhz-release-2026-12-30/debian.txt#L31-L62"}},
    {"license", {"The project licence covers original Slopcore code and documentation. Separately licensed files and third-party components retain their own terms.",
                 "Licence text", "LICENSE"}}};

inline json describe(const render::Section& section, const json& records, const string& group, const json& lanes) {
  const auto& info = details.at(section.id);
  json jobs = json::array(), links = json::array(), sha, time;
  size_t passed = 0;
  bool failed = false, missing = false;
  if (records.contains(group) && records.at(group).is_object()) {
    const auto& record = records.at(group);
    sha = record.at("sha");
    time = record.at("time");
    const auto& builds = record.at("builds");
    links.push_back({{"title", info.title}, {"url", render::repo + "/blob/" + sha.get<string>() + "/" + info.path}});
    for (const auto& lane : lanes) {
      const string name = lane;
      auto j = job(name, builds.contains(name) ? builds.at(name) : json(nullptr), sha);
      failed |= j.at("state") == "failing";
      missing |= j.at("state") == "unknown";
      passed += j.at("state") == "passing";
      jobs.push_back(std::move(j));
    }
  }
  string state = failed ? "failing" : (missing || jobs.empty()) ? "unknown" :
                 passed == jobs.size() ? "passing" : "running";
  string value = state;
  if (state == "running" && jobs.size() > 1) value += " " + to_string(passed) + "/" + to_string(jobs.size());
  return {{"id", section.id}, {"label", section.label}, {"jobs", jobs}, {"state", state}, {"value", value},
          {"note", info.note}, {"sha", sha}, {"time", time}, {"links", links}};
}

template <typename Read>
inline json report(const json& records, Read read, long long now) {
  const auto lanes = groups();
  json badges = json::array();
  std::optional<metrics::Names> evidence;
  for (const auto& s : render::sections) {
    const string group = s.id == "isa" ? "core" : (s.id == "f2" || s.id == "license") ? "evidence" : s.id;
    auto badge = describe(s, records, group, s.id == "isa" ? json::array({"scalar", "scalar-v1"}) : lanes.at(group));
    if (badge.at("state") == "passing") {
      try {
        const auto& builds = records.at(group).at("builds");
        if (s.id == "isa" || s.id == "act") {
          metrics::Logs data;
          for (const auto& j : badge.at("jobs")) {
            const string name = j.at("name");
            data[name] = read(builds.at(name));
          }
          const auto counts = s.id == "isa" ? metrics::isa(data) : metrics::act(data);
          badge["value"] = to_string(counts.passed) + "/" + to_string(counts.total) +
                           (counts.waived ? " · " + to_string(counts.waived) + " waived" : "");
        } else if (group == "evidence") {
          if (!evidence) {
            evidence.emplace();
            metrics::Records lines(read(builds.at("evidence")), {"slop-ci:"});
            evidence->insert(lines.lines.begin(), lines.lines.end());
          }
          const string result = s.id == "f2" ? "Debian 23/23" : "GPLv3";
          const string marker = s.id == "f2" ? "slop-ci: F2 " : "slop-ci: LICENSE ";
          metrics::check(evidence->count("slop-ci: PASS evidence") && evidence->count(marker + result));
          badge["value"] = result;
        }
      } catch (const std::exception&) {
        log("Unverified results for " + s.id);
        badge["state"] = badge["value"] = "unknown";
      }
    }
    badges.push_back(std::move(badge));
  }
  return {{"updated", iso(now)}, {"badges", std::move(badges)}};
}

inline json item(const string& id) {
  return aws("dynamodb", "GetItem", {{"TableName", env("LEDGER")}, {"Key", {{"id", {{"S", id}}}}},
                                     {"ConsistentRead", true}}).value("Item", json::object());
}

inline json batch(const json& ids) {
  if (ids.empty()) return json::array();
  return aws("codebuild", "BatchGetBuilds", {{"ids", ids}}).at("builds");
}

inline long long number(const json& row, const string& key) {
  const string s = row.at(key).at("N");
  if (s.find_first_not_of("0123456789") != string::npos) throw std::runtime_error("Invalid ledger time");
  return std::stoll(s);
}

inline json load(const string& group, const json& lanes) {
  const auto row = item("latest-" + group);
  if (row.empty() || number(row, "expires") <= now_ms() / 1000) return nullptr;
  const string sha = row.at("sha").at("S"), prefix = row.at("prefix").at("S");
  static const std::regex valid(R"((manual-\d+|night-\d{4}-\d\d-\d\d|initial-[a-f0-9]{40})-)");
  if (!dispatcher::valid_sha(sha) || !std::regex_match(prefix, valid)) return nullptr;
  std::map<string, string> ids;
  std::set<string> unique;
  for (const auto& lane : lanes) {
    string name = lane;
    const auto row = item(prefix + name);
    if (!row.contains("build")) continue;
    string id = row.at("build").at("S");
    if (!id.empty()) unique.insert(ids[name] = id);
  }
  json builds = json::object();
  for (const auto& b : batch(unique))
    for (const auto& [lane, id] : ids)
      if (b.at("id") == id) builds[lane] = b;
  return {{"sha", sha}, {"time", iso(number(row, "started"))}, {"builds", std::move(builds)}};
}

inline json recent_rtl() {
  auto ids = aws("codebuild", "ListBuildsForProject", {{"projectName", "slopcore-ci-rtl"}}).at("ids");
  if (ids.size() > 40) ids.erase(ids.begin() + 40, ids.end());
  return batch(ids);
}

template <typename Read, typename Fetch>
inline void refresh_rtl(json& records, Read read, Fetch fetch) {
  const string sha = read("/commits/main").at("sha");
  if (!dispatcher::valid_sha(sha)) return;
  // The indexed run is a fallback only while main is unknown. Invalidate
  // it before any AWS call so a failed lookup cannot keep a stale pass.
  records["rtl"] = {{"sha", sha}, {"time", nullptr}, {"builds", json::object()}};
  const auto builds = fetch();
  const json* last = nullptr;
  for (const auto& b : builds)
    if (b.value("sourceVersion", "") == sha && (!last || b.at("buildNumber") > last->at("buildNumber"))) last = &b;
  if (last) records["rtl"] = {{"sha", sha}, {"time", iso(std::llround(last->at("startTime").get<double>() * 1000))},
                              {"builds", {{"rtl", *last}}}};
}

inline string read_log(const json& build) {
  const string id = build.at("id"), project = build.at("projectName");
  if (id.rfind(project + ":", 0) != 0) throw std::runtime_error("Unexpected build ID");
  json query = {{"logGroupName", "/aws/codebuild/" + project}, {"logStreamName", id.substr(project.size() + 1)},
                {"startFromHead", true}};
  string text;
  for (int i = 0; i < 32; ++i) {
    auto page = aws("logs", "GetLogEvents", query);
    for (const auto& event : page.at("events")) text += event.at("message").get<string>() + '\n';
    const string token = page.value("nextForwardToken", "");
    if (token.empty() || token == query.value("nextToken", "")) return text;
    query["nextToken"] = token;
  }
  throw std::runtime_error("Oversize log");
}
}  // namespace ci::publisher

namespace ci {
inline json publish() {
  using std::string;
  auto lanes = groups();
  json records = json::object();
  for (const auto& [group, names] : lanes.items()) {
    try { records[group] = publisher::load(group, names); }
    catch (const std::exception&) { log("Cannot read group " + group); }
  }
  try { publisher::refresh_rtl(records, github, publisher::recent_rtl); }
  catch (const std::exception&) { log("Cannot verify current RTL build"); }

  const auto data = publisher::report(records, publisher::read_log, now_ms());
  const string cache = "public, max-age=60, must-revalidate";
  put_object("index.html", render::html(data), "text/html; charset=utf-8", cache);
  json result = json::array();
  for (const auto& b : data.at("badges")) {
    string id = b.at("id");
    put_object(id + ".svg", render::svg(b), "image/svg+xml", cache);
    const auto& sha = b.at("sha");
    result.push_back(json::array({id, b.at("value"), sha.is_string() ? json(sha.get<string>().substr(0, 8)) : sha}));
  }
  log(result.dump());
  return result;
}
}  // namespace ci
