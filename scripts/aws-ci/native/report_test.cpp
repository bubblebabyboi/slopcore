#include "report.hpp"
#include <cassert>

int main() {
  using namespace ci;
  using namespace ci::reporter;
  const std::string a(40, 'a'), b(40, 'b'), c(40, 'c');
  const json user = {{"id", owner}};
  const json repo = {{"id", 1416198669}, {"owner", user}, {"full_name", "bubblebabyboi/slopcore"}};
  const json original = {{"number", 42},
                         {"state", "open"},
                         {"draft", false},
                         {"merged", false},
                         {"mergeable", true},
                         {"user", user},
                         {"base", {{"repo", repo}, {"ref", "topic/branch"}}},
                         {"head", {{"repo", repo}, {"sha", b}}},
                         {"merge_commit_sha", a},
                         {"labels", json::array()}};
  json pull = original;
  json output = {{"number", 42},
                 {"merge", a},
                 {"head", b},
                 {"base", c},
                 {"full", false},
                 {"state", "success"},
                 {"lanes", {"rtl", "vector"}},
                 {"builds", {{"rtl", "slopcore-ci-rtl:test"}, {"vector", "slopcore-ci-vector:test"}}},
                 {"updated", 1798659400000LL},
                 {"description", "Checks passed"}};
  json history = json::array(), posted = nullptr;
  auto api = [&](const std::string& path, const json& data) -> json {
    if (path == "/pulls/42") return pull;
    if (path == "/git/ref/heads/topic/branch")
      return {{"ref", "refs/heads/topic/branch"}, {"object", {{"type", "commit"}, {"sha", c}}}};
    if (path == "/commits/" + a)
      return {{"sha", a}, {"parents", json::array({json{{"sha", c}}, json{{"sha", b}}})}};
    if (path == "/commits/" + a + "/statuses?per_page=100") return history;
    assert(path == "/statuses/" + a && data.at("context") == context);
    posted = data;
    posted["creator"] = user;
    return posted;
  };
  auto lookup = [&](const std::string& key) -> json {
    return {{"Item", {{"id", {{"S", key}}}, {"result", {{"S", output.dump()}}}}}};
  };
  auto send = [&] {
    posted = nullptr;
    notify(42, api, lookup);
  };
  send();
  assert(posted.at("state") == "success");
  history.push_back(posted);
  send();
  assert(posted.is_null());
  for (auto state : {"pending", "failure", "error"}) {
    output["state"] = state;
    send();
    assert(posted.at("state") == state);
  }
  output["state"] = "success";
  for (const std::string key : {"head", "base", "merge", "number", "full", "updated", "description"}) {
    const auto save = output[key];
    output[key] = nullptr;
    send();
    assert(posted.at("state") == "error");
    output[key] = save;
  }
  pull["draft"] = true;
  send();
  assert(posted.is_null());
  pull = original;
  pull["user"]["id"] = 1;
  send();
  assert(posted.is_null());
  pull = original;
  pull["head"]["repo"]["id"] = 1;
  send();
  assert(posted.is_null());
  pull = original;
  pull["head"]["sha"] = c;
  send();
  assert(posted.is_null());
  pull = original;
  notify(42, api, [&](const std::string& key) {
    pull["head"]["sha"] = c;
    return lookup(key);
  });
  assert(posted.is_null());
  pull = original;
  pull["labels"].push_back({{"name", "full-regression"}});
  notify(42, api, [](const std::string&) { return json::object(); });
  assert(posted.at("state") == "pending");
}
