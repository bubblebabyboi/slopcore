// Instruction traces for the core model (docs/CORE_MODEL.md).
#ifndef SLOP_CORE_MODEL_TRACE_H_
#define SLOP_CORE_MODEL_TRACE_H_

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

// What an instruction needs from the pipeline.
enum Class : uint8_t {
  kAlu,     // plain ALU: may go to the second lane of today's core
  kBext,    // bit manipulation, Zicond, scalar crypto
  kMul,     // MUL, MULW
  kMulh,    // high half
  kDiv,
  kLoad,    // integer and FP
  kStore,
  kBranch,
  kJal,
  kJalr,
  kAmo,     // AMO, LR, SC
  kFp,      // FPU operation
  kCsr,
  kSystem,  // xRET, SFENCE, FENCE.I: the pipeline restarts behind it
  kFence,   // FENCE, WFI, ECALL and other instructions that only wait
  kVector,  // out of scope: replayed with the time the RTL took
  kClasses
};

// One record of a trace file, as `core-model pack` writes it.
struct Record {
  uint64_t pc;
  uint64_t aux;   // memory access: address. DIV: cycles in EX. CSR: rs1's value.
                  // SFENCE.VMA, only from QEMU: [26:0] page number, [47:32] ASID
  uint32_t insn;  // 16-bit instructions as they are in memory
  uint32_t info;  // [23:0] cycles since the previous record retired in the RTL
                  // [25:24] privilege  [26] a trap was taken before it
                  // [27] no instruction: from now on the 4 KiB page `pc` is
                  // at the physical address `aux`. A user page has its ASID
                  // above bit 40 (traces from QEMU)
};
constexpr uint32_t kTrapRecord = 1u << 26, kPageRecord = 1u << 27;
extern const char kTraceHeader[];  // starts the first line of a trace file

struct Inst {
  uint64_t pc, next;  // next: address of the instruction that ran after it
  uint64_t aux;
  uint64_t rtl;       // cycle it retired in, RTL
  uint32_t insn;
  uint8_t cls, len, size, priv;
  uint8_t rd, rs1, rs2, rs3;  // x1-x31: 1-31, f0-f31: 32-63, 0: none
  bool taken;                 // next is not the following address
  bool call, ret;             // pushes / pops the return stack
  bool trap;                  // a trap was taken before it
  bool io;                    // access outside cacheable memory
  bool covered;               // load: `store` wrote all of its bytes
  uint32_t store;             // load: how many instructions ago the last store
                              // to one of its bytes was, 0: none near
};

// A measured part of a trace: records [first, last).
struct Region {
  std::string name;
  size_t first, last;
};

struct Trace {
  std::string name;
  std::vector<Inst> insts;
  std::vector<Region> regions;  // between slop_perf_begin and _end
  bool marked = false;          // false: no such marks, one region
};

Inst Decode(uint64_t pc, uint32_t insn);
inline bool Jumps(const Inst& x) {  // the code goes on somewhere else, without a trap
  return x.cls == kJal || x.cls == kJalr || (x.cls == kBranch && x.taken);
}
int64_t ImmOf(uint32_t insn);       // offset of a load or store
int64_t BranchOffset(uint32_t insn);
inline bool IsSfence(uint32_t insn) { return (insn & 0xfe007fff) == 0x12000073; }
// A CSR instruction that sets or clears bits given by x0 or 0 only reads.
inline bool WritesCsr(const Inst& x) {
  return x.cls == kCsr && ((x.insn >> 12 & 3) == 1 || (x.insn >> 15 & 31) != 0);
}
inline bool WritesSatp(const Inst& x) { return WritesCsr(x) && x.insn >> 20 == 0x180; }
int DivCycles(uint32_t insn, uint64_t a, uint64_t b);

// Simulator text (+slop_trace) on `in` to a trace file on `out`: skips
// `skip` instructions, then keeps `count` (0: all). `names` are those of
// the regions, separated by spaces, and go into the first line of the file.
// Returns how many it kept, 0 if the decoder disagrees with a store's address.
uint64_t Pack(FILE* in, FILE* out, const std::string& names, uint64_t skip, uint64_t count);

// A trace file (.gz through gzip), read record by record.
struct TraceFile {
  FILE* file;
  bool pipe;
  std::string names;  // of the regions, separated by spaces
};
TraceFile OpenTrace(const std::string& path);  // ends the program if it is none
bool Read(TraceFile* t, Record* r);
void Close(TraceFile* t);
int PerfMark(const Record& r);  // slop_perf_begin 1, slop_perf_end 2, others 0

// Reads a whole trace file, instructions only. Without perf markers there is one
// region, which starts after a quarter of the trace.
// A replay comparison needs exactly one complete region numbered zero,
// delimited by the two markers in restore.S. Never infer one from a cut.
Trace LoadTrace(const std::string& path, bool replay = false);
void SaveTrace(const Trace& t, size_t first, size_t count, FILE* out);
// Fills in what an instruction needs to know about the ones around it.
void Link(Trace* t);

#endif  // SLOP_CORE_MODEL_TRACE_H_
