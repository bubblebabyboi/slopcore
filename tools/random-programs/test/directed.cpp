// Offline fixtures for spike-directed. No simulator or cross compiler needed.
#include <cstdio>
#include <fstream>

#include "../programs.h"

int main(int argc, char** argv) {
  if (argc != 2) return 2;
  const uint64_t tohost = 0x80001000;
  const char* file = argv[1];
  // A short synthetic trace. The two retirements in cycle 15 must stay in order.
  std::ofstream(file) <<
      "I 15 3 0000000080000000 00001397 x7=0000000080001000\n"
      "I 15 3 0000000080000004 00100313 x6=0000000000000001\n"
      "E 20 3 0000000080000008 0000000000000004 0000000080001001\n"
      "I 30 3 0000000080000010 0063b023 m0000000080001000:8=0000000000000001\n"
      "I 31 3 0000000080000014 0000006f\n";
  bool core_end, spike_end, legacy_end;
  const Run core = ReadCore(file, false, &core_end, true);
  if (ReadCore(file, false, &legacy_end).size() != 4 || !legacy_end) return 1;
  std::ofstream(file) <<
      "core   0: 3 0x0000000000001010 (0x00028067)\n"
      "core   0: 3 0x0000000080000000 (0x00001397) x7  0x0000000080001000\n"
      "core   0: 3 0x0000000080000004 (0x00100313) x6  0x0000000000000001\n"
      "core   0: exception trap_load_address_misaligned, epc 0x0000000080000008\n"
      "core   0:           tval 0x0000000080001001\n"
      "core   0: 3 0x0000000080000010 (0x0063b023) mem 0x0000000080001000 0x0000000000000001\n"
      "core   0: 3 0x0000000080000014 (0x0000006f)\n";
  const Run spike = ReadSpike(file, &spike_end, true);
  if (ReadSpike(file, &legacy_end).size() != 4 || !legacy_end) return 1;
  std::remove(file);
  const std::vector<TrapCount> single = {{3, 4}};
  if (!core_end || !spike_end || core.size() != 5 || !Compare(core, spike, true).empty() ||
      !CheckDirected(core, tohost, single).empty() || !CheckDirected(spike, tohost, single, true).empty()) return 1;

  // Both cores log the mode at the exception. Spike omits it.
  Run wrong_mode = core;
  wrong_mode[2].priv = 1;
  if (Compare(core, wrong_mode, false).empty() || !Compare(wrong_mode, spike, true).empty() ||
      CheckDirected(wrong_mode, tohost, single).empty() || CheckDirected(core, tohost, {{3, 6}}).empty()) return 1;

  // The same cause in two modes, as in the S- and M-mode PMP fetch tests.
  // A skipped path or duplicate trap must fail even with a passing verdict.
  const std::vector<TrapCount> mixed = {{3, 4}, {1, 4}};
  Run two = core, spike_two = spike;
  two.insert(two.begin() + 2, wrong_mode[2]);
  spike_two.insert(spike_two.begin() + 2, spike[2]);
  if (!CheckDirected(two, tohost, mixed).empty() || !CheckDirected(spike_two, tohost, mixed, true).empty() ||
      CheckDirected(two, tohost, single).empty() || CheckDirected(core, tohost, mixed).empty() ||
      CheckDirected(spike, tohost, mixed, true).empty()) return 1;
  two[2].priv = 3;
  if (CheckDirected(two, tohost, mixed).empty()) return 1;
  const std::vector<TrapCount> optional = {{3, 4, 1, 1}};
  has_vectors = false;
  if (!CheckDirected(core, tohost, optional).empty() || CheckDirected(two, tohost, optional).empty()) return 1;
  has_vectors = true;
  if (CheckDirected(core, tohost, optional).empty() || !CheckDirected(two, tohost, optional).empty()) return 1;

  // Identical but incomplete traces, or two matching failures, must still fail.
  if (CheckDirected({}, tohost, single).empty() || CheckDirected(core, tohost + 8, single).empty()) return 1;
  for (size_t i : {0, 2, 3, 4}) {
    Run bad = core;
    bad.erase(bad.begin() + i);
    if (CheckDirected(bad, tohost, single).empty()) return 1;
  }
  Run bad = core;
  bad.push_back(core.back());
  if (CheckDirected(bad, tohost, single).empty()) return 1;
  bad = core;
  bad[3].stores[0][2] = 3;
  if (CheckDirected(bad, tohost, single).empty()) return 1;
  bad = core;
  bad.back().pc += 4;
  if (CheckDirected(bad, tohost, single).empty()) return 1;
  bad = core;
  bad.back().insn = 0xa001;  // compressed self-jump is valid too
  if (!CheckDirected(bad, tohost, single).empty()) return 1;
  bad.back().x[1] = 0x1234;
  if (CheckDirected(bad, tohost, single).empty()) return 1;

  // The right HTIF verdict is insufficient if anything before it differed.
  bad = core;
  bad[1].x[6] ^= 1;
  if (Compare(bad, spike, true).empty()) return 1;
  bad = core;
  bad[2].tval ^= 1;
  if (Compare(bad, spike, true).empty()) return 1;
  bad = core;
  bad.erase(bad.begin() + 1);
  if (Compare(bad, spike, true).empty()) return 1;
  bad = core;
  bad[1].v[32] = std::string(128, '0');
  if (Compare(bad, spike, true).empty()) return 1;
  std::puts("Directed Spike trace fixtures passed");
}
