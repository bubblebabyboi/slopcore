// Formal proofs of single units (docs/VERIFICATION.md, "Formal proofs").
//
//   make -C sim formal [PROOFS="dcache bpred"] [JOBS=2] [LARGE=1]
//
// Three steps for each unit, and all of them must succeed:
//   prove   every promise (a_*) holds in every cycle, however long it runs:
//           it holds after the reset, and if all hold in one cycle, they hold
//           in the next (induction). Facts about the inside (h_*) help with
//           that and are proven too
//   cover   every situation named in the harness (c_*) can happen, so the
//           assumptions (m_*) do not rule out what is to be proven
//   bug     every planted bug breaks a promise, soon after the reset. A deep
//           one, which needs many cycles, does it soon after some state in
//           which all promises and facts hold
//
// Yosys turns a unit and its harness into formulas, Bitwuzla and ABC answer
// them.
#include <fnmatch.h>
#include <sys/wait.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <tuple>
#include <vector>

namespace {

namespace fs = std::filesystem;
using std::string;
using std::to_string;
using std::vector;

const string kWorkflow = ".github/workflows/formal.yml";
const string kHere = "tb/formal/";

struct Bug {
  string what;
  string before, after;  // `before` is in the unit exactly once
  bool deep = false;     // needs many cycles after the reset
};
struct Proof {
  string name;
  vector<string> files;    // the unit is the last one
  vector<string> helpers;  // other harness files
  vector<string> configs;  // options of each proof; covers and bugs use the first
  int depth;               // cycles for covers and bugs
  bool flat;               // the state with all memories as one bit vector:
                           // faster unless there is a large memory
  vector<Bug> bugs;
  vector<string> large = {};  // more configs, for many minutes: only with LARGE=1
};

const vector<Proof> kProofs = {
    {"fifo",
     {"rtl/fpga/slop_fifo.sv"},
     {},
     {"-G DEPTH=4", "-G DEPTH=64 -G WIDTH=8", "-G DEPTH=1024 -G WIDTH=8"},
     10,
     false,
     {{"a push into the full FIFO", "do_push = push_i && !full_o", "do_push = push_i"},
      {"a pop from the empty FIFO", "if (do_pop) rptr_q", "if (pop_i) rptr_q"}}},
    {"bus_arb",
     {"rtl/core/slop_bus_arb.sv"},
     {"fv_mbus.sv"},
     {""},
     12,
     true,
     {{"an offered beat makes way for the other cache", "hold_q ? hold_sel_q : m1_req_valid_i",
       "m1_req_valid_i"},
      {"the instruction cache hears every answer", "m0_rsp_valid_o = busy_q && !owner_q",
       "m0_rsp_valid_o = busy_q"},
      {"the bus is free after the first beat of an answer", "busy_q && rsp_valid_i && rsp_last_i",
       "busy_q && rsp_valid_i"}}},
    {"dcache",
     {"rtl/core/slop_cache_pkg.sv", "rtl/core/slop_sram_sp.sv", "rtl/core/slop_dcache.sv"},
     {"fv_mbus.sv"},
     {"", "-G LANE=7 -D SLOP_FPGA_TIMING", "-G LANE=2 -D SLOP_SRAM_FAKERAM45"},
     24,
     true,
     {{"a load gets bytes that the store in the buffer did not write",
       "(sb_way_q == WAY_W'(w)) && sb_be_q[b]", "(sb_way_q == WAY_W'(w))"},
      {"a look-ahead counts for the other half of the line",
       "(e_da_q == {f_idx(req_addr_i), f_beat(req_addr_i)})",
       "(e_da_q[DA_W-1:BW] == f_idx(req_addr_i))"},
      {"a look-ahead counts although the buffered store took the port",
       "pre_take && pre_load_i && !sb_drain", "pre_take && pre_load_i"},
      {"a store that hits at once does not mark its line", "if (lk_op == DOP_STORE) dirty_q",
       "if ((lk_op == DOP_STORE) && !lk_fast) dirty_q"},
      {"the store in the buffer misses the line that has to go",
       "sb_drain = sb_valid_q;  // the victim may hold the store", "sb_drain = 1'b0;", true},
      {"a dirty line is dropped when the look-ahead found the miss", "vdirty_q <= vdirty;",
       "vdirty_q <= vdirty && !lk_fast;", true},
      {"the last word of the old line does not reach the buffer",
       "(state_q == S_FILL) || (state_q == S_REPLAY))))", "(state_q == S_FILL))))", true},
      {"the next request does not wait until memory has the old line",
       "if (beat_last) buf_q <= B_ACK;", "if (beat_last) buf_q <= B_EMPTY;", true},
      {"a device access does not wait for the write-back before it",
       "if (bus_req_ready_i && buf_empty) state_q <= S_UNC_RSP;",
       "if (bus_req_ready_i) state_q <= S_UNC_RSP;", true},
      {"FENCE.I does not wait for the write-back before it",
       "(state_q == S_CLEAN) && buf_empty && !sc_dirty", "(state_q == S_CLEAN) && !sc_dirty", true},
      {"a device access is answered from the cache", "req_valid_i && e_match && req_cacheable",
       "req_valid_i && e_match"},
      {"FENCE.I leaves out a line", "(sc_set_q == IDX_W'(SETS - 1)) &&",
       "(sc_set_q == IDX_W'(SETS - 1)) ||"}}},
    {"bpred",
     {"rtl/core/slop_bpred.sv"},
     {},
     {"-G IW=5", "-G IW=11"},
     12,
     false,
     {{"a branch that a trap removes keeps its number", "ex_keep = trap_i ? mem_q : ex_q",
       "ex_keep = ex_q"},
      {"a guess before the lookup is done", "have1 = !wait_q[1] && guess1[1]", "have1 = guess1[1]"},
      {"the history keeps directions of the wrong path", "h0_q <= old_q[H0-2:0]",
       "h0_q <= h0[H0-2:0]"},
      {"training changes the entry of the next branch", "train_no_q <= mem_q;",
       "train_no_q <= ex_q;"},
      {"the direction that leaves the 64-bit history is a wrong one", "old_q[H1 - (k % 5)]",
       "old_q[H1 - 1 - (k % 5)]", true}}},
    {"ooo_iq",
     {"rtl/ooo/slop_ooo_count.sv", "rtl/ooo/slop_ooo_iq.sv"},
     {},
     {"-G ENTRIES=4 -G TAG_W=3 -G BRANCHES=2", "-G ENTRIES=8 -G TAG_W=4 -G BRANCHES=4"},
     10,
     true,
     {{"an operand counts as there although its entry did not start",
       "if (waits[j] && !picked[j]) over", "if (waits[j] && !picked[j] && (j != 1)) over"},
      {"a result that comes from outside in this cycle is missed",
       "busy_q[r] && !woken(r, wake_dst_i)", "busy_q[r]"},
      {"an instruction behind a wrong guess stays", "valid_q[i] && !killed[i] && (branch_q",
       "valid_q[i] && (branch_q"},
      {"two of one group count as equally old", "valid_q | earlier[lane_of[i]]", "valid_q"},
      {"the group that comes in now does not count for the room", "free[LANES+c-p]", "free[LANES-p]"},
      {"a branch keeps the bit of one that was guessed right", "mask_q[i] <= mask_q[i] & ~resolve_i",
       "mask_q[i] <= mask_q[i]"}},
     {"-G LANES=3 -G ENTRIES=8 -G TAG_W=4 -G BRANCHES=4",
      "-G ENTRIES=12 -G TAG_W=6 -G BRANCHES=8 -G WAKES=2"}},
    {"ooo_rename",
     {"rtl/ooo/slop_ooo_rename.sv"},
     {},
     {"-G BRANCHES=4"},
     30,
     true,
     {{"after a wrong guess the branch's own result is lost", "last(writes, in_dst_i, l + 1)",
       "last(writes, in_dst_i, l)"},
      {"a number given out behind the wrong guess is lost", "advance(take_q, ones(writes, l + 1))",
       "advance(take_q, ones(writes, LANES))", true},
      {"two that finish together free the same register",
       "if (frees[m] && (com_dst_i[m] == com_dst_i[l])) replaced", "if (1'b0) replaced", true},
      {"a branch that was guessed right is open again after a flush",
       "open_q <= older_q[i] & ~resolve_i", "open_q <= older_q[i]"},
      {"after a trap the numbers of the dropped ones are lost", "take_q <= trap_i ? trap_place",
       "take_q <= trap_i ? take_d", true},
      {"a source reads the map although an earlier lane writes it",
       "if (writes[m] && (in_dst_i[m] == in_src_i[l][s])) src", "if (1'b0) src"}},
     {"-G BRANCHES=8", "-G LANES=4 -G TAG_W=7 -G BRANCHES=4"}},
};

string tools, build;
int limit = 900;  // seconds for one answer

[[noreturn]] void fail(const string& msg) {
  std::fprintf(stderr, "formal: %s\n", msg.c_str());
  std::exit(1);
}

string read(const fs::path& path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) fail("cannot read " + path.string());
  std::ostringstream s;
  s << f.rdbuf();
  return s.str();
}
void write(const fs::path& path, const string& text) {
  std::ofstream f(path, std::ios::binary);
  if (!(f << text)) fail("cannot write " + path.string());
}
string join(const vector<string>& words) {
  string out;
  for (const string& w : words) out += (out.empty() ? "" : " ") + w;
  return out;
}

// Runs a command until it ends or `enough` says so; returns what it printed.
string run(const string& command, int* status = nullptr,
           const std::function<bool(const string&)>& enough = nullptr) {
  FILE* p = popen((command + " 2>&1").c_str(), "r");
  if (!p) fail("cannot run " + command);
  string out;
  char line[4096];
  while (std::fgets(line, sizeof line, p)) {
    out += line;
    if (enough && enough(out)) break;
  }
  const int code = pclose(p);
  if (status) *status = code;
  return out;
}

// ---- one step of one unit ----------------------------------------------
struct Step {
  const Proof* proof;
  string kind;         // prove, cover, bug
  string config;
  const Bug* bug = nullptr;
  string dir = {};     // where its files are
};
struct Answer {
  bool ok;
  string text;
};

vector<string> files_of(const Proof& p) {
  vector<string> files = p.files;
  for (const string& h : p.helpers) files.push_back(kHere + h);
  files.push_back(kHere + "fv_" + p.name + ".sv");
  return files;
}

// Yosys: the unit with its harness as formulas (model.smt2) or, for ABC, as
// gates (model.aig). A value that nothing defines is free in every cycle.
void model(const Step& s, bool gates) {
  const string top = "fv_" + s.proof->name;
  vector<string> files = files_of(*s.proof);
  if (s.bug) {
    string& unit = files[s.proof->files.size() - 1];
    string text = read(unit);
    const size_t at = text.find(s.bug->before);
    if (at == string::npos || text.find(s.bug->before, at + 1) != string::npos)
      fail("'" + s.bug->before + "' is not exactly once in " + unit + ": adapt the planted bug in " +
           kHere + "run.cpp");
    unit = s.dir + "/" + fs::path(unit).filename().string();
    write(unit, text.replace(at, s.bug->before.size(), s.bug->after));
  }
  string script = "read_slang -D FORMAL -D SYNTHESIS --top " + top + " " + s.config + " " +
                  join(files) + "\nprep -top " + top + "\nflatten\n" +
                  "scc -select; simplemap; select -clear\nmemory_nordff\nasync2sync\nopt_clean\n"
                  "formalff -setundef -clk2ff -ff2anyinit -hierarchy\n";
  if (s.kind == "cover") script += "chformal -assert -remove\n";
  if (gates) script += "chformal -assert -remove c:h_*\nchformal -cover -remove\n";
  script += "opt_clean\nsetundef -undriven -anyseq\nopt -fast\nformalff -assume\n";
  const string free = "setundef -undriven -anyseq\n";
  if (gates)
    script += "setattr -unset keep\ndelete -output\nopt -full\ntechmap\nopt -fast\nmemory_map -formal\n"
              "formalff -clk2ff -ff2anyinit\nsimplemap\ndffunmap\n" + free + "aigmap\nopt_clean\n"
              "write_aiger -I -B -zinit -no-startoffset -symbols " + s.dir + "/model.aig\n";
  else
    script += "dffunmap\ntechmap t:$shiftx\n" + free + "write_smt2 " +
              (s.proof->flat ? "-stbv " : "") + s.dir + "/model.smt2\n";
  write(s.dir + "/model.ys", script);
  int status;
  const string out = run(tools + "/bin/yosys -q -l " + s.dir + "/yosys.log " + s.dir + "/model.ys", &status);
  if (status != 0) fail(s.proof->name + ": Yosys failed\n" + out);
}

// The model as SMT-LIB text, which defines these functions of a state: _h (it
// belongs together), _u (assumptions), _a (assertions), _i (after the reset),
// _t (of two states: one follows the other).
struct Smt {
  string text, top;
  vector<string> asserts, assumes, covers;

  explicit Smt(const Step& s) : text(read(s.dir + "/model.smt2")), top("fv_" + s.proof->name) {
    std::istringstream lines(text);
    for (string line; std::getline(lines, line);) {
      std::istringstream words(line);
      string semicolon, kind, number, name;
      words >> semicolon >> kind >> number >> name;
      name = name.substr(name.rfind('.') + 1);
      if (kind == "yosys-smt2-assert") asserts.push_back(name);
      if (kind == "yosys-smt2-assume") assumes.push_back(name);
      if (kind == "yosys-smt2-cover") covers.push_back(name);
    }
    text = "(set-logic QF_AUFBV)\n" + text;
  }
  string is(const string& what, const string& state) const {
    return "(|" + top + "_" + what + "| " + state + ")";
  }
  void add(const string& formula) { text += "(assert " + formula + ")\n"; }
  void state(const string& name) {
    text += "(declare-fun " + name + " () |" + top + "_s|)\n";
    add(is("h", name));
    add(is("u", name));
  }
  void follows(const string& state, const string& next) {
    add("(|" + top + "_t| " + state + " " + next + ")");
  }
  void ask(const string& formula) {
    text += "(push 1)\n";
    add(formula);
    text += "(check-sat)\n(pop 1)\n";
  }
};

int count(const vector<string>& names, char kind) {
  int n = 0;
  for (const string& name : names) n += name[0] == kind;
  return n;
}
vector<string> lines_of(const string& text) {
  vector<string> out;
  std::istringstream in(text);
  for (string line; std::getline(in, line);) out.push_back(line);
  return out;
}

string bitwuzla(const Step& s, const Smt& q, const string& name) {
  const string file = s.dir + "/" + name + ".smt2";
  write(file, q.text);
  return run(tools + "/bin/bitwuzla -t " + to_string(limit * 1000) + " " + file);
}

// Base: holds after the reset. Step: if everything holds in state s, it holds
// in every state t that follows.
Answer prove(const Step& s) {
  model(s, false);
  Smt base(s), step(s);
  base.state("s");
  base.add(base.is("i", "s"));
  step.state("s");
  step.state("t");
  step.add(step.is("a", "s"));
  step.follows("s", "t");
  bool proven = count(base.asserts, 'a') > 0;
  string open;
  for (auto [q, state, name] : {std::tuple{&base, "s", "base"}, std::tuple{&step, "t", "step"}}) {
    Smt all = *q, each = *q;
    all.ask("(not " + q->is("a", state) + ")");
    const string got = bitwuzla(s, all, name);
    if (got == "unsat\n") continue;
    proven = false;
    open += string(" ") + name + ":";
    if (got != "sat\n") {
      open += got.empty() ? " no answer in time" : " " + got;
      continue;
    }
    for (size_t i = 0; i < q->asserts.size(); i++)
      each.ask("(not " + q->is("a " + to_string(i), state) + ")");
    const vector<string> answers = lines_of(bitwuzla(s, each, string(name) + "-each"));
    for (size_t i = 0; i < answers.size() && i < q->asserts.size(); i++)
      if (answers[i] != "unsat") open += " " + q->asserts[i];
  }
  if (!proven) return {false, "NOT PROVEN" + open};
  return {true, to_string(count(base.asserts, 'a')) + " promises, " +
                    to_string(count(base.asserts, 'h')) + " facts, " +
                    to_string(count(base.assumes, 'm')) + " assumptions"};
}

Answer cover(const Step& s) {
  model(s, false);
  Smt q(s);
  const vector<string> names = q.covers;
  for (int i = 0; i < s.proof->depth; i++) {
    const string now = "s" + to_string(i);
    q.state(now);
    if (i == 0) q.add(q.is("i", now));
    else q.follows("s" + to_string(i - 1), now);
    for (size_t c = 0; c < names.size(); c++) q.ask(q.is("c " + to_string(c), now));
  }
  write(s.dir + "/cover.smt2", q.text);
  std::set<string> open(names.begin(), names.end());
  run(tools + "/bin/bitwuzla -t " + to_string(limit * 1000) + " " + s.dir + "/cover.smt2",
      nullptr, [&](const string& out) {
        const vector<string> got = lines_of(out);
        if (got.back() == "sat") open.erase(names[(got.size() - 1) % names.size()]);
        return open.empty();
      });
  if (!names.empty() && open.empty()) return {true, to_string(names.size()) + " situations reached"};
  string text = names.empty() ? "NO SITUATIONS IN THE HARNESS" : "NOT REACHED";
  for (const string& name : open) text += " " + name;
  return {false, text};
}

Answer bug(const Step& s) {
  if (s.bug->deep) {
    constexpr int kCycles = 8;
    model(s, false);
    Smt q(s);
    q.state("s0");
    q.add(q.is("a", "s0"));
    for (int i = 1; i <= kCycles; i++) {
      const string now = "s" + to_string(i);
      q.state(now);
      q.follows("s" + to_string(i - 1), now);
      string kept = "(and true";
      for (size_t k = 0; k < q.asserts.size(); k++)
        if (q.asserts[k][0] == 'a') kept += " " + q.is("a " + to_string(k), now);
      q.ask("(not " + kept + "))");
    }
    const vector<string> got = lines_of(bitwuzla(s, q, "deep"));
    const size_t cycle = size_t(std::find(got.begin(), got.end(), "sat") - got.begin());
    if (cycle == got.size()) return {false, "NOT FOUND: " + s.bug->what};
    return {true, "found " + to_string(cycle + 1) + " cycles after a good state: " + s.bug->what};
  }
  model(s, true);
  const string out = run(tools + "/bin/yosys-abc -c \"read_aiger " + s.dir + "/model.aig; fold; strash; bmc3 -F " +
                         to_string(s.proof->depth) + " -T " + to_string(limit) + "\"");
  write(s.dir + "/abc.log", out);
  const size_t at = out.find("asserted in frame ");
  if (at == string::npos) return {false, "NOT FOUND: " + s.bug->what};
  return {true, "found in cycle " + to_string(std::atoi(out.c_str() + at + 18)) + ": " + s.bug->what};
}

// ---- all of them -------------------------------------------------------
// The CI job runs only when files of these proofs change: all of them?
void check_workflow(const vector<const Proof*>& proofs) {
  vector<string> patterns;
  const string text = read(kWorkflow);
  size_t at = text.find("paths:");
  const size_t end = text.find("\n\n", at);
  while ((at = text.find("- \"", at)) < end) {
    at += 3;
    patterns.push_back(text.substr(at, text.find('"', at) - at));
  }
  vector<string> files = {kWorkflow, "scripts/install_formal.sh", kHere + "run.cpp"};
  for (const Proof* p : proofs)
    for (const string& f : files_of(*p)) files.push_back(f);
  for (const string& f : files) {
    bool listed = false;
    for (const string& p : patterns) listed |= fnmatch(p.c_str(), f.c_str(), 0) == 0;
    if (!listed) fail(kWorkflow + " does not run when " + f + " changes");
  }
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 5) fail("usage: formal ROOT TOOLS BUILD JOBS [unit]...");
  tools = fs::absolute(argv[2]).string();
  build = fs::absolute(argv[3]).string();
  const int jobs = std::atoi(argv[4]);
  fs::current_path(argv[1]);
  if (!fs::exists(tools + "/bin/yosys")) fail("no tools in " + tools + ": run scripts/install_formal.sh");

  vector<const Proof*> proofs;
  for (const Proof& p : kProofs) {
    bool wanted = argc == 5;
    for (int i = 5; i < argc; i++) wanted |= argv[i] == p.name;
    if (wanted) proofs.push_back(&p);
  }
  if (proofs.empty() || (argc > 5 && int(proofs.size()) != argc - 5)) fail("no such unit");
  check_workflow(proofs);

  const char* wish = std::getenv("LARGE");
  const bool large = wish && *wish;
  vector<Step> steps;
  for (const Proof* p : proofs) {
    for (const string& c : p->configs) steps.push_back({p, "prove", c});
    if (large) for (const string& c : p->large) steps.push_back({p, "prove", c});
    steps.push_back({p, "cover", p->configs[0]});
    for (const Bug& b : p->bugs) steps.push_back({p, "bug", p->configs[0], &b});
  }
  std::atomic<size_t> next{0};
  std::atomic<int> failed{0};
  std::mutex print;
  auto work = [&] {
    for (size_t i; (i = next++) < steps.size();) {
      Step& s = steps[i];
      s.dir = build + "/" + s.proof->name + "-" + to_string(i) + "-" + s.kind;
      fs::remove_all(s.dir);
      fs::create_directories(s.dir);
      const auto start = std::chrono::steady_clock::now();
      const Answer a = s.kind == "prove" ? prove(s) : s.kind == "cover" ? cover(s) : bug(s);
      const std::chrono::duration<double> took = std::chrono::steady_clock::now() - start;
      failed += !a.ok;
      const std::lock_guard<std::mutex> lock(print);
      std::printf("%s %-10s %-5s %5.0f s  %s%s\n", a.ok ? "ok  " : "FAIL", s.proof->name.c_str(),
                  s.kind.c_str(), took.count(), a.text.c_str(),
                  s.kind == "prove" && !s.config.empty() ? (" (" + s.config + ")").c_str() : "");
      std::fflush(stdout);
    }
  };
  vector<std::thread> pool;
  for (int i = 0; i < jobs; i++) pool.emplace_back(work);
  for (std::thread& t : pool) t.join();
  std::printf("%zu units, %zu steps, %d failed. Files: %s\n", proofs.size(), steps.size(),
              failed.load(), build.c_str());
  return failed ? 1 : 0;
}
