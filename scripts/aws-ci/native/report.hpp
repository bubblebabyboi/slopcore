#pragma once
#include "native.hpp"
#include "receipts.hpp"
#include <algorithm>

// Only this function's role can read the GitHub status credential. Its
// inputs are API metadata and a read-only result, never code from a PR.
namespace ci::reporter {
constexpr int owner = 29047827;
constexpr auto context = "AWS CodeBuild / PR";
constexpr auto target =
    "https://us-east-1.console.aws.amazon.com/codesuite/codebuild/builds?region=us-east-1";
inline bool valid_sha(const std::string& s) {
  return s.size() == 40 && s.find_first_not_of("0123456789abcdef") == std::string::npos;
}
inline bool trusted(const json& p) {
  auto ours = [](const json& r) {
    return r.is_object() && r.at("id") == 1416198669 && r.at("owner").at("id") == owner &&
           r.at("full_name") == "bubblebabyboi/slopcore";
  };
  return p.at("state") == "open" && p.at("draft") == false && p.at("user").at("id") == owner &&
         ours(p.at("head").at("repo")) && ours(p.at("base").at("repo"));
}
inline std::string escaped_ref(const std::string& ref) {
  if (ref.empty() || ref.front() == '/' || ref.back() == '/' || ref.find("..") != std::string::npos ||
      ref.find("//") != std::string::npos || ref.find("/./") != std::string::npos)
    throw std::runtime_error("Invalid branch");
  static constexpr char hex[] = "0123456789ABCDEF";
  std::string out;
  for (unsigned char c : ref) {
    if (std::isalnum(c) || c == '_' || c == '-' || c == '.' || c == '/')
      out += c;
    else {
      out += '%';
      out += hex[c >> 4];
      out += hex[c & 15];
    }
  }
  return out;
}
template <class Api>
json current(int n, Api& api) {
  const auto p = api("/pulls/" + std::to_string(n), nullptr);
  if (!trusted(p) || p.at("number") != n || p.at("merged") != false || p.at("mergeable") != true ||
      !p.at("merge_commit_sha").is_string())
    return nullptr;
  const auto head = p.at("head").at("sha").template get<std::string>();
  const auto merge = p.at("merge_commit_sha").template get<std::string>();
  const auto ref = p.at("base").at("ref").template get<std::string>();
  if (!valid_sha(head) || !valid_sha(merge) || merge == head || !p.at("labels").is_array()) return nullptr;
  bool full = false;
  for (const auto& label : p.at("labels")) full |= label.at("name") == "full-regression";
  const auto r = api("/git/ref/heads/" + escaped_ref(ref), nullptr);
  const auto base = r.at("object").at("sha").template get<std::string>();
  if (r.at("ref") != "refs/heads/" + ref || r.at("object").at("type") != "commit" || !valid_sha(base) ||
      base == merge)
    return nullptr;
  return {{"number", n}, {"base", base}, {"head", head}, {"merge", merge}, {"full", full}};
}
inline json verdict(const json& row, const std::string& key, const json& pr) {
  const json waiting = {{"state", "pending"},
                        {"description", pr.at("full") == true ? "Waiting for full CodeBuild checks"
                                                              : "Waiting for CodeBuild checks"}};
  const json invalid = {{"state", "error"}, {"description", "Invalid AWS verdict for this merge"}};
  if (!row.is_object()) return invalid;
  if (!row.contains("Item")) return waiting;
  try {
    const auto& item = row.at("Item");
    if (item.at("id").at("S") != key) return invalid;
    const auto v = json::parse(item.at("result").at("S").get<std::string>());
    for (const auto& kv : pr.items())
      if (v.at(kv.key()) != kv.value()) return invalid;
    if (!v.contains("state")) return waiting;
    const auto state = v.at("state").get<std::string>();
    if (state == "success" && !valid_plan(v, true)) return invalid;
    const auto text = v.at("description").get<std::string>();
    if ((state != "pending" && state != "success" && state != "failure" && state != "error") ||
        !v.at("updated").is_number_integer() || v.at("updated").get<long long>() <= 0 || text.empty() ||
        text.size() > 140 ||
        std::any_of(text.begin(), text.end(), [](unsigned char c) { return c < 32 || c == 127; }))
      return invalid;
    return {{"state", state}, {"description", text}};
  } catch (const json::exception&) {
    return invalid;
  }
}
template <class Api, class Lookup>
json notify(int n, Api api, Lookup lookup) {
  if (n <= 0) return nullptr;
  const auto pr = current(n, api);
  if (pr.is_null()) return nullptr;
  const auto merge = pr.at("merge").template get<std::string>();
  const auto commit = api("/commits/" + merge, nullptr);
  const auto& parents = commit.at("parents");
  if (commit.at("sha") != merge || parents.size() != 2 || parents.at(0).at("sha") != pr.at("base") ||
      parents.at(1).at("sha") != pr.at("head"))
    return nullptr;
  const auto id = "pr-" + std::to_string(n) + "-" + merge + (pr.at("full") == true ? "-full" : "-short");
  auto data = verdict(lookup(id), id, pr);
  data["context"] = context;
  data["target_url"] = target;
  const auto statuses = api("/commits/" + merge + "/statuses?per_page=100", nullptr);
  for (const auto& s : statuses) {
    if (s.at("context") != context) continue;
    if (s.at("creator").at("id") == owner && s.at("state") == data.at("state") &&
        s.at("description") == data.at("description") && s.at("target_url") == target)
      return nullptr;
    break;
  }
  if (current(n, api) != pr) return nullptr;
  const auto posted = api("/statuses/" + merge, data);
  if (posted.at("creator").at("id") != owner || posted.at("state") != data.at("state") ||
      posted.at("context") != context)
    throw std::runtime_error("Unexpected status");
  return json::array({n, merge.substr(0, 10), data.at("state")});
}
}  // namespace ci::reporter
namespace ci {
inline json report() {
  auto token = aws("secretsmanager", "GetSecretValue", {{"SecretId", env("CREDENTIAL")}})
                   .at("SecretString")
                   .get<std::string>();
  if (token.empty() ||
      !std::all_of(token.begin(), token.end(), [](unsigned char c) { return std::isalnum(c) || c == '_'; }))
    throw std::runtime_error("Invalid status credential");
  auto api = [&token](const std::string& path, const json& body) { return github_api(path, token, body); };
  auto lookup = [](const std::string& id) {
    return aws(
        "dynamodb", "GetItem",
        {{"TableName", "slopcore-ci-pr-results"}, {"Key", {{"id", {{"S", id}}}}}, {"ConsistentRead", true}});
  };
  json results = json::array();
  for (int page = 1;; ++page) {
    const auto prs = api("/pulls?state=open&per_page=100&page=" + std::to_string(page), nullptr);
    for (const auto& p : prs) {
      if (!reporter::trusted(p)) continue;
      auto n = p.at("number").get<int>();
      try {
        auto posted = reporter::notify(n, api, lookup);
        if (!posted.is_null()) {
          log(posted.dump());
          results.push_back(posted);
        }
      } catch (...) {
        log("Could not report PR " + std::to_string(n));
      }
    }
    if (prs.size() < 100) return results;
  }
}
}  // namespace ci
