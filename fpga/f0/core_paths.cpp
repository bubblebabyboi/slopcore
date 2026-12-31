// Group the worst 250 MHz core setup paths for #486. From the checkout:
// c++ -std=c++17 -O2 fpga/f0/core_paths.cpp -o /tmp/core_paths
// tar -xOzf reports.tar.gz reports/original.core_paths.rpt | /tmp/core_paths
// Only the sampled endpoints are counted. Subtracting 250 ps from setup
// slack holds placement, skew, uncertainty and all other path costs fixed.
// Each row describes the lowest-slack endpoint in that pair. Gap is the
// additional slack needed at 3.750 ns, clamped to zero. No hold analysis.
#include <algorithm>
#include <cstdlib>
#include <iostream>
#include <map>
#include <regex>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <tuple>
#include <vector>

namespace {
using std::string;
int line_no;

void require(bool ok, const char *why) {
  if (!ok) throw std::runtime_error(why);
}

// Fold the report's variable column spacing without printing private paths.
string next() {
  for (string line; std::getline(std::cin, line);) {
    ++line_no;
    std::istringstream words(line);
    string result, word;
    while (words >> word) result += (result.empty() ? "" : " ") + word;
    if (!result.empty()) return result;
  }
  return {};
}

std::vector<string> fields(const string &line, const char *pattern) {
  std::smatch m;
  require(std::regex_match(line, m, std::regex(pattern)), "malformed or missing report field");
  return {m.begin(), m.end()};
}

// All parsed times have exactly three decimal places in ns.
int ps(string value) {
  value.erase(value.size() - 4, 1);
  return std::stoi(value);
}

string unit(const string &pin) {
  const string soc = "WRAPPER/CL/SLOP/u_top/u_soc/";
  const string core = soc + "u_cpu/u_core/";
  static const std::regex name_path(R"([A-Za-z0-9_./\[\]]+)");
  require(std::regex_match(pin, name_path) && pin.back() != '/' &&
          pin.find("//") == string::npos && pin.find("..") == string::npos, "invalid pin name");
  // Both routed samples include one same-clock UART interrupt path.
  if (pin.find(soc + "u_uart/") == 0) return "soc.u_uart";
  require(pin.find(core) == 0, "pin outside the expected core clock domain");
  std::istringstream path(pin.substr(core.size()));
  string name, child;
  std::getline(path, name, '/');
  std::getline(path, child, '/');
  require(!name.empty() && !child.empty(), "incomplete endpoint");
  if (name.find("u_") != 0 && name.find("g_") != 0) return "u_core";
  return child.find("u_") == 0 ? name + "/" + child : name;
}

string endpoint(const string &label) {
  string line = next();
  require(line.find(label) == 0 && line.find(' ', label.size()) == string::npos, "expected endpoint");
  fields(next(), R"(\(rising edge-triggered cell \S+ clocked by raw_clk \{rise@0\.000ns fall@2\.000ns period=4\.000ns\}\))");
  return line.substr(label.size());
}

struct Path {
  int slack, logic, route, levels, fanout;
};

Path read_path(const string &header, string &source, string &dest) {
  auto h = fields(header, R"(Slack \((MET|VIOLATED)\) : (-?[0-9]{1,3}\.[0-9]{3})ns \(required time - arrival time\))");
  const int slack = ps(h[2]);
  require((slack >= 0) == (h[1] == "MET"), "slack sign disagrees with verdict");
  source = endpoint("Source: ");
  dest = endpoint("Destination: ");
  require(next() == "Path Group: raw_clk" && next() == "Path Type: Setup (Max at Slow Process Corner)" &&
          next() == "Requirement: 4.000ns (raw_clk rise@4.000ns - raw_clk rise@0.000ns)",
          "expected single-cycle 250 MHz core setup path");
  auto d = fields(next(), R"(Data Path Delay: (\d{1,3}\.\d{3})ns \(logic (\d{1,3}\.\d{3})ns \(\d+\.\d+%\) route (\d{1,3}\.\d{3})ns \(\d+\.\d+%\)\))");
  const int logic = ps(d[2]), route = ps(d[3]);
  require(std::abs(logic + route - ps(d[1])) <= 1, "delay components disagree");
  const int levels = std::stoi(fields(next(), R"(Logic Levels: (\d{1,3})( \(.+\))?)")[1]);

  // Count only the data nets between the two pins, excluding clock fanout.
  int phase = 0, nets = 0, fanout = 0, net_ps = 0;
  static const std::regex net(R"(net \(fo=([1-9]\d{0,7}), routed\) (\d{1,3}\.\d{3}) .+)");
  for (;;) {
    string line = next();
    require(!line.empty() && line.find("Slack ") != 0 && line[0] != '|', "truncated timing path");
    if (line.find("(clock ") == 0) {
      require((phase == 0 || phase == 3) && line.find("(clock raw_clk rise edge) ") == 0, "unexpected clock leg");
      ++phase;
    } else if (phase == 1 && line == source) {
      ++phase;
    } else if (phase == 2 && line.find("net ") == 0) {
      std::smatch m;
      require(std::regex_match(line, m, net), "expected routed data net");
      fanout = std::max(fanout, std::stoi(m[1]));
      net_ps += ps(m[2]);
      ++nets;
    } else if (phase == 2 && line == dest) {
      ++phase;
    } else if (line.find("required time ") == 0) {
      require(phase == 4 && nets == levels + 1, "incomplete clock or data path");
      // Each printed delay is rounded to 1 ps, including the total.
      require(2 * std::abs(route - net_ps) <= nets + 1, "routed delays disagree");
      int required = ps(fields(line, R"(required time (-?\d{1,3}\.\d{3}))")[1]);
      int arrival = ps(fields(next(), R"(arrival time (-?\d{1,3}\.\d{3}))")[1]);
      fields(next(), "-+");
      int footer = ps(fields(next(), R"(slack (-?\d{1,3}\.\d{3}))")[1]);
      require(footer == slack && std::abs(required + arrival - slack) <= 1, "slack totals disagree");
      return {slack, logic, route, levels, fanout};
    }
  }
}
}  // namespace

int main() try {
  const string clock = "[get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]";
  const string prefix = "| Command : report_timing -from " + clock + " -to " + clock + " -max_paths ";
  bool routed = false;
  int count = 0;
  for (string line = next(); line != "Timing Report"; line = next()) {
    require(!line.empty() && line_no < 40, "missing report header");
    if (line.find("| Command ") == 0) {
      require(!count && line.find(prefix) == 0, "expected core-to-core timing report");
      count = std::stoi(fields(line.substr(prefix.size()),
          R"(([1-9]\d{0,4}) -nworst 1 -delay_type max -path_type full_clock_expanded( -file .+)?)")[1]);
    }
    if (line.find("| Design State ") == 0) {
      require(!routed && line == "| Design State : Routed", "expected routed checkpoint");
      routed = true;
    }
  }
  require(routed && count, "missing report command or state");
  struct Group { string pair; Path worst; int endpoints, shortfall; };
  std::set<string> seen;
  std::map<string, Group> groups;
  for (int i = 0; i < count; ++i) {
    string source, dest;
    const Path path = read_path(next(), source, dest);
    require(seen.insert(dest).second, "duplicate endpoint");
    const string from = unit(source), to = unit(dest);
    require(to != "soc.u_uart", "expected a CPU destination");
    auto &g = groups[from + "," + to];
    if (!g.endpoints || path.slack < g.worst.slack) g.worst = path;
    ++g.endpoints;
    if (path.slack < 250) ++g.shortfall;
  }
  require(next().empty() && std::cin.eof(), "extra data or read error");
  std::vector<Group> rows;
  for (auto &[key, group] : groups) { group.pair = key; rows.push_back(group); }
  std::sort(rows.begin(), rows.end(), [](const Group &a, const Group &b) {
    return std::tie(a.worst.slack, a.pair) < std::tie(b.worst.slack, b.pair);
  });
  std::cout << "# " << count << " sampled endpoints at 4.000 ns. 3.750 ns estimates assume unchanged paths.\n"
            << "from,to,endpoints,worst_setup_ps,logic_ps,route_ps,levels,max_data_fanout,estimated_gap_ps,estimated_short_endpoints\n";
  for (const auto &g : rows) {
    const auto &p = g.worst;
    std::cout << g.pair << ',' << g.endpoints << ',' << p.slack << ',' << p.logic << ',' << p.route << ','
              << p.levels << ',' << p.fanout << ',' << std::max(0, 250 - p.slack) << ',' << g.shortfall << '\n';
  }
} catch (const std::exception &e) {
  std::cerr << "core_paths line " << line_no << ": " << e.what() << '\n';
  return 1;
}
