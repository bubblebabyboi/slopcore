// Random programs for the core (docs/VERIFICATION.md, "Our own random
// programs").
#ifndef SLOP_RANDOM_PROGRAMS_H_
#define SLOP_RANDOM_PROGRAMS_H_

#include <array>
#include <cstdint>
#include <map>
#include <string>
#include <vector>

// Whether the core has the vector unit (vector=0 or 1). If not, all vector instructions and
// CSRs are reserved encodings; the programs still have some, and they must trap.
inline bool has_vectors = true;

// All that a core can have. For the assembler alone: GCC 13 does not know some.
inline const char kMarch[] =
    " -mabi=lp64 -march=rv64gcv"
    " -Wa,-march=rv64gcv_zba_zbb_zbc_zbs_zbkb_zbkc_zbkx_zkne_zknd_zknh_zicond_zcb";

// Assembly programs, the same for the same seed.
// Fills the window of an out-of-order core. device: it uses the test device
// of core_tb and may be interrupted by a timer at any time.
std::string GenerateWindow(uint64_t seed, bool device);
// Every instruction, in every mode, with page tables, PMP, traps and
// interrupts that software makes pending.
std::string GenerateIsa(uint64_t seed);
// The instructions GenerateIsa() draws from, as the disassembler names them,
// and the CSRs it reads and writes.
std::vector<std::string> IsaInstructions();

// Whether an instruction would be one of the vector unit, or use one of its CSRs.
bool OfVectors(uint32_t insn);
// Whether no such instruction exists on this core, so that it must trap. Of
// vector instructions only what does not depend on vtype and the registers.
bool Reserved(uint32_t insn);
struct ReservedKind {
  std::string name;
  uint32_t bits, open;  // open: these bits may have any value, if the instruction stays reserved
  bool near = false;    // a vector instruction, but for one field
};
const std::vector<ReservedKind>& ReservedKinds();

// What one instruction did, or a trap that was taken.
struct Step {
  bool trap = false;
  int priv = -1;  // -1: unknown (Spike does not print it for a trap)
  uint64_t pc = 0;
  uint32_t insn = 0;
  std::map<int, uint64_t> x, f, csr;             // registers written
  std::map<int, std::string> v;                  // 128 hex digits
  std::vector<std::array<uint64_t, 3>> stores;   // address, bytes, data
  uint64_t cause = 0, tval = 0;
};
using Run = std::vector<Step>;

// Both read up to the endless loop at the end of a program and say in
// `ended` whether it was reached. timer: leave out what the timer adds.
// keep_end includes the first retired jump of the exit loop for validation.
Run ReadCore(const std::string& path, bool timer, bool* ended, bool keep_end = false);   // +slop_trace
Run ReadSpike(const std::string& path, bool* ended, bool keep_end = false);  // -l --log-commits
// Expected exceptions in a fixed directed test. priv is the executing mode,
// even when MPRV makes a load or store use another mode's permissions.
struct TrapCount {
  int priv;
  uint64_t cause;
  unsigned count = 1, extra_vector = 0;
};
// Require entry, every expected trap and the final passing store to this
// ELF's tohost. Spike omits trap privilege, so sum each cause across modes.
std::string CheckDirected(const Run& run, uint64_t tohost, const std::vector<TrapCount>& traps, bool spike = false);
// The first difference in words, empty if there is none. Spike logs CSRs that
// change on the side too, so with it only those that both log must agree.
std::string Compare(const Run& want, const Run& got, bool spike);

using Counts = std::map<std::string, uint64_t>;

// How often the situations came up that are hard for an out-of-order core.
// Empty if the core model cannot read the trace.
extern const char kLongest[];  // this one is a maximum, not a sum
Counts Measure(const std::string& elf, const std::string& trace, const std::string& packed);

// What the programs reached: instructions, and situations such as a page
// fault that S-mode takes from U-mode.
struct Coverage {
  std::map<uint64_t, uint64_t> words;  // instruction, for vector ones with vtype << 32
  Counts situations;
};
void Cover(const Run& run, Coverage* coverage);
void Add(const Coverage& from, Coverage* to);
// All of it by name. The disassembler names the instructions; `files` is a
// path for its input and output. Empty if that fails.
Counts Name(const Coverage& coverage, const std::string& gcc, const std::string& files);
// The situations that the programs of GenerateIsa() must reach.
std::vector<std::string> MustHappen();

#endif  // SLOP_RANDOM_PROGRAMS_H_
