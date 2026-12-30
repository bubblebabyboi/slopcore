// Run from the repository root. All GitHub and AWS operations use in-memory fixtures.
#include "dispatch.hpp"

#include <cstdlib>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>

namespace {
using ci::json;
using ci::dispatcher::Job;
using ci::dispatcher::Lanes;
using ci::dispatcher::Poller;
using std::string;
constexpr long long now = 1798595220000LL;  // 2026-12-30T01:47:00Z
constexpr long long hour = 3600000;
const string sha = "5b2ac8175b2ac8175b2ac8175b2ac8175b2ac817";
const string night = "night-2026-12-30-";
const json run = {{"id", 101}, {"workflow_id", 469539631}, {"path", ".github/workflows/full-regression.yml"},
                  {"event", "workflow_dispatch"}, {"run_attempt", 1}, {"created_at", "2026-12-30T01:47:00.000Z"},
                  {"head_sha", sha}, {"repository", {{"id", 1416198669}}}, {"head_repository", {{"id", 1416198669}}},
                  {"actor", {{"id", 29047827}}}, {"triggering_actor", {{"id", 29047827}}}, {"conclusion", nullptr}};

#define CHECK(...) do { if (!(__VA_ARGS__)) { std::cerr << __LINE__ << ": " #__VA_ARGS__ "\n"; std::exit(1); } } while (0)

template<class F> void rejects(F call, const string& message) {
  try {
    call();
  } catch (const std::exception& e) {
    CHECK(string(e.what()).find(message) != string::npos);
    return;
  }
  CHECK(false);
}

// Check the wire format, including conditional pins, monotonic indexes and TTLs.
struct Fake {
  std::map<string, json> ledger;
  json runs = json::array(), starts = json::array();
  int reads = 0;
  size_t reject_at = 0;
  bool no_id = false, no_main = false, no_manual = false, no_pin = false, no_index = false;
  string main_sha = sha;
  std::vector<string> tracked;

  json get(const string& path) {
    if (path == "/commits/main") {
      reads++;
      if (no_main) throw std::runtime_error("offline");
      return {{"sha", main_sha}};
    }
    CHECK(path == "/actions/runs?event=workflow_dispatch&actor=bubblebabyboi&per_page=100");
    if (no_manual) throw std::runtime_error("offline");
    return {{"workflow_runs", runs}};
  }

  json call(const string& service, const string& action, const json& data, long long at) {
    if (service == "codebuild") {
      CHECK(action == "StartBuild");
      starts.push_back(data);
      if (starts.size() == reject_at) throw std::runtime_error("busy");
      if (no_id) return json::object();
      return {{"build", {{"id", "build-" + std::to_string(starts.size())}}}};
    }
    CHECK(service == "dynamodb" && data.at("TableName") == "ledger");
    if (action == "GetItem") {
      CHECK(data.at("ConsistentRead") == true);
      const string key = data.at("Key").at("id").at("S");
      if (!ledger.count(key)) return json::object();
      return {{"Item", ledger.at(key)}};
    }
    CHECK(action == "PutItem");
    const auto& item = data.at("Item");
    const string key = item.at("id").at("S");
    CHECK(item.at("expires").at("N") == std::to_string(at / 1000 + 172800));
    if (key.rfind("latest-", 0) == 0) {
      CHECK(data.at("ConditionExpression") == "attribute_not_exists(id) OR started < :at");
      CHECK(data.at("ExpressionAttributeValues").at(":at") == item.at("started"));
      const string prefix = item.at("prefix").at("S");
      CHECK(item.at("sha").at("S") == sha);
      tracked.push_back(prefix + key);
      if (no_index) throw std::runtime_error("index unavailable");
      if (ledger.count(key) && ledger.at(key).at("started").at("N") >= item.at("started").at("N"))
        throw std::runtime_error("ConditionalCheckFailedException");
    } else if (item.contains("sha")) {
      CHECK(data.at("ConditionExpression") == "attribute_not_exists(id)" && !ledger.count(key));
      if (no_pin) throw std::runtime_error("pin unavailable");
    } else {
      CHECK(item.at("build").at("S") == "build-" + std::to_string(starts.size()));
      CHECK(!ledger.count(key));
    }
    ledger[key] = item;
    return json::object();
  }

  Poller worker(long long at = now, long long since = now) {
    return {"ledger", at, since, [this](const auto& path) { return get(path); },
            [this, at](const auto& s, const auto& a, const auto& data) { return call(s, a, data, at); },
            [](const string&) {}};
  }

  void expect(size_t offset, const string& prefix, const Lanes& lanes) const {
    for (const auto& lane : lanes)
      CHECK(starts.at(offset++) == ci::build_request(prefix + lane, lane, sha));
  }
};

const Lanes core = {"vector", "scalar", "unit", "reference", "sdk", "crypto", "soc", "directed", "act",
                    "scalar-v1", "unit-v1", "reference-v1", "sdk-v1", "crypto-v1", "soc-v1", "directed-v1", "act-v1"};

Lanes expected_full() {
  Lanes full{"rtl"};
  full.insert(full.end(), core.begin(), core.end());
  full.insert(full.end(), {"linux-fpga", "linux-fpga-v1", "linux-ooo-fpga", "linux-ooo-fpga-v1",
                           "linux-default", "linux-default-v1", "linux-inorder", "linux-inorder-v1"});
  // Mirror the workflow Plan job using the actual checked-in ACT shards.
  std::ifstream input("sw/act4-core/suites.txt");
  CHECK(input.good());
  Lanes shards;
  for (string line; std::getline(input, line);) {
    string name;
    if (!(std::istringstream(line) >> name) || name[0] == '#') continue;
    if (name.rfind("vector-", 0) != 0) shards.push_back("act-" + name);
    shards.push_back("act-" + name + "-v1");
  }
  full.insert(full.end(), shards.begin(), shards.end());
  CHECK(ci::groups() == json{{"rtl", {"rtl"}}, {"core", core}, {"act", shards}, {"evidence", {"evidence"}}});
  CHECK(full == ci::all());
  return full;
}

void manual(const Lanes& full) {
  auto check = [&](int id, const string& name, const Lanes& expected) {
    Fake f;
    json input = run;
    input["workflow_id"] = id;
    input["path"] = ".github/workflows/" + name + ".yml";
    f.runs = {input};
    auto jobs = f.worker().manual();
    CHECK(jobs.size() == expected.size());
    for (size_t i = 0; i < expected.size(); i++) {
      CHECK(jobs[i].key == "manual-101-" + expected[i] && jobs[i].sha == sha && jobs[i].lane == expected[i]);
    }
  };
  check(469539631, "full-regression", full);
  check(382655838, "regression", {"rtl"});
  check(385010449, "core-regression", core);
  check(385010449, "regression", {});
  check(472392146, "clean-install", {"clean"});
  check(469863819, "formal", {"formal"});
  check(472721152, "debian-qemu", {"debian", "debian-v1"});
  check(472074273, "random-programs", {});
  check(382655836, "compliance", {});

  Fake f;
  const std::vector<json> bad = {
      {{"actor", {{"id", 1}}}}, {{"triggering_actor", {{"id", 1}}}}, {{"triggering_actor", nullptr}},
      {{"repository", {{"id", 2}}}}, {{"head_repository", {{"id", 2}}}}, {{"head_repository", nullptr}},
      {{"workflow_id", 1}}, {{"path", ".github/workflows/other.yml"}}, {{"event", "push"}},
      {{"id", "101"}}, {{"id", 9007199254740992LL}}, {{"run_attempt", 2}}, {{"conclusion", "cancelled"}},
      {{"conclusion", "skipped"}}, {{"created_at", "invalid"}}, {{"head_sha", "main"}},
      {{"head_sha", sha.substr(1)}}, {{"head_sha", sha + "0"}}, {{"head_sha", string(40, 'z')}}};
  for (const auto& patch : bad) {
    auto altered = run;
    altered.update(patch);
    f.runs.push_back(altered);
  }
  CHECK(f.worker().manual().empty());
  f.runs = {run};
  CHECK(f.worker(now + 1, now + 1).manual().empty());
  CHECK(f.worker(now - 1, now - hour).manual().empty());
  CHECK(f.worker(now + hour - 1).manual().size() == full.size());
  CHECK(f.worker(now + hour).manual().empty());
}

void build_requests(const Lanes& nightly) {
  for (const auto& lane : nightly) {
    auto request = ci::build_request(night + lane, lane, sha);
    CHECK(request.at("idempotencyToken") == night + lane && request.at("sourceVersion") == sha);
    string name = lane;
    bool vector = name.size() >= 3 && name.substr(name.size() - 3) == "-v1";
    if (vector) name.resize(name.size() - 3);
    json vars = {{"CI_VECTOR", vector ? "1" : "0"}};
    if (name == "scalar") vars["CI_COMPLETE"] = "1";
    if (name.find("spike-") == 0) vars["CI_DAY"] = "2026-12-30";
    if (name.find("linux-") == 0 || name.find("spike-") == 0) vars["CI_CORE"] = name.substr(6);
    if (name.find("act-") == 0) vars["CI_SHARD"] = name.substr(4);
    CHECK(request.at("projectName") == "slopcore-ci-" + name.substr(0, name.find('-')));
    for (const auto& v : request.at("environmentVariablesOverride")) {
      const string key = v.at("name");
      CHECK(v.at("type") == "PLAINTEXT" && vars.at(key) == v.at("value"));
      vars.erase(key);
    }
    CHECK(vars.empty());
  }
  for (const auto key : {"manual", "night-2026-12-30", "night-202x-12-30-spike-inorder"})
    rejects([&] { ci::build_request(key, "spike-inorder", sha); }, "rotation date");
}

void retries(const Lanes& full) {
  const Job rtl{"manual-101-rtl", "rtl", sha}, vec{"manual-101-vector", "vector", sha};
  Fake f;
  auto worker = f.worker();
  f.reject_at = 2;
  worker.submit(rtl);
  rejects([&] { worker.submit(vec); }, "busy");
  CHECK(f.ledger.size() == 1 && f.ledger.at(rtl.key)["build"]["S"] == "build-1");
  json fresh = run;
  fresh["id"] = 102;
  f.runs = {run, run, fresh};
  for (const auto& job : worker.manual()) worker.submit(job);
  CHECK(f.starts.size() == full.size() * 2 + 1 && f.ledger.at(vec.key)["build"]["S"] == "build-3");
  f.expect(0, "manual-101-", {"rtl", "vector"});
  f.expect(2, "manual-101-", Lanes(full.begin() + 1, full.end()));
  f.expect(full.size() + 1, "manual-102-", full);

  Fake invalid;
  invalid.no_id = true;
  rejects([&] { invalid.worker().submit({"id", "rtl", "main"}); }, "Invalid build request");
  rejects([&] { invalid.worker().submit({"id", "other", sha}); }, "Invalid build request");
  rejects([&] { invalid.worker().submit(rtl); }, "No build ID");
  CHECK(invalid.starts.size() == 1 && invalid.ledger.empty());
}

void windows(const Lanes& nightly) {
  using ci::dispatcher::parse_time;
  CHECK(parse_time("2026-12-30T01:47:00Z") == now);
  CHECK(parse_time("2026-12-30T01:47:00.719Z") == now + 719);
  CHECK(!parse_time("2026-12-32T01:47:00Z"));
  CHECK(!parse_time("2026-12-30T01:47:00.72xZ"));
  Fake f;
  CHECK(f.worker(now - 1, now - hour).poll().at("eligible") == 0);
  CHECK(f.worker(now + hour).poll().at("eligible") == 0);
  CHECK(f.worker(now + 2, now + 1).poll().at("eligible") == 0);
  CHECK(f.starts.empty() && f.reads == 0);
  for (const auto at : {now, now + hour - 1})
    CHECK(f.worker(at).poll().at("eligible") == nightly.size());
  CHECK(f.starts.size() == nightly.size() && f.reads == 1);
  f.expect(0, night, nightly);
  f.worker(now + 24 * hour).poll();
  CHECK(f.starts.size() == 2 * nightly.size() && f.reads == 2);
  f.expect(nightly.size(), "night-2026-12-31-", nightly);

  Fake weekly;
  constexpr long long monday = 1799047020000LL;  // 2027-01-04T07:17Z
  for (auto offset : {-1LL, hour, 24 * hour}) weekly.worker(monday + offset).poll();
  weekly.worker(monday, monday + 1).poll();
  CHECK(weekly.starts.empty());
  for (auto at : {monday, monday + 180000}) weekly.worker(at).poll();
  CHECK(weekly.starts.size() == 1 && weekly.reads == 1 && weekly.tracked.empty());
  weekly.expect(0, "week-2027-01-04-", {"compliance"});
}

void failures(const Lanes& full, const Lanes& nightly) {
  auto fail = [](Fake& f) { rejects([&] { f.worker().poll(); }, "Trigger failures: 1"); };
  Fake retry;
  retry.reject_at = 2;
  fail(retry);
  CHECK(retry.starts.size() == nightly.size());
  retry.expect(0, night, nightly);
  retry.main_sha = string(40, 'a');
  retry.worker(now + 180000).poll();
  CHECK(retry.reads == 1 && retry.starts.size() == nightly.size() + 1);
  retry.expect(nightly.size(), night, {"vector"});

  Fake no_main;
  no_main.no_main = true;
  no_main.runs = {run};
  fail(no_main);
  CHECK(no_main.starts.size() == full.size());
  no_main.expect(0, "manual-101-", full);
  Fake no_manual;
  no_manual.no_manual = true;
  fail(no_manual);
  CHECK(no_manual.starts.size() == nightly.size());
  no_manual.expect(0, night, nightly);

  Fake unpinned;
  unpinned.no_pin = true;
  fail(unpinned);
  unpinned.no_pin = false;
  unpinned.main_sha = "main";
  fail(unpinned);
  CHECK(unpinned.starts.empty() && unpinned.ledger.empty());
  Fake no_index;
  no_index.no_index = true;
  no_index.worker().poll();
  CHECK(no_index.starts.size() == nightly.size());
}

void badges() {
  Fake f;
  json trusted = run;
  trusted["head_branch"] = "main";
  trusted["created_at"] = "2026-12-30T01:47:00.001Z";
  json feature = trusted, other = trusted;
  feature["id"] = 102;
  feature["head_branch"] = "feature";
  other["id"] = 103;
  other["actor"]["id"] = 1;
  f.runs = {trusted, feature, other};
  f.worker(now + 1).poll();
  CHECK(f.tracked == Lanes{night + "latest-rtl", night + "latest-core", night + "latest-act",
                           night + "latest-evidence", "manual-101-latest-rtl", "manual-101-latest-core",
                           "manual-101-latest-act"});
  // Reprocessing the older nightly must not overwrite any newer main run.
  f.runs = json::array();
  f.worker(now + 2).poll();
  CHECK(f.ledger.at("latest-evidence").at("started").at("N") == std::to_string(now));
  for (const auto key : {"latest-rtl", "latest-core", "latest-act"}) {
    CHECK(f.ledger.at(key).at("started").at("N") == std::to_string(now + 1));
    CHECK(f.ledger.at(key).at("prefix").at("S") == "manual-101-");
  }
}
}  // namespace

int main() {
  const Lanes full = expected_full();
  Lanes nightly = full;
  nightly.insert(nightly.end(), {"clean", "formal", "spike-inorder", "spike-inorder-v1", "spike-ooo",
                                 "spike-ooo-v1", "spike-fpga", "spike-fpga-v1", "evidence"});
  manual(full);
  build_requests(nightly);
  retries(full);
  windows(nightly);
  failures(full, nightly);
  badges();
  std::cout << "Dispatch passed (" << full.size() << " full, " << nightly.size() << " nightly)\n";
}
