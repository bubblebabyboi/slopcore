#pragma once
// Public HTML and badges. Only named fields of a verified report are visible.
#include <nlohmann/json.hpp>
#include <cmath>
#include <map>
#include <regex>
#include <sstream>
#include <string>

namespace ci::render {
using json = nlohmann::json;
using std::string;
inline const string repo = "https://github.com/bubblebabyboi/slopcore";
struct Section { string id, label, heading; };
inline const Section sections[] = {
    {"rtl", "RTL", "RTL regression"}, {"core", "Core", "Core regression"},
    {"isa", "riscv-tests", "RISC-V ISA tests"}, {"act", "ACT", "Architecture tests (ACT)"},
    {"f2", "F2 release", "AWS F2 release"}, {"license", "Project licence", "Project licence"}};
inline const std::map<string, string> colours = {
    {"passing", "#087459"}, {"failing", "#b12943"}, {"running", "#3159bc"}, {"unknown", "#586477"}};

inline string field(const json& obj, const string& name, const string& fallback = "") {
  auto it = obj.find(name);
  return it != obj.end() && it->is_string() && *it != "" ? it->get<string>() : fallback;
}
inline string state(const json& b) {
  string s = field(b, "state");
  return colours.count(s) ? s : "unknown";
}
inline string value(const json& b) {
  string s = state(b);
  return s == "unknown" ? s : field(b, "value", s);
}
inline string esc(const string& text) {
  string out;
  for (size_t i = 0; i < text.size(); ++i) {
    unsigned char c = text[i];
    // JSON is UTF-8. XML excludes U+FFFE and U+FFFF even in valid UTF-8.
    if (c == 0xef && (text.compare(i, 3, "\xef\xbf\xbe") == 0 || text.compare(i, 3, "\xef\xbf\xbf") == 0)) {
      i += 2;
      continue;
    }
    switch (c) {
      case '&': out += "&amp;"; break;
      case '<': out += "&lt;"; break;
      case '>': out += "&gt;"; break;
      case '"': out += "&quot;"; break;
      case '\'': out += "&#39;"; break;
      default: if (c >= 32 || c == '\t' || c == '\n' || c == '\r') out += c;
    }
  }
  return out;
}

// Approximate 11px Verdana advances. SVG textLength keeps both sides centred.
inline int width(const string& s) {
  double n = 0;
  for (size_t i = 0; i < s.size(); ++i) {
    unsigned char c = s[i];
    if ((c & 0xc0) == 0x80) continue;
    if (string(" ilI.,'").find(c) != string::npos || s.compare(i, 2, "·") == 0) n += 3.8;
    else if (string("MWmw@").find(c) != string::npos) n += 10;
    else if (c >= 'A' && c <= 'Z') n += 7.8;
    else if (string("frt()").find(c) != string::npos) n += 4.8;
    else n += 7;
  }
  return static_cast<int>(std::ceil(n)) + 14;
}

inline string svg(const json& b) {
  string label = field(b, "label");
  if (label.empty()) {
    label = "Slopcore";
    for (const auto& section : sections)
      if (section.id == field(b, "id")) label = section.label;
  }
  const string result = value(b), status = state(b);
  const int left = width(label), right = width(result), total = left + right;
  string title = esc(label + " · " + result + (result.find(status) == string::npos ? " · " + status : ""));
  std::ostringstream out;
  out << R"(<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label=")" << title
      << "\" width=\"" << total << "\" height=\"20\" viewBox=\"0 0 " << total << " 20\">\n"
      << "<title>" << title << "</title>\n"
      << "<path fill=\"#29344a\" d=\"M3 0H" << left << "V20H3Q0 20 0 17V3Q0 0 3 0Z\"/>\n"
      << "<path fill=\"" << colours.at(status) << "\" d=\"M" << left << " 0H" << total - 3
      << "q3 0 3 3v14q0 3-3 3H" << left << "Z\"/>\n"
      << R"(<g fill="white" font-family="Verdana,DejaVu Sans,sans-serif" font-size="11" text-anchor="middle">)";
  auto text = [&](double x, int w, const string& s) {
    out << "<text x=\"" << x << "\" y=\"14\" textLength=\"" << w - 14
        << "\" lengthAdjust=\"spacingAndGlyphs\">" << esc(s) << "</text>";
  };
  text(left / 2.0, left, label);
  text(left + right / 2.0, right, result);
  return out.str() + "</g></svg>";
}

inline string job(const json& j) {
  static const std::map<string, string> names = {
  {"rtl", "RTL and host tools"}, {"vector", "Vector core"}, {"scalar", "Out-of-order core"}, {"unit", "Unit tests"},
  {"reference", "Reference core"}, {"sdk", "SDK examples"}, {"crypto", "Crypto library"}, {"soc", "FPGA system"},
  {"directed", "Directed tests"}, {"act", "ACT smoke"}, {"act-scalar", "Scalar instructions"},
  {"act-vector-int-a", "Vector integers A"}, {"act-vector-int-b", "Vector integers B"},
  {"act-vector-fp", "Vector floating point"}, {"act-vector-mem-a", "Vector memory A"},
  {"act-vector-mem-b", "Vector memory B"}, {"linux-default", "Linux on the out-of-order core"},
  {"linux-inorder", "Linux on the reference core"}, {"linux-fpga", "Linux on the FPGA reference core"},
  {"linux-ooo-fpga", "Linux on the FPGA out-of-order core"}, {"spike-inorder", "Spike · reference core"},
  {"spike-ooo", "Spike · out-of-order core"}, {"spike-fpga", "Spike · FPGA settings"},
  {"clean", "Clean install"}, {"formal", "Formal proofs"}, {"debian", "Debian in QEMU"},
  {"compliance", "ACT on Sail"}, {"evidence", "Published evidence"},
  };
  string lane = field(j, "name");
  const bool vector = lane.size() >= 3 && lane.substr(lane.size() - 3) == "-v1";
  if (vector) lane.resize(lane.size() - 3);
  const string title = names.count(lane) ? names.at(lane) : "Other job";
  std::ostringstream duration;
  if (j.contains("minutes") && j.at("minutes").is_number() && j.at("minutes") >= 0)
    duration << std::round(j.at("minutes").get<double>() * 10) / 10 << " min";
  else duration << "—";
  return "<li><span>" + title + (vector ? " · vectors on" : "") + "</span>\n    <span class=\"" +
         state(j) + "\">" + state(j) + "</span><span>" + duration.str() + "</span></li>";
}

inline string stamp(const string& iso) {
  static const std::regex format(R"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{3})?Z)");
  if (!std::regex_match(iso, format)) return "";
  return "<time datetime=\"" + iso + "\">" + iso.substr(0, 10) + " · " + iso.substr(11, 5) + " UTC</time>";
}

// No signed links, raw build logs or off-site destinations.
inline string evidence(const json& link) {
  const string title = field(link, "title"), url = field(link, "url");
  if (title.empty() || url.rfind(repo + "/", 0) != 0 || url.size() > 2048) return "";
  static const std::regex allowed(R"((blob|tree|commit|releases/tag)/[\w./-]+(#[\w.-]+)?)");
  string path = url.substr(repo.size() + 1);
  if (!path.empty() && path.back() == '/') path.pop_back();
  if (!std::regex_match(path, allowed)) return "";
  std::istringstream parts(path);
  for (string part; std::getline(parts, part, '/');)
    if (part.empty() || part == "." || part == "..") return "";
  return "<a href=\"" + esc(url) + "\">" + esc(title) + " ↗</a>";
}

inline string section(const Section& spec, const json& b) {
  const string sha = field(b, "sha"), status = state(b), note = field(b, "note");
  string commit, refs, list;
  if (sha.size() == 40 && sha.find_first_not_of("0123456789abcdefABCDEF") == string::npos)
    commit = "<a href=\"" + repo + "/commit/" + sha + "\"><code>" + sha.substr(0, 8) + "</code></a>";
  if (b.contains("links"))
    for (const auto& link : b.at("links")) refs += evidence(link);
  size_t n = 0, failed = 0;
  if (b.contains("jobs")) {
    for (const auto& j : b.at("jobs")) {
      ++n;
      failed += state(j) == "failing";
      list += job(j);
    }
  }
  std::ostringstream out;
  out << "<section id=\"" << spec.id << "\">\n    <div class=\"row\"><h2>" << spec.heading
      << "</h2>\n      <span class=\"pill " << status << "\" title=\"" << status << "\"><i></i>"
      << esc(value(b)) << "</span></div>\n    ";
  if (!note.empty()) out << "<p>" << esc(note) << "</p>";
  out << "\n    <div class=\"meta\">" << commit << stamp(field(b, "time")) << "</div>\n    ";
  if (!refs.empty()) out << "<div class=\"links\">" << refs << "</div>";
  out << "\n    ";
  if (n) {
    out << "<details" << (failed ? " open" : "") << "><summary>" << n << (n == 1 ? " job" : " jobs") << "\n      ";
    if (failed) out << "<span class=\"failing\"> · " << failed << " failing</span>";
    out << "</summary>\n      <ul>" << list << "</ul></details>";
  }
  return out.str() + "\n  </section>";
}

inline string html(const json& report) {
  string nav, content;
  for (const auto& spec : sections) {
    json b = json::object();
    for (const auto& item : report.at("badges"))
      if (field(item, "id") == spec.id) { b = item; break; }
    nav += "<a href=\"#" + spec.id + "\"><i class=\"" + state(b) + "\"></i>" +
           esc(field(b, "label", spec.label)) + "</a>";
    content += section(spec, b);
  }
  string updated = stamp(field(report, "updated"));
  return R"(<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Slopcore · Verification status</title><style>
*{box-sizing:border-box}
body{margin:0;background:#f5f7fc;color:#182443;font:15px/1.55 system-ui,sans-serif}
main{max-width:1030px;margin:auto;padding:0 4% 60px}
a{color:#344ac1;text-decoration:none}
a:hover{text-decoration:underline}
a:focus-visible,summary:focus-visible{outline:3px solid #5970de;outline-offset:4px}
.row,header,nav a{display:flex;align-items:center;justify-content:space-between;gap:12px}
header{border-bottom:1px solid #dbe1ed;padding:20px 0;font-size:14px}
strong{font-size:21px;letter-spacing:-.04em;display:flex;align-items:center;gap:10px}
strong:before{content:'S';font:italic 900 23px/33px system-ui;text-align:center;width:33px;border-radius:10px;background:#283bb0;color:#c8fa84}
h1,h2,p{margin:0}
h1{font-size:clamp(27px,4vw,40px);letter-spacing:-.045em;margin:28px 0 2px}
h2{font-size:19px;line-height:1.3;letter-spacing:-.025em}
.grid{display:grid;grid-template-columns:180px minmax(0,1fr);gap:36px;margin-top:28px}
nav{position:sticky;top:24px;align-self:start}
nav a{justify-content:start;font-weight:600;color:#34405c;padding:10px;border-radius:8px}
nav a:hover{background:#e8edfb;text-decoration:none}
i{display:inline-block;flex:none;width:8px;height:8px;border-radius:50%;background:currentColor}
.passing{color:#087459}.failing{color:#b12943}.running{color:#3159bc}.unknown{color:#586477}
section{border:1px solid #dae1ee;background:#fff;border-radius:16px;padding:20px 24px;scroll-margin-top:20px;overflow-wrap:anywhere}
section+section{margin-top:16px}
section:target{border-color:#6679dd;box-shadow:0 0 0 3px #e2e8ff}
.row{flex-wrap:wrap}
.pill{display:inline-flex;align-items:center;gap:8px;background:#f1f4f9;font-weight:650;font-size:14px;padding:5px 12px;border-radius:20px}
.passing.pill{background:#e3f7f0}
.failing.pill{background:#ffedf0}
.running.pill{background:#eaf0ff}
p{color:#42516c;margin-top:12px}
.meta,.links{display:flex;gap:8px 18px;align-items:center;flex-wrap:wrap}
.meta:not(:empty),.links{margin-top:14px}
.updated,.meta,li span:last-child{color:#566583;font-size:13px;font-variant-numeric:tabular-nums}
code{background:#f0f2fa;padding:3px 6px;border-radius:5px}
.links,details{font-size:14px}
details{margin-top:16px;border-top:1px solid #e6ebf4}
summary{cursor:pointer;padding-top:14px;font-weight:600}
summary::marker{color:#5364c8}
ul{list-style:none;margin:8px 0 0;padding:0}
li{display:grid;grid-template-columns:1fr auto 70px;gap:10px;padding:8px 0}
li+li{border-top:1px solid #eff2f7}
li span:last-child{text-align:right}
@media(max-width:720px){
.grid{display:block;margin-top:18px}
nav{position:static;display:grid;grid-template-columns:1fr 1fr;margin-bottom:16px;font-size:14px}
nav a{padding:7px 4px;gap:8px}
section{padding:16px}
li{grid-template-columns:1fr auto auto;font-size:13px}
}</style></head>
<body><main>
<header><strong>Slopcore</strong><a href=")" + repo + R"(">GitHub ↗</a></header>
<h1>Verification status</h1><div class="updated">)" + (updated.empty() ? "Update time unknown" : "Updated " + updated) +
    "</div>\n<div class=\"grid\"><nav aria-label=\"Results\">" + nav + "</nav>\n<div>" +
    content + "</div></div></main></body></html>";
}
}  // namespace ci::render
