// Group the worst core setup paths for #486. From the checkout:
// c++ -std=c++17 -O2 fpga/f0/core_paths.cpp -o /tmp/core_paths
// tar -xOzf reports.tar.gz reports/original.core_paths.rpt | /tmp/core_paths
// /tmp/core_paths --period-ns 3.750 < route.core_paths.rpt
// Only the sampled endpoints are counted. Subtracting 250 ps from setup
// slack at 4.000 ns holds placement, skew and all other path costs fixed.
// At 3.750 ns use the reported slack directly.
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
  const string top = "WRAPPER/CL/SLOP/u_top/";
  const string soc = top + "u_soc/";
  const string core = soc + "u_cpu/u_core/";
  static const std::regex name_path(R"([A-Za-z0-9_./\[\]]+)");
  require(std::regex_match(pin, name_path) && pin.back() != '/' &&
          pin.find("//") == string::npos && pin.find("..") == string::npos, "invalid pin name");
  // The cache switch is in the wrapper, outside u_top, on the same clock.
  if (pin == "WRAPPER/CL/SLOP/u_regs/cache_en_q_reg/C") return "u_regs.cache_en";
  if (pin == "WRAPPER/CL/SLOP/u_regs/l2_en_q_reg/C") return "u_regs.l2_en";
  // The 64-bit nanosecond counter in slop_fpga_top feeds the RTC alarm.
  static const std::regex rtc_tick(R"(rtc_ns_q_reg\[([0-9]|[1-5][0-9]|6[0-3])\]/C)");
  if (pin.find(top) == 0 && std::regex_match(pin.substr(top.size()), rtc_tick))
    return "rtc_ns";
  // One mismatch bit per byte on the F2 memory engine's 512-bit bus.
  static const std::regex bad_byte(R"(u_eng/bad_byte_q_reg\[([0-9]|[1-5][0-9]|6[0-3])\]/C)");
  static const std::regex mismatch(R"(u_eng/mism_q_reg\[([0-9]|[12][0-9]|3[01])\]/D)");
  if (pin.find(top + "u_eng/") == 0) {
    const string relative = pin.substr(top.size());
    if (std::regex_match(relative, bad_byte)) return "u_eng.bad_byte";
    if (std::regex_match(relative, mismatch)) return "u_eng.mism";
  }
  // The CPU's four outstanding read slots are beside u_core.
  static const std::regex open_slot(R"(u_cpu/u_arb/open_q_reg\[[0-3]\]/D)");
  if (pin.find(soc) == 0 && std::regex_match(pin.substr(soc.size()), open_slot))
    return "u_arb.open";
  // These peripherals and memories also appear in raw_clk reports.
  // Limit the exceptions to named paths with a cell and a pin.
  static const std::map<string, string> blocks = {
      {top + "u_bridge/", "u_bridge"}, {top + "g_l2.u_l2/", "g_l2.u_l2"},
      {soc + "u_uart/", "soc.u_uart"}, {soc + "u_plic/", "soc.u_plic"},
      {soc + "u_fabric/", "soc.u_fabric"}, {soc + "u_clint/", "soc.u_clint"},
      {soc + "u_rtc/", "soc.u_rtc"},
      {soc + "u_cpu/u_icache/", "u_icache"}};
  for (const auto &[prefix, name] : blocks) {
    if (pin.find(prefix) != 0) continue;
    require(pin.find('/', prefix.size()) != string::npos, "incomplete endpoint");
    return name;
  }
  require(pin.find(core) == 0, "pin outside the expected core clock domain");
  std::istringstream path(pin.substr(core.size()));
  string name, child;
  std::getline(path, name, '/');
  std::getline(path, child, '/');
  require(!name.empty() && !child.empty(), "incomplete endpoint");
  if (name.find("u_") != 0 && name.find("g_") != 0) return "u_core";
  return child.find("u_") == 0 ? name + "/" + child : name;
}

string endpoint(const string &label, const string &period) {
  string line = next();
  require(line.find(label) == 0 && line.find(' ', label.size()) == string::npos, "expected endpoint");
  auto wave = fields(next(), R"(\(rising edge-triggered cell \S+ clocked by raw_clk \{rise@0\.000ns fall@(\d\.\d{3})ns period=(\d\.\d{3})ns\}\))");
  require(wave[2] == period && 2 * ps(wave[1]) == ps(period), "unexpected core clock waveform");
  return line.substr(label.size());
}

struct Path {
  int slack, logic, route, levels, fanout;
};

Path read_path(const string &header, string &source, string &dest, const string &period) {
  auto h = fields(header, R"(Slack \((MET|VIOLATED)\) : (-?[0-9]{1,3}\.[0-9]{3})ns \(required time - arrival time\))");
  const int slack = ps(h[2]);
  require((slack >= 0) == (h[1] == "MET"), "slack sign disagrees with verdict");
  source = endpoint("Source: ", period);
  dest = endpoint("Destination: ", period);
  require(next() == "Path Group: raw_clk" && next() == "Path Type: Setup (Max at Slow Process Corner)" &&
          next() == "Requirement: " + period + "ns (raw_clk rise@" + period + "ns - raw_clk rise@0.000ns)",
          "expected a single-cycle setup path at the selected period");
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
      const string edge = "(clock raw_clk rise edge) ";
      require((phase == 0 || phase == 3) && line.find(edge) == 0, "unexpected clock leg");
      auto times = fields(line.substr(edge.size()), R"((\d\.\d{3})( (\d\.\d{3}) r)?)");
      require(times[1] == (phase == 0 ? "0.000" : period) && (times[3].empty() || times[3] == times[1]),
              "clock edge disagrees with requirement");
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

int main(int argc, char **argv) try {
  require(argc == 1 || (argc == 3 && string(argv[1]) == "--period-ns" &&
                         (string(argv[2]) == "4.000" || string(argv[2]) == "3.750")),
          "usage: core_paths [--period-ns 4.000|3.750]");
  const string period = argc == 1 ? "4.000" : argv[2];
  const int adjustment = ps(period) - 3750;
  const string clock = "[get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *CORE_MMCM*u_bufg*/O}]]";
  const string prefix = "| Command : report_timing -from " + clock + " -to " + clock + " -max_paths ";
  bool routed = false;
  int count = 0;
  for (string line = next(); line != "Timing Report"; line = next()) {
    require(!line.empty() && line_no < 40, "missing report header");
    if (line.find("| Command ") == 0) {
      require(!count && line.find(prefix) == 0, "expected core-to-core timing report");
      count = std::stoi(fields(line.substr(prefix.size()),
          R"(([1-9]\d{0,4}) -nworst 1 -delay_type max( -path_type full(_clock_expanded)?)?( -file .+)?)")[1]);
    }
    if (line.find("| Design State ") == 0) {
      // The released carry-chain passes ran phys_opt_design after route.
      require(!routed && (line == "| Design State : Routed" || line == "| Design State : Physopt postRoute"),
              "expected routed checkpoint");
      routed = true;
    }
  }
  require(routed && count, "missing report command or state");
  struct Group { string pair; Path worst; int endpoints, shortfall; };
  std::set<string> seen;
  std::map<string, Group> groups;
  for (int i = 0; i < count; ++i) {
    string source, dest;
    const Path path = read_path(next(), source, dest, period);
    require(seen.insert(dest).second, "duplicate endpoint");
    const string from = unit(source), to = unit(dest);
    require(from != "u_eng.mism" && to != "u_eng.bad_byte" &&
            ((from == "u_eng.bad_byte") == (to == "u_eng.mism")),
            "unexpected memory engine path");
    require(to != "u_regs.cache_en" && (from != "u_regs.cache_en" || to == "u_fetch"),
            "unexpected cache enable path");
    require(to != "u_regs.l2_en" && (from != "u_regs.l2_en" || to == "g_l2.u_l2"),
            "unexpected L2 enable path");
    require(from != "u_arb.open" && (to != "u_arb.open" || from == "u_dcache"),
            "unexpected arbiter slot path");
    // The fabric reaches UART receive enables and RTC offset registers.
    // The top-level counter is a separate source for the RTC interrupt.
    require(to != "soc.u_uart" || from == "soc.u_fabric", "unexpected UART destination");
    const bool alarm = from == "rtc_ns" &&
                       dest == "WRAPPER/CL/SLOP/u_top/u_soc/u_rtc/irq_pend_q_reg/D";
    require(to != "rtc_ns" && (from != "rtc_ns" || alarm), "unexpected RTC counter path");
    require(from != "soc.u_rtc" && (to != "soc.u_rtc" || from == "soc.u_fabric" || alarm),
            "unexpected RTC path");
    auto &g = groups[from + "," + to];
    if (!g.endpoints || path.slack < g.worst.slack) g.worst = path;
    ++g.endpoints;
    if (path.slack < adjustment) ++g.shortfall;
  }
  require(next().empty() && std::cin.eof(), "extra data or read error");
  std::vector<Group> rows;
  for (auto &[key, group] : groups) { group.pair = key; rows.push_back(group); }
  std::sort(rows.begin(), rows.end(), [](const Group &a, const Group &b) {
    return std::tie(a.worst.slack, a.pair) < std::tie(b.worst.slack, b.pair);
  });
  std::cout << "# " << count << " sampled endpoints at " << period << " ns. "
            << (adjustment ? "3.750 ns estimates assume unchanged paths." : "Using routed setup slack.") << '\n'
            << "from,to,endpoints,worst_setup_ps,logic_ps,route_ps,levels,max_data_fanout,"
            << (adjustment ? "estimated_gap_ps,estimated_short_endpoints" : "gap_ps,short_endpoints") << '\n';
  for (const auto &g : rows) {
    const auto &p = g.worst;
    std::cout << g.pair << ',' << g.endpoints << ',' << p.slack << ',' << p.logic << ',' << p.route << ','
              << p.levels << ',' << p.fanout << ',' << std::max(0, adjustment - p.slack) << ',' << g.shortfall << '\n';
  }
} catch (const std::exception &e) {
  std::cerr << "core_paths line " << line_no << ": " << e.what() << '\n';
  return 1;
}
