// Branch predictors of the core model (docs/CORE_MODEL.md).
#ifndef SLOP_CORE_MODEL_PREDICTOR_H_
#define SLOP_CORE_MODEL_PREDICTOR_H_

#include <cstdint>
#include <string>
#include <vector>

#include "bpred.h"
#include "jpred.h"
#include "trace.h"

struct PredictorConfig {
  // perfect, counters:N, gshare:N, tage:N (4 tagged tables of N, 6 to 128
  // branches of history), tagebig:N (6 tables, 5 to 200) or ahead4:N+early, the
  // predictor of rtl/core/slop_bpred.sv: 4 tables of N, 6 to 130 branches of history, and
  // N rows of 4 counters for what they do not know, all looked up early. ahead:N+early has
  // 2 tables, 11 and 64 branches, as before #171. ahead:N has 64
  // counters by the address of the branch instead of the rows, as before #328, and
  // ahead:N+M has M of them, read in the cycle of the guess, which block RAM cannot do.
  std::string direction = "ahead4:8192+early";
  // Indirect jumps: 0 not predicted, 1 last target, 2 path history, no limits
  // of a real circuit, 3 rtl/core/slop_jpred.sv.
  int indirect = 3;
  int returns = 8;   // return stack entries
};

struct TaggedEntry {
  int16_t tag = -1;
  int8_t counter = 0;  // -4..3, taken if >= 0
  uint8_t useful = 0;
};

struct Predictor {
  enum Kind { kPerfect, kCounters, kGshare, kTage, kAhead } kind;
  int indirect;
  std::vector<int8_t> base;                       // two-bit counters, 0..3
  std::vector<std::vector<TaggedEntry>> tables;   // TAGE
  std::vector<int> lengths;                       // history bits of each table
  int8_t distrust = 0;                            // new entries guess worse than
                                                  // the next table if >= 0 (-8..7)
  std::vector<uint8_t> history;                   // newest last
  uint64_t recent = 0;                            // newest 64 outcomes (gshare)
  std::vector<uint64_t> stack;                    // return stack, circular
  size_t top = 0;
  struct Target { uint64_t pc = ~UINT64_C(0), to = 0; };
  std::vector<Target> last, near_path, far_path;  // indirect jumps
  uint64_t path = 0;                              // hash of recent indirect targets
  Bpred ahead;                                    // kAhead
  Jpred jumps;                                    // indirect == 3
};

// What a guess was based on; training needs the same entries later.
struct Guess {
  bool wrong = false;
  bool taken = false;
  int8_t provider = -1;
  bool provider_taken = false, other_taken = false;
  bool fresh = false;  // the entry has not been right often enough yet
  bool btb_lookup = false, btb_miss = false;  // observed by out-of-order fetch
  uint32_t base;      // index of the two-bit counter; ahead: number of the branch
  uint32_t index[6];  // and of the entries in the history tables
  int16_t tag[6];
};

Predictor MakePredictor(const PredictorConfig& cfg);
// Guesses x at fetch. Histories and the return stack continue with what
// really happened: a wrong path is flushed and they are restored.
Guess Predict(Predictor* p, const Inst& x);
// Whether fetch would leave the straight line at x now. Changes nothing.
// `second`: another branch comes before it in the same cycle.
bool LooksTaken(const Predictor& p, const Inst& x, bool second = false);
// Trains the direction tables, when the branch executes or retires.
void Train(Predictor* p, const Inst& x, const Guess& g);

#endif  // SLOP_CORE_MODEL_PREDICTOR_H_
