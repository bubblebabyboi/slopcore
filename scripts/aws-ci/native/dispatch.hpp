#pragma once

// Manual and scheduled CodeBuild requests. No GitHub credentials.
#include "native.hpp"

#include <algorithm>
#include <cmath>
#include <ctime>
#include <functional>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace ci {
namespace dispatcher {
using std::string;
using Lanes = std::vector<string>;
inline const Lanes core = {
    "vector", "scalar", "unit", "reference", "sdk", "crypto", "soc", "directed", "act",
    "scalar-v1", "unit-v1", "reference-v1", "sdk-v1", "crypto-v1", "soc-v1", "directed-v1", "act-v1"};
inline const Lanes shards = {"act-scalar", "act-scalar-v1", "act-vector-int-a-v1", "act-vector-int-b-v1",
                             "act-vector-fp-v1", "act-vector-mem-a-v1", "act-vector-mem-b-v1"};

inline bool valid_sha(const string& sha) {
  return sha.size() == 40 && sha.find_first_not_of("0123456789abcdef") == string::npos;
}
}  // namespace dispatcher

inline std::vector<std::string> all() {
  std::vector<std::string> lanes{"rtl"};
  lanes.insert(lanes.end(), dispatcher::core.begin(), dispatcher::core.end());
  for (const std::string cpu : {"fpga", "ooo-fpga", "default", "inorder"}) {
    lanes.push_back("linux-" + cpu);
    lanes.push_back("linux-" + cpu + "-v1");
  }
  lanes.insert(lanes.end(), dispatcher::shards.begin(), dispatcher::shards.end());
  return lanes;
}

inline json groups() {
  return {{"rtl", {"rtl"}}, {"core", dispatcher::core}, {"act", dispatcher::shards}, {"evidence", {"evidence"}}};
}

namespace dispatcher {
inline Lanes scheduled() {
  auto lanes = all();
  lanes.insert(lanes.end(), {"clean", "formal", "spike-inorder", "spike-inorder-v1", "spike-ooo",
                             "spike-ooo-v1", "spike-fpga", "spike-fpga-v1", "evidence"});
  return lanes;
}
inline bool allowed(const string& lane) {
  static const Lanes nightly = scheduled();
  return lane == "debian" || lane == "debian-v1" || lane == "compliance" ||
         std::find(nightly.begin(), nightly.end(), lane) != nightly.end();
}

inline string rotation_day(const string& key) {
  // Only the scheduled key carries a Spike rotation date.
  constexpr char format[] = "night-####-##-##-";
  for (size_t i = 0; format[i]; i++) {
    if (i >= key.size() || (format[i] == '#' ? (key[i] < '0' || key[i] > '9') : key[i] != format[i]))
      throw std::runtime_error("Missing Spike rotation date");
  }
  return key.substr(6, 10);
}
}  // namespace dispatcher

inline json build_request(const std::string& key, const std::string& lane, const std::string& sha) {
  if (!dispatcher::valid_sha(sha) || !dispatcher::allowed(lane)) throw std::runtime_error("Invalid build request");
  const bool vector = lane.size() >= 3 && lane.compare(lane.size() - 3, 3, "-v1") == 0;
  std::string name = vector ? lane.substr(0, lane.size() - 3) : lane;
  json vars = json::array();
  auto set = [&](const std::string& k, const std::string& v) {
    vars.push_back({{"name", k}, {"value", v}, {"type", "PLAINTEXT"}});
  };
  set("CI_VECTOR", vector ? "1" : "0");
  if (name == "scalar") set("CI_COMPLETE", "1");
  if (name.rfind("linux-", 0) == 0 || name.rfind("spike-", 0) == 0) {
    if (name.rfind("spike-", 0) == 0) set("CI_DAY", dispatcher::rotation_day(key));
    set("CI_CORE", name.substr(6));
    name.resize(5);
  }
  if (name.rfind("act-", 0) == 0) {
    set("CI_SHARD", name.substr(4));
    name = "act";
  }
  return {{"projectName", "slopcore-ci-" + name}, {"sourceVersion", sha}, {"idempotencyToken", key},
          {"environmentVariablesOverride", vars}};
}
}  // namespace ci

namespace ci::dispatcher {
constexpr long long hour = 3600000;
struct Job {
  string key, lane, sha;
};
using Jobs = std::vector<Job>;

inline const json& field(const json& object, const char* name) {
  static const json missing;
  const auto it = object.find(name);
  return it == object.end() ? missing : *it;
}

// GitHub and the installation time use UTC. Keep milliseconds for the one-hour cutoff.
inline std::optional<long long> parse_time(const json& value) {
  if (!value.is_string()) return {};
  const auto& s = value.get_ref<const string&>();
  if (s.size() < 20 || s.back() != 'Z') return {};
  int ms = 0;
  if (s.size() > 20) {
    if (s[19] != '.' || s.size() < 22) return {};
    for (size_t i = 20, scale = 100; i + 1 < s.size(); i++, scale /= 10) {
      if (s[i] < '0' || s[i] > '9') return {};
      ms += int(scale) * (s[i] - '0');
    }
  }
  std::tm tm{};
  const char* format = "%Y-%m-%dT%H:%M:%S";
  if (strptime(s.c_str(), format, &tm) != s.c_str() + 19) return {};
  const auto sec = timegm(&tm);
  char normalized[32];
  if (!std::strftime(normalized, sizeof normalized, format, &tm) || s.compare(0, 19, normalized) != 0) return {};
  return sec * 1000LL + ms;
}

struct Workflow {
  int id;
  string file;
  Lanes lanes, badges;
};
inline const std::vector<Workflow> workflows = {
    {382655838, "regression", {"rtl"}, {"rtl"}},
    {385010449, "core-regression", core, {"core"}},
    {469539631, "full-regression", all(), {"rtl", "core", "act"}},
    {472392146, "clean-install", {"clean"}, {}},
    {469863819, "formal", {"formal"}, {}},
    {472721152, "debian-qemu", {"debian", "debian-v1"}, {}}};

inline json text_value(const string& s) { return {{"S", s}}; }
inline json number(long long n) { return {{"N", std::to_string(n)}}; }

struct Poller {
  string table;
  long long now, since;
  std::function<json(const string&)> get;
  std::function<json(const string&, const string&, const json&)> call;
  std::function<void(const string&)> write_log;

  bool recent(long long at) const { return at >= since && now >= at && now - at < hour; }

  json item(const string& key) const {
    const json reply = call("dynamodb", "GetItem", {{"TableName", table}, {"Key", {{"id", text_value(key)}}},
                                                     {"ConsistentRead", true}});
    return field(reply, "Item");
  }

  void put(const string& key, json data, json params = json::object()) const {
    data["id"] = text_value(key);
    data["expires"] = number(now / 1000 + 172800);
    params["TableName"] = table;
    params["Item"] = std::move(data);
    call("dynamodb", "PutItem", params);
  }

  // A retry or an older run must never move the badge index backwards.
  // Badge writes are independent of build submission.
  void track(const Lanes& badges, const string& prefix, const string& sha, long long at) const {
    for (const string& group : badges) {
      try {
        put("latest-" + group, {{"prefix", text_value(prefix)}, {"sha", text_value(sha)}, {"started", number(at)}},
            {{"ConditionExpression", "attribute_not_exists(id) OR started < :at"},
             {"ExpressionAttributeValues", {{":at", number(at)}}}});
      } catch (const std::exception& e) {
        if (string(e.what()).find("ConditionalCheckFailedException") == string::npos)
          write_log("Cannot update badge index " + group);
      }
    }
  }

  Jobs manual() const {
    const json result = get("/actions/runs?event=workflow_dispatch&actor=bubblebabyboi&per_page=100");
    const json& runs = result.at("workflow_runs");
    if (!runs.is_array()) throw std::runtime_error("Invalid workflow list");
    Jobs jobs;
    for (const auto& run : runs) {
      const auto& id = field(run, "id");
      const auto at = parse_time(field(run, "created_at"));
      const auto& sha = field(run, "head_sha");
      if (!at || !recent(*at) || !id.is_number_integer() || std::abs(id.get<double>()) > 9007199254740991.0 ||
          !sha.is_string() || !valid_sha(sha.get_ref<const string&>()) ||
          field(run, "event") != "workflow_dispatch" || field(run, "run_attempt") != 1 ||
          field(field(run, "repository"), "id") != 1416198669 || field(field(run, "head_repository"), "id") != 1416198669 ||
          field(field(run, "actor"), "id") != 29047827 || field(field(run, "triggering_actor"), "id") != 29047827 ||
          field(run, "conclusion") == "cancelled" || field(run, "conclusion") == "skipped") continue;
      for (const auto& flow : workflows) {
        if (field(run, "workflow_id") != flow.id || field(run, "path") != ".github/workflows/" + flow.file + ".yml")
          continue;
        const string prefix = "manual-" + std::to_string(id.get<long long>()) + "-";
        for (const auto& lane : flow.lanes) jobs.push_back({prefix + lane, lane, sha.get<string>()});
        if (field(run, "head_branch") == "main") track(flow.badges, prefix, sha.get<string>(), *at);
        break;
      }
    }
    return jobs;
  }

  // Pin main before the first request. On retry never mix two commits.
  Jobs scheduled_jobs(const string& day, long long at, bool weekly) const {
    const string prefix = (weekly ? "week-" : "night-") + day + "-";
    const string key = prefix + "source";
    const json saved = field(field(item(key), "sha"), "S");
    const string sha = saved.is_null() ? get("/commits/main").at("sha").get<string>() : saved.get<string>();
    if (!valid_sha(sha)) throw std::runtime_error("Invalid nightly source");
    if (saved.is_null())
      put(key, {{"sha", text_value(sha)}}, {{"ConditionExpression", "attribute_not_exists(id)"}});
    if (!weekly) track({"rtl", "core", "act", "evidence"}, prefix, sha, at);
    Jobs jobs;
    for (const auto& lane : (weekly ? Lanes{"compliance"} : scheduled())) jobs.push_back({prefix + lane, lane, sha});
    return jobs;
  }

  void submit(const Job& job) const {
    const json request = build_request(job.key, job.lane, job.sha);
    if (!item(job.key).is_null()) return;
    const auto response = call("codebuild", "StartBuild", request);
    const json& id = field(field(response, "build"), "id");
    if (!id.is_string() || id == "") throw std::runtime_error("No build ID");
    put(job.key, {{"build", text_value(id.get<string>())}});
    write_log(json{{"key", job.key}, {"sha", job.sha}, {"id", id}}.dump());
  }

  json poll() const {
    int failed = 0;
    size_t eligible = 0;
    // A failed discovery or project must not block unrelated launches.
    auto batch = [&](const string& source, auto discover) {
      try {
        const auto jobs = discover();
        eligible += jobs.size();
        for (const auto& job : jobs) {
          try {
            submit(job);
          } catch (const std::exception&) {
            write_log("Cannot submit " + job.key);
            failed++;
          }
        }
      } catch (const std::exception&) {
        write_log("Cannot discover " + source);
        failed++;
      }
    };
    const std::time_t seconds = now / 1000;
    std::tm utc{};
    char date[16];
    if (!gmtime_r(&seconds, &utc) || !std::strftime(date, sizeof date, "%Y-%m-%d", &utc))
      throw std::runtime_error("Invalid clock");
    const long long midnight = now - now % (24 * hour);
    const auto nightly = midnight + hour + 47 * 60000;
    const auto weekly = midnight + 7 * hour + 17 * 60000;
    if (recent(nightly)) batch("nightly", [&] { return scheduled_jobs(date, nightly, false); });
    if (utc.tm_wday == 1 && recent(weekly)) batch("weekly", [&] { return scheduled_jobs(date, weekly, true); });
    batch("manual", [&] { return manual(); });
    if (failed) throw std::runtime_error("Trigger failures: " + std::to_string(failed));
    return {{"eligible", eligible}};
  }
};
}  // namespace ci::dispatcher

namespace ci {
inline json dispatch() {
  const auto table = env("LEDGER");
  const auto since = dispatcher::parse_time(env("SINCE"));
  if (table.empty() || !since) throw std::runtime_error("Missing trigger configuration");
  return dispatcher::Poller{table, now_ms(), *since, github, aws, log}.poll();
}
}  // namespace ci
