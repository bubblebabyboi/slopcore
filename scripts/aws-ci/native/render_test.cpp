#include "render.hpp"
#include <iostream>
#include <set>
#include <stdexcept>
#include <vector>

using ci::render::json;
using ci::render::svg;
using ci::render::html;
using std::string;

static void require(bool ok) {
  if (!ok) throw std::runtime_error("Unexpected status page or badge");
}

static size_t count(const string& s, const string& part) {
  size_t n = 0;
  for (auto p = s.find(part); p != string::npos; p = s.find(part, p + part.size())) ++n;
  return n;
}

static void check_image(const json& b) {
  auto image = svg(b);
  for (const auto key : {"label", "value"})
    require(count(image, ">" + b.at(key).get<string>() + "</text>") == 1);
  const std::regex length("textLength=\"([0-9]+)\"");
  std::vector<int> widths;
  for (std::sregex_iterator it(image.begin(), image.end(), length), end; it != end; ++it)
    widths.push_back(std::stoi((*it)[1]));
  std::smatch m;
  require(widths.size() == 2 && std::regex_search(image, m, std::regex("width=\"([0-9]+)\"")));
  require(std::stoi(m[1]) == widths[0] + widths[1] + 28);
  require(count(image, "role=\"img\" aria-label=\"") == 1);
  require(!std::regex_search(image, std::regex("<script|<image|href=|url\\(", std::regex::icase)));
}

int main() {
  const string repo = "https://github.com/bubblebabyboi/slopcore";
  const string url = repo + "/blob/main/docs/evidence/README.md#results";
  const string updated = "2026-12-30T18:15:01.100Z";
  const string sha = "5b2ac8175b2ac8175b2ac8175b2ac8175b2ac817";
  json samples = json::array();
  const string values[] = {"passing", "running 11/17", "123/123", "2720/2729 · 9 waived", "Debian 23/23", "GPLv3"};
  for (const auto& spec : ci::render::sections) {
    json b = {{"id", spec.id}, {"label", spec.label}, {"value", values[samples.size()]},
              {"state", spec.id == "core" ? "running" : "passing"}, {"sha", sha}, {"time", updated}};
    check_image(b);
    b["links"] = {{{"title", "Release log"}, {"url", url}}};
    b["jobs"] = {{{"name", "act-vector-int-a-v1"}, {"state", "passing"}, {"minutes", 42.37}}};
    samples.push_back(b);
  }
  std::set<string> fills;
  for (auto state : {"passing", "failing", "running", "unknown"}) {
    auto image = svg({{"id", "rtl"}, {"state", state}});
    std::smatch m;
    require(std::regex_search(image, m, std::regex("<path fill=\"[^\"]+\"[^>]+>\\s*<path fill=\"([^\"]+)\"")));
    fills.insert(m[1]);
  }
  require(fills.size() == 4);

  samples[0]["jobs"].push_back({{"name", "formal"}, {"state", "failing"}, {"minutes", nullptr}});
  auto page = html({{"updated", updated}, {"badges", samples}});
  for (const auto id : {"rtl", "core", "isa", "act", "f2", "license"}) {
    require(count(page, string("href=\"#") + id + "\"") == 1);
    require(count(page, string("id=\"") + id + "\"") == 1);
  }
  require(count(page, "<details") == 6 && count(page, "<details open>") == 1);
  require(count(page, repo + "/commit/" + sha) == 6 && count(page, url) == 6);
  for (auto phrase : {"30 · 18:15 UTC", "Vector integers A · vectors on", "42.4 min", "1 failing"})
    require(count(page, phrase));
  require(!std::regex_search(page, std::regex("<script|<img|<link |@import|url\\(", std::regex::icase)));

  // Missing and invalid states cannot imply a successful run.
  for (const auto& state : {json(nullptr), json("unknown"), json("__proto__")}) {
    json b = {{"id", "rtl"}, {"value", "passing"}, {"state", state}, {"time", nullptr}, {"sha", nullptr}};
    require(count(svg(b), ">unknown</text>") == 1);
    auto unknown = html({{"updated", updated}, {"badges", json::array({b})}});
    require(count(unknown, "class=\"pill unknown\"") == 6);
    for (auto part : {"class=\"pill passing\"", "/commit/", "Invalid Date"}) require(!count(unknown, part));
  }

  // Neither markup nor private log fields may leak into the public page.
  const string bad = string(1, '\0') + "\xef\xbf\xbe\xef\xbf\xbf<&\"'><script>alert(1)</script>";
  json b = {{"id", "rtl"}, {"state", "passing"}, {"label", bad}, {"value", bad}, {"note", bad}, {"sha", bad}, {"time", bad}};
  b["jobs"] = {{{"name", "rtl"}, {"state", bad}, {"minutes", bad}, {"buildId", "private-id"}, {"log", "secret-log"}}};
  b["links"] = {{{"title", bad}, {"url", repo + "/tree/main/docs/evidence/"}}};
  for (const auto& link : {string("javascript:alert(1)"), repo + "-fork/blob/main/test", repo + "/blob/../../../elsewhere",
                           repo + "/blob/main/file?token=private-id", repo + "/tree/main/%2e%2e", repo + "/actions/runs/1",
                           repo + "/blob/main/" + bad})
    b["links"].push_back({{"title", "blocked"}, {"url", link}});
  for (const auto& text : {svg(b), html({{"updated", bad}, {"badges", json::array({b})}})}) {
    require(count(text, "&lt;&amp;&quot;&#39;&gt;&lt;script&gt;"));
    require(text.find('\0') == string::npos);
    for (auto part : {"<script>", "blocked", "private-id", "secret-log", "\xef\xbf\xbe", "\xef\xbf\xbf"})
      require(!count(text, part));
  }
  std::cout << "CI status page and badge checks passed\n";
}
