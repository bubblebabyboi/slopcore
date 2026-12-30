// Canonical form of a flattened Yosys JSON netlist (fpga_timing_stat.sh).
//
//   netlist_canon IN.json OUT.json [--labels FILE] [--rounds K FILE]
//   netlist_canon diff A.rounds B.rounds
//
// Yosys 0.33 cell counts depend on the order in which identifiers were
// created, so one logic read from two source texts (or the same text read
// after an unrelated module) can synthesize to different counts. This
// removes names and order. Cells and net bits are labelled by colour
// refinement over the netlist graph, starting from the cell type, its
// parameters (MEMID excepted) and full_case/parallel_case/keep, and the
// module port names; ties left over are broken one cell at a time. Cells
// are written in label order as $c<n>, nets numbered from their canonical
// driver, and only port names are kept. Two netlists give byte-identical
// output when they are the same graph up to names, so the same synthesis
// script then gives the same result.
//
// --labels writes each cell's final label with its name, type and source
// location. --rounds writes the labels of refinement rounds 0..K; `diff`
// then lists the cells whose round-r label one side lacks, for the first
// rounds: a structural difference shows up around its own cells at round 1.
// Input: write_json after proc; flatten; opt_clean; memory_collect. Black
// box modules (macro models read with -lib) are copied with their ports.
// Build it with `make build/tools/netlist_canon`.
#include <algorithm>
#include <cctype>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace {

using std::string;
using std::vector;

[[noreturn]] void fail(const string& msg) {
  std::fprintf(stderr, "netlist_canon: %s\n", msg.c_str());
  std::exit(1);
}

// ---- hashes --------------------------------------------------------------
// The order of the cells, and with it Yosys's cell count, follows from the
// labels. They are the ones this program had when it was in Python: BLAKE2b
// for text, Python's hash of a tuple of integers for the refinement.

uint64_t rotl(uint64_t v, int n) { return v << n | v >> (64 - n); }

// RFC 7693 with a digest of 8 bytes, less two bits.
int64_t hash_text(const string& s) {
  static const uint64_t iv[8] = {0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
                                 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179};
  static const uint8_t order[10][16] = {{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
                                        {14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
                                        {11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4},
                                        {7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8},
                                        {9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13},
                                        {2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9},
                                        {12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11},
                                        {13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10},
                                        {6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5},
                                        {10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0}};
  static const uint8_t mix[8][4] = {{0, 4, 8, 12}, {1, 5, 9, 13}, {2, 6, 10, 14}, {3, 7, 11, 15},
                                    {0, 5, 10, 15}, {1, 6, 11, 12}, {2, 7, 8, 13}, {3, 4, 9, 14}};
  uint64_t h[8];
  std::copy(iv, iv + 8, h);
  h[0] ^= 0x01010008;
  size_t at = 0;
  do {
    uint64_t block[16] = {}, v[16];
    const size_t n = std::min<size_t>(128, s.size() - at);
    std::memcpy(block, s.data() + at, n);
    at += n;
    std::copy(h, h + 8, v);
    std::copy(iv, iv + 8, v + 8);
    v[12] ^= at;
    if (at == s.size()) v[14] = ~v[14];
    for (int round = 0; round < 12; round++) {
      for (int i = 0; i < 8; i++) {
        uint64_t &a = v[mix[i][0]], &b = v[mix[i][1]], &c = v[mix[i][2]], &d = v[mix[i][3]];
        a += b + block[order[round % 10][2 * i]];
        d = rotl(d ^ a, 32);
        c += d;
        b = rotl(b ^ c, 40);
        a += b + block[order[round % 10][2 * i + 1]];
        d = rotl(d ^ a, 48);
        c += d;
        b = rotl(b ^ c, 1);
      }
    }
    for (int i = 0; i < 8; i++) h[i] ^= v[i] ^ v[i + 8];
  } while (at < s.size());
  return static_cast<int64_t>(h[0] >> 2);
}

const uint64_t kPrime5 = 2870177450012600261u;

struct TupleHash {
  uint64_t acc = kPrime5;
  uint64_t length = 0;
};

void add_hash(TupleHash& t, int64_t hash) {
  t.acc = rotl(t.acc + static_cast<uint64_t>(hash) * 14029467366897019727u, 31) * 11400714785074694791u;
  t.length++;
}

void add_int(TupleHash& t, int64_t v) {
  v %= (int64_t{1} << 61) - 1;
  add_hash(t, v == -1 ? -2 : v);
}

int64_t result(const TupleHash& t) {
  const uint64_t h = t.acc + (t.length ^ (kPrime5 ^ 3527539));
  return h == ~uint64_t{0} ? 1546275796 : static_cast<int64_t>(h);
}

// ---- the netlist ---------------------------------------------------------
using Bit = int;  // a net from 2 up, else a constant
enum : Bit { kZero = 0, kOne = 1, kX = -1, kZ = -2 };

using Fields = vector<std::pair<string, string>>;

struct Port {
  string name, dir;
  vector<std::pair<string, long>> more;  // offset, upto, signed
  vector<Bit> bits;
};

struct Cell {
  string name, type, src;
  Fields params, attrs;  // attrs: only those of keep()
  vector<Port> ports;    // by name
};

struct Module {
  string name, blackbox;  // blackbox: the attribute's value
  bool memories = false;
  vector<Port> ports;
  vector<Cell> cells;
};

bool keep(const string& attr) { return attr == "full_case" || attr == "parallel_case" || attr == "keep"; }

// ---- reading JSON --------------------------------------------------------
const string kEscaped = "\"\\\b\f\n\r\t", kEscapes = "\"\\bfnrt";  // \n is newline, and so on

struct Json {
  string text;
  size_t at = 0;
};

[[noreturn]] void bad_json(const Json& j) { fail("not the JSON that Yosys writes, at byte " + std::to_string(j.at)); }

char peek(Json& j) {
  while (std::isspace(static_cast<unsigned char>(j.text[j.at]))) j.at++;
  return j.text[j.at];
}

bool accept(Json& j, char c) {
  if (peek(j) != c) return false;
  j.at++;
  return true;
}

void expect(Json& j, char c) {
  if (!accept(j, c)) bad_json(j);
}

string read_string(Json& j) {
  expect(j, '"');
  string s;
  for (;;) {
    if (j.at >= j.text.size()) bad_json(j);
    char c = j.text[j.at++];
    if (c == '"') return s;
    if (c == '\\') {
      c = j.text[j.at++];
      if (c == 'u') {  // Yosys writes control characters this way
        const unsigned long code = std::strtoul(j.text.substr(j.at, 4).c_str(), nullptr, 16);
        if (code >= 0x80) bad_json(j);
        c = static_cast<char>(code);
        j.at += 4;
      } else if (kEscapes.find(c) != string::npos) {
        c = kEscaped[kEscapes.find(c)];
      }
    }
    s += c;
  }
}

long read_int(Json& j) {
  peek(j);
  char* end;
  const long v = std::strtol(&j.text[j.at], &end, 10);
  if (end == &j.text[j.at]) bad_json(j);
  j.at = static_cast<size_t>(end - j.text.data());
  return v;
}

template <class F>
void read_array(Json& j, F item) {
  expect(j, '[');
  if (accept(j, ']')) return;
  do item();
  while (accept(j, ','));
  expect(j, ']');
}

template <class F>
void read_object(Json& j, F member) {
  expect(j, '{');
  if (accept(j, '}')) return;
  do {
    const string key = read_string(j);
    expect(j, ':');
    member(key);
  } while (accept(j, ','));
  expect(j, '}');
}

void skip(Json& j) {
  switch (peek(j)) {
    case '{': return read_object(j, [&](const string&) { skip(j); });
    case '[': return read_array(j, [&] { skip(j); });
    case '"': read_string(j); return;
    default: read_int(j);
  }
}

vector<Bit> read_bits(Json& j) {
  vector<Bit> bits;
  read_array(j, [&] {
    if (peek(j) != '"') return bits.push_back(static_cast<Bit>(read_int(j)));
    const string s = read_string(j);
    if (s != "0" && s != "1" && s != "x" && s != "z") bad_json(j);
    bits.push_back(s == "0" ? kZero : s == "1" ? kOne : s == "x" ? kX : kZ);
  });
  return bits;
}

Port read_port(Json& j, const string& name) {
  Port p;
  p.name = name;
  read_object(j, [&](const string& key) {
    if (key == "direction") p.dir = read_string(j);
    else if (key == "bits") p.bits = read_bits(j);
    else p.more.push_back({key, read_int(j)});
  });
  return p;
}

Cell read_cell(Json& j, const string& name) {
  Cell c;
  c.name = name;
  std::map<string, string> dirs;
  read_object(j, [&](const string& key) {
    if (key == "type") {
      c.type = read_string(j);
    } else if (key == "parameters") {
      read_object(j, [&](const string& p) { c.params.push_back({p, read_string(j)}); });
    } else if (key == "attributes") {
      read_object(j, [&](const string& a) {
        if (keep(a)) c.attrs.push_back({a, read_string(j)});
        else if (a == "src") c.src = read_string(j);
        else skip(j);
      });
    } else if (key == "port_directions") {
      read_object(j, [&](const string& p) { dirs[p] = read_string(j); });
    } else if (key == "connections") {
      read_object(j, [&](const string& p) { c.ports.push_back({p, "", {}, read_bits(j)}); });
    } else {
      skip(j);
    }
  });
  for (Port& p : c.ports) {
    p.dir = dirs[p.name];
    if (p.dir.empty()) fail("cell " + name + ": port " + p.name + " has no direction");
  }
  std::sort(c.params.begin(), c.params.end());
  std::sort(c.attrs.begin(), c.attrs.end());
  std::sort(c.ports.begin(), c.ports.end(), [](const Port& a, const Port& b) { return a.name < b.name; });
  return c;
}

Module read_module(Json& j, const string& name) {
  Module m;
  m.name = name;
  read_object(j, [&](const string& key) {
    if (key == "attributes") {
      read_object(j, [&](const string& a) {
        if (a == "blackbox") m.blackbox = read_string(j);
        else skip(j);
      });
    } else if (key == "ports") {
      read_object(j, [&](const string& p) { m.ports.push_back(read_port(j, p)); });
    } else if (key == "cells") {
      read_object(j, [&](const string& c) { m.cells.push_back(read_cell(j, c)); });
    } else if (key == "memories") {
      read_object(j, [&](const string&) {
        m.memories = true;
        skip(j);
      });
    } else {
      skip(j);
    }
  });
  return m;
}

vector<Module> read_netlist(const string& path) {
  std::ifstream f(path, std::ios::binary);
  std::ostringstream text;
  text << f.rdbuf();
  if (!f || !text) fail("cannot read " + path);
  Json j{text.str()};
  vector<Module> modules;
  read_object(j, [&](const string& key) {
    if (key == "modules") read_object(j, [&](const string& m) { modules.push_back(read_module(j, m)); });
    else skip(j);
  });
  return modules;
}

// ---- writing JSON --------------------------------------------------------
// One value on each line, without indentation.
struct Writer {
  string text;
  bool first = true;  // nothing yet in this object or array
};

string quoted(const string& s) {
  string q = "\"";
  for (char c : s) {
    const size_t letter = kEscaped.find(c);
    if (letter != string::npos) {
      q += {'\\', kEscapes[letter]};
    } else if (static_cast<unsigned char>(c) < 0x20) {
      char code[8];
      std::snprintf(code, sizeof code, "\\u%04x", c);
      q += code;
    } else {
      q += c;
    }
  }
  return q + '"';
}

void put_item(Writer& w, const string& json) {
  w.text += (w.first ? "\n" : ",\n") + json;
  w.first = false;
}

void put_field(Writer& w, const string& key, const string& json) { put_item(w, quoted(key) + ": " + json); }

template <class F>
void put_list(Writer& w, const string& key, const char* brackets, F items) {
  put_field(w, key, string(1, brackets[0]));
  w.first = true;
  items();
  if (!w.first) w.text += '\n';
  w.text += brackets[1];
  w.first = false;
}

void put_strings(Writer& w, const string& key, const Fields& fields) {
  put_list(w, key, "{}", [&] {
    for (const auto& [name, value] : fields) put_field(w, name, quoted(value));
  });
}

void put_bits(Writer& w, const string& key, const vector<Bit>& bits) {
  put_list(w, key, "[]", [&] {
    for (Bit b : bits)
      put_item(w, b > kOne ? std::to_string(b) : b == kZero ? "\"0\"" : b == kOne ? "\"1\"" : b == kX ? "\"x\"" : "\"z\"");
  });
}

void put_cell(Writer& w, const Cell& c) {
  put_list(w, c.name, "{}", [&] {
    put_field(w, "hide_name", "1");
    put_field(w, "type", quoted(c.type));
    put_strings(w, "parameters", c.params);
    put_strings(w, "attributes", c.attrs);
    put_list(w, "port_directions", "{}", [&] {
      for (const Port& p : c.ports) put_field(w, p.name, quoted(p.dir));
    });
    put_list(w, "connections", "{}", [&] {
      for (const Port& p : c.ports) put_bits(w, p.name, p.bits);
    });
  });
}

void put_module(Writer& w, const Module& m) {
  put_list(w, m.name, "{}", [&] {
    put_strings(w, "attributes", m.blackbox.empty() ? Fields{} : Fields{{"blackbox", m.blackbox}});
    put_list(w, "ports", "{}", [&] {
      for (const Port& p : m.ports)
        put_list(w, p.name, "{}", [&] {
          put_field(w, "direction", quoted(p.dir));
          for (const auto& [name, value] : p.more) put_field(w, name, std::to_string(value));
          put_bits(w, "bits", p.bits);
        });
    });
    put_list(w, "cells", "{}", [&] {
      for (const Cell& c : m.cells) put_cell(w, c);
    });
    put_list(w, "netnames", "{}", [&] {
      for (const Port& p : m.ports)
        put_list(w, p.name, "{}", [&] {
          put_field(w, "hide_name", "0");
          put_bits(w, "bits", p.bits);
          put_strings(w, "attributes", {});
        });
    });
  });
}

void write_file(const string& path, const string& text) {
  std::ofstream f(path, std::ios::binary);
  f << text;
  if (!f.flush()) fail("cannot write " + path);
}

// ---- colour refinement ---------------------------------------------------
using Labels = vector<int64_t>;  // one of each cell

// Where a net begins or ends: a cell's port, or a port of the module.
struct End {
  int cell = -1;     // -1: port of the module
  int64_t port = 0;  // hash of the port's name; of the module's port and bit
  int index = 0;
};

struct Net {
  bool driven = false;
  End driver;
  vector<End> readers;
};

struct Graph {
  const Module* m;
  vector<Net> nets;  // by number; numbers that no cell and no port uses stay empty
  vector<vector<int64_t>> port_hash;  // cell, port
  Labels start;
};

// The text whose hash starts the refinement: type, parameters, attributes and
// ports with their widths.
string describe(const Cell& c) {
  auto list = [](const Fields& fields) {
    string s;
    for (const auto& [name, value] : fields)
      if (name != "MEMID") s += (s.empty() ? "[" : ", [") + quoted(name) + ", " + quoted(value) + "]";
    return "[" + s + "]";
  };
  string ports;
  for (const Port& p : c.ports)
    ports += (ports.empty() ? "[" : ", [") + quoted(p.name) + ", " + quoted(p.dir) + ", " +
             std::to_string(p.bits.size()) + "]";
  return "[" + quoted(c.type) + ", " + list(c.params) + ", " + list(c.attrs) + ", [" + ports + "]]";
}

Net& net(Graph& g, Bit b) {
  if (static_cast<size_t>(b) >= g.nets.size()) g.nets.resize(static_cast<size_t>(b) + 1);
  return g.nets[static_cast<size_t>(b)];
}

void add_driver(Graph& g, Bit b, const End& e) {
  Net& n = net(g, b);
  if (n.driven) fail("net " + std::to_string(b) + " has two drivers");
  n.driven = true;
  n.driver = e;
}

Graph make_graph(const Module& m) {
  Graph g{&m, {}, {}, {}};
  for (const Port& p : m.ports) {
    const bool in = p.dir == "input";
    for (size_t i = 0; i < p.bits.size(); i++) {
      if (p.bits[i] <= kOne) continue;
      const End e{-1, hash_text((in ? "in:" : "out:") + p.name + ":" + std::to_string(i)), 0};
      if (in) add_driver(g, p.bits[i], e);
      else net(g, p.bits[i]).readers.push_back(e);
    }
  }
  for (size_t c = 0; c < m.cells.size(); c++) {
    g.start.push_back(hash_text(describe(m.cells[c])));
    g.port_hash.emplace_back();
    for (const Port& p : m.cells[c].ports) {
      const int64_t port = hash_text(p.name);
      g.port_hash[c].push_back(port);
      for (size_t i = 0; i < p.bits.size(); i++) {
        if (p.bits[i] <= kOne) continue;
        const End e{static_cast<int>(c), port, static_cast<int>(i)};
        if (p.dir == "output") add_driver(g, p.bits[i], e);
        else net(g, p.bits[i]).readers.push_back(e);
      }
    }
  }
  return g;
}

int64_t end_label(const End& e, const Labels& label) {
  if (e.cell < 0) return e.port;
  TupleHash t;
  add_int(t, label[static_cast<size_t>(e.cell)]);
  add_int(t, e.port);
  add_int(t, e.index);
  return result(t);
}

// One round: net labels from their driver and readers, then cell labels from
// their own and their connected nets' labels.
Labels step(const Graph& g, const Labels& label) {
  static const int64_t constant[] = {hash_text("const:0"), hash_text("const:1"), hash_text("const:x"),
                                     hash_text("const:z")};
  Labels net_label(g.nets.size()), ends;
  for (size_t b = 0; b < g.nets.size(); b++) {
    const Net& n = g.nets[b];
    ends.clear();
    for (const End& e : n.readers) ends.push_back(end_label(e, label));
    std::sort(ends.begin(), ends.end());
    TupleHash readers, t;
    for (int64_t e : ends) add_int(readers, e);
    add_int(t, end_label(n.driver, label));  // 0 without a driver
    add_hash(t, result(readers));
    net_label[b] = result(t);
  }
  Labels out(label.size());
  for (size_t c = 0; c < label.size(); c++) {
    const vector<Port>& ports = g.m->cells[c].ports;
    TupleHash t;
    add_int(t, label[c]);
    for (size_t p = 0; p < ports.size(); p++) {
      add_int(t, g.port_hash[c][p]);
      for (Bit b : ports[p].bits)
        add_int(t, b > kOne ? net_label[static_cast<size_t>(b)] : constant[b >= 0 ? b : 1 - b]);
    }
    out[c] = result(t);
  }
  return out;
}

struct Classes {
  size_t count = 0;   // different labels
  size_t tied = 0;    // cells that share theirs
  int64_t first = 0;  // the lowest shared label
};

Classes classes(Labels label) {
  Classes c;
  std::sort(label.begin(), label.end());
  for (size_t i = 0, end; i < label.size(); i = end) {
    for (end = i + 1; end < label.size() && label[end] == label[i];) end++;
    c.count++;
    if (end - i == 1) continue;
    if (!c.tied) c.first = label[i];
    c.tied += end - i;
  }
  return c;
}

// Rounds until no class splits any more. Returns their number.
int refine(const Graph& g, Labels& label) {
  size_t before = classes(label).count;
  for (int rounds = 1;; rounds++) {
    label = step(g, label);
    const size_t now = classes(label).count;
    if (now <= before) return rounds;
    before = now;
  }
}

// ---- commands ------------------------------------------------------------
// A line of the --labels file: label, type, name, source location.
string label_line(int64_t label, const Cell& c) {
  char hex[20];
  // The width includes the sign.
  if (label < 0) std::snprintf(hex, sizeof hex, "-%015" PRIx64, -static_cast<uint64_t>(label));
  else std::snprintf(hex, sizeof hex, "%016" PRIx64, static_cast<uint64_t>(label));
  return string(hex) + "\t" + c.type + "\t" + c.name + "\t" + c.src + "\n";
}

void write_rounds(const Graph& g, int rounds, const string& path) {
  string text;
  Labels label = g.start;
  for (int r = 0; r <= rounds; r++) {
    for (size_t c = 0; c < label.size(); c++) text += std::to_string(r) + "\t" + label_line(label[c], g.m->cells[c]);
    label = step(g, label);
  }
  write_file(path, text);
}

// Numbers the nets from 2 up in the order of the calls.
struct Numbering {
  vector<Bit> number;  // by the old number, 0: none yet
  Bit last = kOne;
};

void renumber(Numbering& n, vector<Bit>& bits) {
  for (Bit& b : bits) {
    if (b <= kOne) continue;
    Bit& number = n.number[static_cast<size_t>(b)];
    if (!number) number = ++n.last;
    b = number;
  }
}

void canon(const string& in, const string& out, const string& labels_path, int rounds, const string& rounds_path) {
  vector<Module> modules = read_netlist(in);
  // Black boxes first, by name.
  std::sort(modules.begin(), modules.end(), [](const Module& a, const Module& b) {
    return a.blackbox.empty() != b.blackbox.empty() ? b.blackbox.empty() : a.name < b.name;
  });
  if (modules.empty() || !modules.back().blackbox.empty() ||
      (modules.size() > 1 && modules[modules.size() - 2].blackbox.empty()))
    fail("expected one flattened module in " + in);
  Module& top = modules.back();
  if (top.memories) fail("run memory_collect before write_json");
  const Graph g = make_graph(top);
  if (!rounds_path.empty()) write_rounds(g, rounds, rounds_path);

  Labels label = g.start;
  const int nrounds = refine(g, label);
  const Classes found = classes(label);
  if (!labels_path.empty()) {
    string text;
    for (size_t c = 0; c < label.size(); c++) text += label_line(label[c], top.cells[c]);
    write_file(labels_path, text);
  }
  int breaks = 0;
  for (Classes c = found; c.tied; c = classes(label), breaks++) {
    // The members cannot be told apart: any of them.
    TupleHash t;
    add_int(t, c.first);
    add_int(t, 1);
    *std::find(label.begin(), label.end(), c.first) = result(t);
    refine(g, label);
  }
  const auto nets = std::count_if(g.nets.begin(), g.nets.end(),
                                  [](const Net& n) { return n.driven || !n.readers.empty(); });
  std::fprintf(stderr, "%s: %zu cells, %td net bits, %d refinement rounds, %zu classes, %zu cells tied, %d tie breaks\n",
               top.name.c_str(), label.size(), nets, nrounds, found.count, found.tied, breaks);

  std::map<int64_t, size_t> order;
  for (size_t c = 0; c < label.size(); c++) order[label[c]] = c;
  vector<Cell> cells;
  for (const auto& [value, c] : order) {
    cells.push_back(std::move(top.cells[c]));
    char name[32];
    std::snprintf(name, sizeof name, "\\mem%05zu", cells.size() - 1);
    for (auto& [param, text] : cells.back().params)
      if (param == "MEMID") text = name;
    std::snprintf(name, sizeof name, "$c%06zu", cells.size() - 1);
    cells.back().name = name;
  }
  top.cells = std::move(cells);
  // Nets: inputs, then by driver, then those without one by first reader.
  Numbering n{vector<Bit>(g.nets.size()), kOne};
  for (Port& p : top.ports)
    if (p.dir == "input") renumber(n, p.bits);
  for (Cell& c : top.cells)
    for (Port& p : c.ports)
      if (p.dir == "output") renumber(n, p.bits);
  for (Cell& c : top.cells)
    for (Port& p : c.ports)
      if (p.dir != "output") renumber(n, p.bits);
  for (Port& p : top.ports) {
    if (p.dir != "input") renumber(n, p.bits);
    p.more.clear();
  }

  Writer w;
  w.text = "{";
  put_field(w, "creator", quoted("netlist_canon"));
  put_list(w, "modules", "{}", [&] {
    for (const Module& m : modules) put_module(w, m);
  });
  write_file(out, w.text + "\n}\n");
}

// The cells of each round: label, type, name, source location.
using Rounds = std::map<int, vector<vector<string>>>;

Rounds read_rounds(const string& path) {
  std::ifstream f(path);
  if (!f) fail("cannot read " + path);
  Rounds rounds;
  for (string line; std::getline(f, line);) {
    vector<string> fields;
    std::istringstream s(line + "\t");
    for (string field; std::getline(s, field, '\t');) fields.push_back(field);
    if (fields.size() != 5) fail("not a --rounds file: " + path);
    rounds[std::stoi(fields[0])].push_back({fields.begin() + 1, fields.end()});
  }
  return rounds;
}

void diff(const string& path_a, const string& path_b) {
  Rounds a = read_rounds(path_a), b = read_rounds(path_b);
  for (const auto& [round, cells_a] : a) {
    const auto& cells_b = b[round];
    std::map<string, int> surplus;  // how many more cells of A have this label
    for (const auto& c : cells_a) surplus[c[0]]++;
    for (const auto& c : cells_b) surplus[c[0]]--;
    string list;
    auto only = [&](const char* side, const vector<vector<string>>& cells, int sign) {
      int n = 0;
      for (const auto& c : cells)
        if (surplus[c[0]] * sign > 0 && ++n <= 12) list += string("  ") + side + " " + c[1] + " " + c[3] + "\n";
      return n;
    };
    const int only_a = only("A", cells_a, 1), only_b = only("B", cells_b, -1);
    std::printf("round %d: %d cells only in A, %d only in B\n%s", round, only_a, only_b, list.c_str());
    if (only_a || only_b) return;
  }
}

}  // namespace

int main(int argc, char** argv) {
  const vector<string> args(argv + 1, argv + argc);
  if (args.size() == 3 && args[0] == "diff") {
    diff(args[1], args[2]);
    return 0;
  }
  string labels_path, rounds_path;
  int rounds = 0;
  size_t i = 2;
  for (; i < args.size(); i++) {
    if (args[i] == "--labels" && i + 1 < args.size()) {
      labels_path = args[++i];
    } else if (args[i] == "--rounds" && i + 2 < args.size()) {
      rounds = std::atoi(args[++i].c_str());
      rounds_path = args[++i];
    } else {
      break;
    }
  }
  if (args.size() < 2 || i < args.size())
    fail("usage: netlist_canon IN.json OUT.json [--labels FILE] [--rounds K FILE] | diff A.rounds B.rounds");
  canon(args[0], args[1], labels_path, rounds, rounds_path);
  return 0;
}
