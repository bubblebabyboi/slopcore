#pragma once

// The private controller owns the plan, receipts and verdict. The reporter
// cannot choose tests or decide whether they passed.
#include "native.hpp"
#include "pr_plan.hpp"
#include "receipts.hpp"

#include <functional>
#include <set>

namespace ci::pull {
using std::string;
using std::runtime_error;

inline bool sha(const json& s) {
  return s.is_string() && dispatcher::valid_sha(s.get_ref<const string&>());
}

inline json candidate(const json& p) {
  try {
    const auto& n = p.at("number");
    const auto& head = p.at("head");
    const auto& merge = p.at("merge_commit_sha");
    if (!n.is_number_integer() || n < 1 || n > 9007199254740991LL ||
        p.at("state") != "open" || p.at("draft") != false || p.at("user").at("id") != 29047827 ||
        head.at("repo").at("id") != 1416198669 || p.at("base").at("repo").at("id") != 1416198669 ||
        !sha(head.at("sha")) || !sha(merge) || !p.at("labels").is_array()) return nullptr;
    bool full = false;
    for (const auto& label : p.at("labels")) {
      if (!label.at("name").is_string()) return nullptr;
      if (label.at("name") == "full-regression") full = true;
    }
    const string id = "pr-" + n.dump() + "-" + merge.get<string>() + (full ? "-full" : "-short");
    return {{"id", id}, {"number", n}, {"head", head.at("sha")}, {"merge", merge}, {"full", full}};
  } catch (const json::exception&) {
    return nullptr;
  }
}

inline json request(const json& record, size_t index) {
  // The saved plan fixes the ordinal of each lane. Fit even long shard names
  // into a stable token of at most 64 characters, distinct for short and full.
  const string merge = record.at("merge");
  const bool full = record.at("full");
  const string lane = record.at("lanes").at(index);
  const string key = "p" + record.at("number").dump() + "-" + merge + (full ? "f" : "s") + std::to_string(index);
  auto job = build_request(key, lane, merge);
  if (!full && lane == "scalar") {
    auto& vars = job.at("environmentVariablesOverride");
    vars.erase(std::remove_if(vars.begin(), vars.end(), [](const json& v) {
      return v.at("name") == "CI_COMPLETE";
    }), vars.end());
  }
  return job;
}

inline bool inputs_match(const json& b, const json& job) {
  if (b.value("buildComplete", json()) != true ||
      b.value("resolvedSourceVersion", json()) != job.at("sourceVersion")) return false;
  auto expected = job.at("environmentVariablesOverride");
  expected.push_back({{"name", "CI_SUITE"}, {"value", job.at("projectName").get<string>().substr(12)}});
  const auto& env = b.at("environment");
  if (!env.contains("environmentVariables") || !env.at("environmentVariables").is_array()) return false;
  if (job.at("projectName") == "slopcore-ci-act" &&
      std::none_of(expected.begin(), expected.end(), [](const json& x) { return x.at("name") == "CI_SHARD"; })) {
    for (const auto& v : env.at("environmentVariables"))
      if (v.at("name") == "CI_SHARD" && v.at("value") != "" && v.at("value") != "smoke") return false;
  }
  for (const auto& need : expected) {
    int count = 0;
    for (const auto& var : env.at("environmentVariables")) {
      if (var.at("name") != need.at("name")) continue;
      if (var.at("value") != need.at("value")) return false;
      ++count;
    }
    if (count != 1) return false;
  }
  return true;
}

inline json evaluate(const json& record, const json& results) {
  auto error = [](const string& text) -> json { return {{"state", "error"}, {"description", text}}; };
  const auto lanes = record.at("lanes").get<Names>();
  const auto& builds = record.at("builds");
  const string merge = record.at("merge");
  if (!valid_plan(record, false)) return error("Incomplete AWS plan");

  std::set<string> seen;
  size_t passed = 0;
  string failures;
  for (size_t i = 0; i < lanes.size(); ++i) {
    const string& lane = lanes[i];
    if (!builds.contains(lane)) continue;
    const string id = builds.at(lane);
    const auto job = request(record, i);
    const string project = job.at("projectName");
    const auto it = std::find_if(results.begin(), results.end(), [&](const json& b) {
      return b.value("id", "") == id;
    });
    if (it == results.end() || !seen.insert(id).second || it->value("projectName", "") != project ||
        id.rfind(project + ":", 0) != 0 || it->value("sourceVersion", "") != merge ||
        !it->contains("source") || it->at("source").value("type", "") != "GITHUB" ||
        it->at("source").value("location", "") != "https://github.com/bubblebabyboi/slopcore.git" ||
        !it->contains("environment") || it->at("environment").value("privilegedMode", json()) != false)
      return error("Unverified AWS build for " + lane);
    if (it->at("buildStatus") == "IN_PROGRESS") continue;
    if (it->at("buildStatus") != "SUCCEEDED") {
      if (!failures.empty()) failures += ", ";
      failures += lane;
      continue;
    }
    if (!inputs_match(*it, job)) return error("Wrong AWS inputs for " + lane);
    ++passed;
  }
  if (!failures.empty()) return {{"state", "failure"}, {"description", ("Failed on AWS: " + failures).substr(0, 130)}};
  const string count = std::to_string(passed) + "/" + std::to_string(lanes.size());
  return {{"state", passed == lanes.size() ? "success" : "pending"},
          {"description", count + " AWS checks passed on merge " + merge.substr(0, 10) +
                          (record.at("full") == true ? " (full)" : "")}};
}

struct Controller {
  string table;
  std::function<json(const string&)> read;
  std::function<json(const string&, const string&, const json&)> call;
  std::function<long long()> clock_ms;
  std::function<void(const string&)> write_log;

  json discover(const json& input) const {
    const string path = "/pulls/" + input.at("number").dump();
    const auto p = read(path);
    const auto& count = p.at("changed_files");
    if (candidate(p) != input || p.at("mergeable") != true ||
        !count.is_number_integer() || count < 1 || count > 3000) throw runtime_error("Unconfirmed PR");

    // The base in a PR list can be stale. Use the actual merge parents.
    const auto commit = read("/commits/" + input.at("merge").get<string>());
    const auto& parents = commit.at("parents");
    if (commit.at("sha") != input.at("merge") || !parents.is_array() || parents.size() != 2 ||
        !sha(parents.at(0).at("sha")) || parents.at(1).at("sha") != input.at("head"))
      throw runtime_error("Stale merge");

    Names paths;
    std::set<string> files;
    const auto total = count.get<size_t>();
    for (int page = 1; files.size() < total; ++page) {
      const auto rows = read(path + "/files?per_page=100&page=" + std::to_string(page));
      if (!rows.is_array() || rows.size() != std::min<size_t>(100, total - files.size()))
        throw runtime_error("Partial file list");
      for (const auto& row : rows) {
        const string name = row.at("filename");
        if (!files.insert(name).second) throw runtime_error("Duplicate file");
        if (row.contains("previous_filename")) paths.push_back(row.at("previous_filename").get<string>());
        else if (row.value("status", "") == "renamed") throw runtime_error("Missing rename source");
        paths.push_back(name);
      }
    }
    json record = input;
    record["base"] = parents.at(0).at("sha");
    record["lanes"] = plan(paths, input.at("full").get<bool>());
    record["builds"] = json::object();
    const auto latest = read(path);
    if (candidate(latest) != input || latest.at("changed_files") != count || latest.at("mergeable") != true)
      throw runtime_error("Changed PR");
    return record;
  }

  void save(json& record) const {
    const auto now = clock_ms();
    record["updated"] = now;
    const json item = {{"id", {{"S", record.at("id")}}}, {"result", {{"S", record.dump()}}},
                       {"expires", {{"N", std::to_string(now / 1000 + 30 * 86400)}}}};
    call("dynamodb", "PutItem", {{"TableName", table}, {"Item", item}});
  }

  json check(const json& input) const {
    const string id = input.at("id");
    const auto row = call("dynamodb", "GetItem", {{"TableName", table}, {"ConsistentRead", true},
                                                {"Key", {{"id", {{"S", id}}}}}});
    json record;
    if (row.contains("Item")) {
      record = json::parse(row.at("Item").at("result").at("S").get<string>());
    } else {
      record = discover(input);
      save(record);
    }
    for (const auto& [key, val] : input.items())
      if (record.at(key) != val) throw runtime_error("Mismatched record");
    const string state = record.value("state", "");
    if (!valid_plan(record, state == "success")) {
      record["state"] = "error";
      record["description"] = "Incomplete saved AWS plan or receipts";
      save(record);
      return record;
    }
    if (state == "success") return record;
    const auto lanes = record.at("lanes").get<Names>();
    auto& builds = record.at("builds");
    for (size_t i = 0; i < lanes.size(); ++i) {
      if (builds.contains(lanes[i])) continue;
      try {
        const auto started = call("codebuild", "StartBuild", request(record, i));
        const string receipt = started.at("build").at("id");
        if (receipt.empty()) throw runtime_error("Missing receipt");
        builds[lanes[i]] = receipt;
      } catch (const std::exception&) {
        // Capacity can reject one start. Keep it pending for the next poll.
        write_log(id + " start failed for " + lanes[i]);
        continue;
      }
      save(record);
    }
    // A failed job fixes the verdict, but a capacity rejection may still
    // have left other planned jobs to submit on the next poll.
    if (state == "failure") return record;
    json ids = json::array(), results = json::array();
    for (const auto& receipt : builds) ids.push_back(receipt);
    if (!ids.empty()) results = call("codebuild", "BatchGetBuilds", {{"ids", ids}}).at("builds");
    const auto verdict = evaluate(record, results);
    if (state != verdict.at("state") || record.value("description", "") != verdict.at("description")) {
      record.update(verdict);
      save(record);
      write_log(id + " " + verdict.dump());
    }
    return record;
  }

  json run() const {
    if (table.empty()) throw runtime_error("Missing PR table");
    json summary = json::array();
    for (int page = 1; ; ++page) {
      const auto prs = read("/pulls?state=open&per_page=100&page=" + std::to_string(page));
      if (!prs.is_array()) throw runtime_error("Invalid PR list");
      for (const auto& p : prs) {
        const auto input = candidate(p);
        if (input.is_null()) continue;
        try {
          const auto r = check(input);
          summary.push_back(json::array({input.at("number"), r.at("state"), r.at("description")}));
        } catch (const std::exception&) {
          write_log(input.at("id").get<string>() + " unconfirmed");
          summary.push_back(json::array({input.at("number"), "unconfirmed"}));
        }
      }
      if (prs.size() < 100) return summary;
    }
  }
};
} // namespace ci::pull

namespace ci {
inline json pr() {
  return pull::Controller{env("TABLE"), github, aws, now_ms, log}.run();
}
} // namespace ci
