// What the programs that write directed tests (gen_*.cpp) share. Each of them
// prints one assembly file; sim/Makefile builds and runs them.
#ifndef SLOP_CORE_TESTS_GEN_H_
#define SLOP_CORE_TESTS_GEN_H_

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

using std::string;
using Code = std::vector<string>;  // instructions, some with a label in front

template <class... T>
string cat(const T&... part) {
  std::ostringstream s;
  (s << ... << part);
  return s.str();
}

// The core has the vector unit (SLOP_VECTOR). Each program takes it as its first
// argument, 0 or 1, and writes no vector instruction with 0.
inline bool vectors;
inline bool is_vector(const Code& code) {
  for (const string& insn : code)
    if (insn[0] == 'v') return true;
  return false;
}
inline const char* enable_vectors() { return vectors ? "    .option arch, +v\n" : ""; }

// Prints one line.
template <class... T>
void out(const T&... part) {
  (std::cout << ... << part) << '\n';
}

inline string hex(uint64_t v) {
  std::ostringstream s;
  s << "0x" << std::hex << v;
  return s.str();
}

// The text with values put in for names such as {u}.
inline string fill(string text, const std::vector<std::pair<string, string>>& values) {
  for (const auto& [name, value] : values)
    for (size_t at; (at = text.find(name)) != string::npos;) text.replace(at, name.size(), value);
  return text;
}

#endif  // SLOP_CORE_TESTS_GEN_H_
