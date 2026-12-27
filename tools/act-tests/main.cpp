// Chooses the official RISC-V tests (ACT, riscv-arch-test) for our core and
// builds them, in place of their framework (scripts/build_act4_core.sh):
//
//   act-tests ACT CONFIG SUITES                      only name them
//   act-tests ACT CONFIG SUITES OUT GCC SAIL JOBS    build them in OUT
//
//   choose  the first lines of a test name the extensions and parameters it
//           needs, CONFIG/slop-core.yaml says what the core has
//   expect  the test, built with -DSIGNATURE, runs on Sail, the reference
//           model, which writes down every result
//   build   the test again, with these results inside: it checks itself
//
// The choice, the steps and the options of the compiler are those of the
// framework, and so are the ELFs (sw/act4-core/README.md). A line in a test that
// this program does not know is an error: no test may disappear unnoticed.
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

namespace fs = std::filesystem;
using std::string;
using std::vector;

constexpr int kSeconds = 300;  // for one run of the compiler or of Sail

[[noreturn]] void fail(const string& msg) {
  std::fprintf(stderr, "act-tests: %s\n", msg.c_str());
  std::exit(1);
}

string read(const fs::path& path) {
  std::ifstream f(path, std::ios::binary);
  const string text{std::istreambuf_iterator<char>(f), {}};
  if (!f) fail("cannot read " + path.string());
  return text;
}
void write(const fs::path& path, const string& text) {
  std::ofstream f(path, std::ios::binary);
  if (!(f << text) || !f.flush()) fail("cannot write " + path.string());
}
vector<string> lines_of(const string& text) {
  vector<string> out;
  std::istringstream in(text);
  for (string line; std::getline(in, line);) out.push_back(line);
  return out;
}

// Without the spaces around it, and without quotes.
string trim(const string& s) {
  const size_t from = s.find_first_not_of(" \t\r");
  if (from == string::npos) return "";
  string out = s.substr(from, s.find_last_not_of(" \t\r") - from + 1);
  if (out.size() > 1 && (out[0] == '"' || out[0] == '\'') && out.back() == out[0])
    out = out.substr(1, out.size() - 2);
  return out;
}
// "KEY: value". A number comes back in decimal.
std::pair<string, string> key_value(const string& line, const string& where) {
  const size_t colon = line.find(':');
  if (colon == string::npos) fail(where + ": not understood: " + line);
  string value = trim(line.substr(colon + 1));
  char* end;
  const long n = std::strtol(value.c_str(), &end, 0);
  if (!value.empty() && !*end) value = std::to_string(n);
  return {trim(line.substr(0, colon)), value};
}
vector<string> split(const string& list, char at) {
  vector<string> out;
  std::istringstream in(list);
  for (string item; std::getline(in, item, at);)
    if (!trim(item).empty()) out.push_back(trim(item));
  return out;
}
long number(const string& s, const string& where) {
  char* end;
  const long n = std::strtol(s.c_str(), &end, 0);
  if (s.empty() || *end) fail(where + ": not a number: " + s);
  return n;
}

// ---- what the core has -------------------------------------------------
struct Config {
  std::map<string, string> extensions;  // name and version
  std::map<string, string> params;      // as text, a list with its brackets
};

// The part of YAML that slop-core.yaml uses: "key: value" in two levels, a
// list may go on in the next lines.
Config read_config(const fs::path& file) {
  Config c;
  string section, key;
  for (string line : lines_of(read(file))) {
    const size_t comment = line[0] == '#' ? 0 : line.find(" #");
    if (comment != string::npos) line.resize(comment);
    const size_t indent = line.find_first_not_of(' ');
    if (indent == string::npos || line == "---") continue;
    if (indent == 0) {
      section = key_value(line, file.string()).first;
    } else if (section == "implemented_extensions") {
      // - { name: I, version: "= 2.1" }
      char name[32], version[32];
      if (std::sscanf(line.c_str(), " - { name: %31[A-Za-z0-9], version: \"= %31[0-9.]\" }", name, version) != 2)
        fail(file.string() + ": not understood: " + line);
      c.extensions[name] = version;
    } else if (section == "params" && indent == 2) {
      const auto [name, value] = key_value(line, file.string());
      key = name;
      c.params[key] = value;
    } else if (section == "params") {
      c.params[key] += trim(line);
      if (c.params[key][0] != '[') fail(file.string() + ": not understood: " + line);
    }
  }
  if (c.extensions.empty() || c.params.empty()) fail(file.string() + ": no extensions or no params");
  for (const auto& [name, value] : c.params)
    if (value.empty() || (value[0] == '[') != (value.back() == ']')) fail(file.string() + ": no value: " + name);
  return c;
}

// The configuration as macros for the tests (rvtest_config.h).
string macros(const Config& c) {
  const auto name_of = [](const string& s) {
    string out;
    for (const char ch : s) out += std::isalnum(static_cast<unsigned char>(ch)) ? char(std::toupper(ch)) : '_';
    return out;
  };
  string out = "/* Written by tools/act-tests from slop-core.yaml. */\n\n";
  for (const auto& [name, version] : c.extensions) {
    string v = version;
    std::replace(v.begin(), v.end(), '.', 'P');
    out += "#define " + name_of(name) + "_SUPPORTED\n#define " + name_of(name) + v + "_SUPPORTED\n";
  }
  out += "\n";
  for (const auto& [name, value] : c.params) {
    const string define = "#define UDB_" + name;
    if (value[0] == '[') {
      const vector<string> items = split(value.substr(1, value.size() - 2), ',');
      std::set<long> on;  // the places that are true, or the values
      for (size_t i = 0; i < items.size(); i++) {
        if (items[i] == "true") on.insert(long(i));
        else if (items[i] != "false") on.insert(number(items[i], name));
      }
      for (const long n : on) out += define + "_" + std::to_string(n) + "\n";
    } else if (value == "true") {
      out += define + "\n";
    } else if (value.find_first_not_of("0123456789") == string::npos) {
      out += define + " " + value + "\n" + define + "_" + value + "\n";
    } else if (value != "false") {
      out += define + "_" + name_of(value) + "\n";
    }
  }
  return out;
}

// ---- what a test needs -------------------------------------------------
struct Test {
  string name;   // rv64i/I/I-add-00
  string march;  // for the assembler
  bool chosen;
};

// ['I', 'Zca', ['Sm', 'U']]: I and Zca, and Sm or U.
bool has_extensions(const string& list, const Config& c, const string& where) {
  bool all = true, any = false;  // any: of the inner list
  int depth = 0;
  string name;
  for (const char ch : list) {
    if (std::isalnum(static_cast<unsigned char>(ch))) {
      name += ch;
      continue;
    }
    if (ch != '[' && ch != ']' && ch != ',' && ch != ' ' && ch != '\'') fail(where + ": not understood: " + list);
    if (!name.empty()) {
      const bool has = c.extensions.count(name) > 0;
      if (depth == 1) all &= has;
      else any |= has;
      name.clear();
    }
    if (ch == '[' && ++depth == 2) any = false;
    if (ch == ']' && --depth == 1) all &= any;
  }
  if (depth != 0 || list[0] != '[' || !name.empty()) fail(where + ": not understood: " + list);
  return all;
}

bool has_param(const string& name, const string& wanted, const Config& c, const string& where) {
  const auto have = c.params.find(name);
  if (have == c.params.end()) return false;
  if (wanted[0] == '>') return number(have->second, name) > number(wanted.substr(1), where);
  if (!std::isalnum(static_cast<unsigned char>(wanted[0]))) fail(where + ": not understood: " + wanted);
  return have->second == wanted;
}

Test read_test(const fs::path& file, const string& name, const Config& c) {
  const string where = file.string();
  Test t{name, "", true};
  bool inside = false, ended = false, extensions = false, params = false;
  std::ifstream in(file);
  for (string line; std::getline(in, line);) {
    if (line.find("END_TEST_CONFIG") != string::npos) {
      ended = true;
      break;
    }
    if (inside) {
      if (line[0] != '#') fail(where + ": not understood: " + line);
      line.erase(0, 1);
      if (trim(line).empty() || trim(line)[0] == '#') continue;
      const auto [key, value] = key_value(line, where);
      if (params && line.rfind("   ", 0) == 0) {
        t.chosen &= has_param(key, value, c, where);
      } else if (key == "REQUIRED_EXTENSIONS") {
        extensions = true;
        t.chosen &= has_extensions(value, c, where);
      } else if (key == "MARCH") {
        t.march = value;
      } else if (key != "params" || !value.empty()) {
        fail(where + ": not understood: " + line);
      }
      params = key == "params" || (params && line.rfind("   ", 0) == 0);
    }
    if (line.find("START_TEST_CONFIG") != string::npos) inside = true;
  }
  const size_t xlen = t.march.find("${XLEN}");
  if (xlen != string::npos) t.march.replace(xlen, 7, "64");
  if (!ended || !extensions || t.march.empty()) fail(where + ": does not say what it needs");
  return t;
}

vector<Test> choose(const Config& c, const fs::path& config, const std::set<string>& suites) {
  std::set<string> no_elf;
  for (const string& line : lines_of(read(config / "no_elf.txt")))
    if (!line.empty() && line[0] != '#') no_elf.insert(line);
  vector<Test> chosen;
  for (const string& suite : suites) {
    size_t found = 0, before = chosen.size();
    for (const auto& group : fs::directory_iterator("tests")) {
      if (!fs::is_directory(group.path() / suite)) continue;
      for (const auto& entry : fs::directory_iterator(group.path() / suite)) {
        const fs::path& file = entry.path();
        if (file.extension() == ".c") fail(file.string() + ": tests in C are not supported");
        if (file.extension() != ".S") continue;
        found++;
        const Test t = read_test(file, file.lexically_relative("tests").replace_extension().string(), c);
        if (t.chosen && !no_elf.count(file.stem().string())) chosen.push_back(t);
      }
    }
    if (chosen.size() == before)
      fail("suite " + suite + (found ? ": no test for this configuration" : ": no such tests"));
  }
  std::sort(chosen.begin(), chosen.end(), [](const Test& a, const Test& b) { return a.name < b.name; });
  return chosen;
}

// ---- one test ----------------------------------------------------------
struct Tools {
  string config, out, gcc, sail;
  vector<string> devices;  // where Sail has its timer and its interrupts
};

// "clint": { "supported": true, "base": 33554432,
string sail_device(const string& json, const string& name, const string& macro) {
  size_t at = json.find("\"" + name + "\": {");
  if (at != string::npos) at = json.find("\"base\": ", at);
  if (at == string::npos) fail("sail.json: no address of " + name);
  char text[80];
  std::snprintf(text, sizeof text, "-DSAIL_%s_BASE_ADDRESS=0x%lx", macro.c_str(), std::strtoul(&json[at + 8], nullptr, 10));
  return text;
}

// True if the command succeeds. What it prints goes to the end of `log`.
bool run(const vector<string>& command, const string& log) {
  vector<char*> argv;
  for (const string& word : command) argv.push_back(const_cast<char*>(word.c_str()));
  argv.push_back(nullptr);
  const pid_t pid = fork();
  if (pid < 0) fail("cannot start " + command[0]);
  if (pid == 0) {
    const int in = open("/dev/null", O_RDONLY), out = open(log.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (in < 0 || out < 0 || dup2(in, 0) < 0 || dup2(out, 1) < 0 || dup2(out, 2) < 0) _exit(126);
    alarm(kSeconds);
    execvp(argv[0], argv.data());
    _exit(127);
  }
  int status;
  if (waitpid(pid, &status, 0) != pid) fail("lost " + command[0]);
  if (WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM)
    std::ofstream(log, std::ios::app) << "stopped after " << kSeconds << " s\n";
  return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// Sail's results, one number per line, as data for the assembler. The tests
// look for some of them by name: they come after marks with a fixed value.
string expected(const string& signature) {
  string out;
  const vector<string> values = split(signature, '\n');
  for (size_t i = 0; i < values.size(); i++) {
    if (i + 1 == values.size()) out += "sig_end_canary:\n";
    out += ".quad 0x" + values[i] + "\n";
    if (values[i] == "4b8e2d17a6c0f953") out += "final_sig_offset:\n";
    if (values[i] == "7a110ff5c0def00d") out += "final_trap_sig_offset:\n";
    if (values[i] == "d3a91f6c8b47e25d") out += "trap_sigptr:\n";
  }
  return out;
}

// The step that failed, or "".
string build(const Test& t, const Tools& tools) {
  const string base = tools.out + "/build/" + t.name, elf = tools.out + "/elfs/" + t.name + ".elf";
  const string letters = t.march.substr(4, t.march.find('_') - 4);  // of rv64ifd_zicsr
  if (letters.find_first_not_of("imafdcv") != string::npos) fail(t.name + ": unknown -march=" + t.march);
  const string flen = letters.find('d') != string::npos ? "64" : "32";
  const string tests = fs::current_path().string() + "/tests";
  const auto compile = [&](const string& out, const vector<string>& options) {
    vector<string> command = {tools.gcc, "-Wl,--no-warn-rwx-segments", "-I" + tools.config, "-T" + tools.config + "/link.ld",
                              "-O0", "-g", "-mcmodel=medany", "-nostdlib", "-I" + tests + "/env", "-I" + tools.out,
                              "-Wl,--defsym=__stack_size=128", "-o", out, "-march=rv64i", "-Xassembler", "-march=" + t.march,
                              "-mabi=lp64", "-DTEST_FLEN=" + flen, "-DTEST_FILE=\"" + fs::path(t.name).filename().string() + ".S\""};
    command.insert(command.end(), options.begin(), options.end());
    command.push_back(tests + "/" + t.name + ".S");
    return run(command, base + ".log");
  };
  vector<string> signature = {"-DSIGNATURE"};
  signature.insert(signature.end(), tools.devices.begin(), tools.devices.end());
  if (!compile(base + ".sig.elf", signature)) return "the compiler, for Sail";
  if (!run({tools.sail, "--config", tools.config + "/sail.json", "--test-signature=" + base + ".sig",
            "--signature-granularity", "8", base + ".sig.elf"}, base + ".log") || !fs::exists(base + ".sig") || fs::is_empty(base + ".sig"))
    return "Sail";
  write(base + ".results", expected(read(base + ".sig")));
  if (!compile(elf, {"-DRVTEST_SELFCHECK", "-DSIGNATURE_FILE=\"" + base + ".results\"", "-DXLEN=64"})) return "the compiler";
  return "";
}

}  // namespace

int main(int argc, char** argv) {
  if (argc != 4 && argc != 8) fail("usage: act-tests ACT CONFIG SUITES [OUT GCC SAIL JOBS]");
  Tools tools;
  tools.config = fs::absolute(argv[2]).string();
  if (argc == 8) {
    tools.out = fs::absolute(argv[4]).string();
    tools.gcc = argv[5];
    tools.sail = fs::absolute(argv[6]).string();
  }
  fs::current_path(argv[1]);
  const Config config = read_config(tools.config + "/slop-core.yaml");
  const vector<string> suites = split(argv[3], ',');
  const vector<Test> tests = choose(config, tools.config, {suites.begin(), suites.end()});
  if (argc == 4) {
    for (const Test& t : tests) std::printf("%s\n", t.name.c_str());
    return std::fflush(stdout) ? 1 : 0;
  }

  const long jobs = number(argv[7], "JOBS");
  if (jobs < 1) fail("JOBS must be at least 1");
  const auto start = std::chrono::steady_clock::now();
  const string json = read(tools.config + "/sail.json");
  tools.devices = {sail_device(json, "clint", "CLINT"),
                   sail_device(json, "simple_interrupt_generator", "SIMPLE_INTERRUPT_GENERATOR")};
  for (const Test& t : tests)
    for (const char* kind : {"/build/", "/elfs/"}) fs::create_directories(fs::path(tools.out + kind + t.name).parent_path());
  write(tools.out + "/rvtest_config.h", macros(config));

  std::atomic<size_t> next{0}, failed{0};
  std::mutex print;
  vector<std::thread> pool;
  for (long i = 0; i < jobs; i++)
    pool.emplace_back([&] {
      for (size_t n; (n = next++) < tests.size();) {
        const string step = build(tests[n], tools);
        if (step.empty()) continue;
        failed++;
        const std::lock_guard<std::mutex> lock(print);
        const string log = read(tools.out + "/build/" + tests[n].name + ".log");
        std::printf("FAIL %s: %s\n%s\n", tests[n].name.c_str(), step.c_str(), log.substr(log.size() > 2000 ? log.size() - 2000 : 0).c_str());
      }
    });
  for (std::thread& t : pool) t.join();
  const std::chrono::duration<double> took = std::chrono::steady_clock::now() - start;
  std::printf("%zu tests, %zu failed, %.0f s\n", tests.size(), failed.load(), took.count());
  return failed ? 1 : 0;
}
