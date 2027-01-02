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
#include <fcntl.h>
#include <fnmatch.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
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

extern char** environ;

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
  bool apart = false;         // in the step one question for each fact and promise,
                              // if one for all of them takes too long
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
    {"l2cache",
     {"rtl/fpga/slop_l2_ram.sv", "rtl/fpga/slop_l2cache.sv"},
     {},
     {"", "-G KIB=1024 -G WAYS=8", "-G KIB=4096 -G WAYS=8 -G LAT=3", "-G KIB=8192 -G WAYS=16 -G LAT=4",
      "-G PREFETCH=0", "-G PREFETCH=0 -G KIB=1024 -G WAYS=8",
      "-G PREFETCH=0 -G KIB=4096 -G WAYS=8 -G LAT=3", "-G PREFETCH=0 -G KIB=8192 -G WAYS=16 -G LAT=4"},
     40,
     false,
     {{"a line is requested one set too far", "m_req_addr_o = r_addr_q;", "m_req_addr_o = r_addr_q + 64'd64;", true},
      {"a hint crosses a page", "wish_q <= !(&r_addr_q[11:6]);", "wish_q <= 1'b1;", true},
      {"a speculative fill reaches the core", "&& !background && m_rsp_valid_i", "&& m_rsp_valid_i", true},
      {"a competing demand cannot drop a hint", "closing || s_req_valid_i || !clean_read", "closing || !clean_read", true},
      {"a fill goes to the next slot", "fill_at_q <= places_q[first_q]", "fill_at_q <= places_q[free_q]", true},
      {"an older read in the same set is ignored", "same_set_q <= same_set;", "same_set_q <= 1'b0;", true},
      {"the same set is used one cycle too soon", "!same_set_q && !(&valid_q)", "!same_set && !(&valid_q)", true},
      {"a fill drops a word", "fill_q <= {m_rsp_rdata_i, fill_q[511:64]}", "fill_q <= {m_rsp_rdata_i, fill_q[511:128], 64'b0}", true},
      {"a fill is never installed", "install_q <= pop;", "install_q <= 1'b0;", true},
      {"a fill writes only the low word", "install_q ? '1 : data_we", "install_q ? 64'd255 : data_we", true},
      {"a new read gets in during a flush", "(state_q == S_IDLE) && !closing", "(state_q == S_IDLE)", true},
      {"the flush begins while reads are still open", "closing && !pending && !install_q", "closing", true},
      {"a memory beat does not reach the L1", "((state_q == S_FILL) || pending) ? m_rsp_rdata_i", "(state_q == S_FILL) ? m_rsp_rdata_i", true}}},
    {"bus_arb",
     {"rtl/core/slop_bus_arb.sv"},
     {"fv_mbus.sv"},
     {""},
     12,
     true,
     {{"an offered beat makes way for the other cache", "sel = hold_q ? hold_sel_q : m1_req_valid_i", "sel = m1_req_valid_i"},
      {"a request goes between the beats of a written line when the cache pauses", "if (req_valid_o) hold_q <= ", "hold_q <= req_valid_o && "},
      {"or when a beat was taken at once", "!(req_ready_i && req_last_o)", "!req_ready_i"},
      {"the instruction cache hears every answer", "rsp_valid_i && !owner_q[0]", "rsp_valid_i"},
      {"an answer goes to the cache that asks now", "rsp_valid_i && owner_q[0]", "rsp_valid_i && sel"},
      {"the owners stay in their places when an answer is over", "done ? owner_q >> 1 : owner_q", "owner_q"},
      {"a request is over after the first beat of its answer", "done = rsp_valid_i && rsp_last_i", "done = rsp_valid_i"},
      {"a single beat goes beside a line that is read", "&& (line || !open_q[0]);", ";"},
      {"a line goes beside a single beat", " && !alone_q &&", " &&"},
      {"the bus waits for an answer to a written line", "&& !(req_write_o && line);", ";"},
      {"there is room for three", "taken && ((k == 0)", "taken && (k != 3) && ((k == 0)"}}},
    {"icache",
     {"rtl/core/slop_cache_pkg.sv", "rtl/core/slop_sram_sp.sv", "rtl/core/slop_icache.sv"},
     {"fv_mbus.sv"},
     {"", "-G LINE_BYTES=64 -D SLOP_FPGA_TIMING", "-D SLOP_SRAM_OREG"},
     16,
     true,
     {{"a speculative read reaches a device", "req_cacheable || !req_spec_i", "1'b1"},
      {"a wrong half of a device is read", "? 8'hF0 : 8'h0F", "? 8'h0F : 8'hF0"},
      {"a second fetch is taken on a miss", "req_ready_o = hit && req_cacheable", "req_ready_o = req_cacheable"},
      {"a request is sent without a fetch", "bus_req_valid_o = 1'b0;", "bus_req_valid_o = 1'b1;"},
      {"a line read starts at the wrong word", "OFF_W'(0)};", "OFF_W'(8)};"},
      {"a narrow response is marked wide", "rsp_wide_o = (state_q != S_UNC_DONE)", "rsp_wide_o = 1'b1"},
      {"an uncached fetch gives the wrong data", "unc_rdata_q <= bus_rsp_rdata_i", "unc_rdata_q <= ~bus_rsp_rdata_i"},
      {"a fence lets a partial refill survive", "&& !fill_kill_q;", ";"},
      {"a fence leaves the old valid bits", "if (inval_i) begin", "if (1'b0) begin"},
      {"a hit returns the wrong data", "? unc_rdata_q : hit_rdata", "? unc_rdata_q : ~hit_rdata"},
      {"a beat goes to the wrong place", "data_addr = {r_idx, cnt_q}", "data_addr = {r_idx, ~cnt_q}"}}},
    {"dcache",
     {"rtl/core/slop_cache_pkg.sv", "rtl/core/slop_sram_sp.sv", "rtl/core/slop_dcache.sv"},
     {"fv_mbus.sv"},
     {"", "-G LANE=7 -D SLOP_FPGA_TIMING", "-G LANE=2 -G READ_FIRST=0"},
     24,
     true,
     {{"a load gets bytes that the store in the buffer did not write",
       "(sb_da_q == da_q)) ? sb_be_q", "(sb_da_q == da_q)) ? 8'hFF"},
      {"a load gets the bytes of the store in the buffer from another line",
       "sb_lanes[b] && (sb_tag_q == lk_tag)", "sb_lanes[b]"},
      {"a look-ahead counts for the other half of the line",
       "(da_q == {f_idx(req_addr_i), f_beat(req_addr_i)})",
       "(da_q[DA_W-1:BW] == f_idx(req_addr_i))"},
      {"a look-ahead counts although the buffered store took the port",
       "pre_take && pre_load_i && !sb_drain", "pre_take && pre_load_i"},
      {"a store that hits at once does not mark its line", "(lk_op == DOP_STORE)) dirty_q",
       "(lk_op == DOP_STORE) && !lk_fast) dirty_q"},
      {"the store in the buffer misses the line that has to go",
       "sb_drain = sb_valid_q;  // the victim may hold the store", "sb_drain = 1'b0;", true},
      {"a dirty line is dropped when the look-ahead found the miss", "vdirty_q <= vdirty;",
       "vdirty_q <= vdirty && !lk_fast;", true},
      {"the last word of the old line does not reach the buffer",
       "(state_q == S_FILL) || (state_q == S_REPLAY))))", "(state_q == S_FILL))))", true},
      {"the next request comes between the beats of the old line",
       "if (beat_last) buf_q <= B_EMPTY;", "buf_q <= B_EMPTY;", true},
      {"a device access does not wait for the write-back before it",
       "requests above wait.\n    if (!buf_empty) begin", "requests above wait.\n    if (!buf_empty && (state_q != S_UNC_REQ)) begin", true},
      {"FENCE.I does not wait for the write-back before it",
       "(state_q == S_CLEAN) && buf_empty && !sc_dirty", "(state_q == S_CLEAN) && !sc_dirty", true},
      {"a device access is answered from the cache", "req_valid_i && e_match && req_cacheable",
       "req_valid_i && e_match"},
      {"FENCE.I leaves out a set", "sc_last = (lk_idx == IDX_W'(SETS - 1))", "sc_last = 1'b1"},
      {"FENCE.I writes back only one line of a set", "wrote_back && (victim_q == WAY_W'(w))",
       "wrote_back", true}}},
    // First with short histories, then with two small tables and as in the core. The large
    // tables start with anything: loops for their start values are too long for Yosys.
    {"bpred",
     {"rtl/core/slop_bpred.sv"},
     {},
     {"-G IW=5 -G SHORT=1", "-G IW=5 -G TABLES=2", "-G IW=13 -D SLOP_RANDOM_TABLES"},
     12,
     false,
     {{"a branch that a trap removes keeps its number", "keep = trap_i ? mem_q : ex_q", "keep = ex_q"},
      {"a guess before the lookup is done", "have1 = !wait_q[1] && guess1[1]", "have1 = guess1[1]"},
      {"the history keeps directions of the wrong path", "h0_q <= back.h0",
       "h0_q <= h0[HD-2:0]"},
      {"training changes the entry of the next branch", "train_no_q <= mem_q;",
       "train_no_q <= keep;"},
      {"the counters of the branch that is looked up learn", "learn_row_q <= index_rd[TABLES];",
       "learn_row_q <= raddr[TABLES];"},
      {"what the tables know is that of the branch before", "old_seen = seen_ram[mem_q]",
       "old_seen = seen_ram[train_no_q]"},
      {"after a wrong guess all folded tables get the same history", "fi: old_fi_q", "fi: {FOLDED{old_fi_q[0]}}", true},
      {"the direction that leaves a long history is a wrong one", "old_q[H - (k % (BRANCHES + 1))]",
       "old_q[H - 1 - (k % (BRANCHES + 1))]", true}}},
    {"bpred_16",
     {"rtl/core/slop_bpred.sv"},
     {},
     {"-G IW=5 -G SHORT=1"},
     12,
     false,
     {{"a wrong guess goes back to the branch behind it", "keep = trap_i ? mem_q : wrong.no",
       "keep = trap_i ? mem_q : wrong.no + num_t'(1)"},
      {"a branch during replay displaces the older block's address", "moved_q && !busy_o", "moved_q"},
      {"behind a JALR the history gets a direction", "found = !trap_i && wrong.branch", "found = !trap_i"},
      {"behind a JALR one number is left out", "more(wrong.no, wrong.branch)", "more(wrong.no, 1'b1)"},
      {"a branch trains with the wrong guess", "old_taken = oldest.taken ^ commit_wrong_i", "old_taken = oldest.taken"},
      {"after a wrong guess the history of the next block counts", "back = hist_ram[block_q - num_t'(1)]",
       "back = hist_ram[block_q]"},
      {"behind a JALR the last direction is that of the wrong path", "wrong.branch ? taken_i : wrong.dir",
       "wrong.branch ? taken_i : dirs_q[0]"},
      {"the counter of another address learns", "old_pc = oldest.pc", "old_pc = no_pc_i"},
      {"every JALR counts as a branch", "retire = commit_i && oldest.branch", "retire = commit_i"},
      {"the counter for the two directions the other way round learns",
       "{train_before_q, train_after_q};", "{train_after_q, train_before_q};"}},
     {"-G IW=5 -G TABLES=2", "-G IW=13 -D SLOP_RANDOM_TABLES"},
     true},
    {"jpred",
     {"rtl/core/slop_jpred.sv"},
     {},
     {""},
     16,
     false,
     {{"an entry counts for every level", "== {level_q, writes_q, at_q.tag[K]}",
       "== {entry_q.owner.level, writes_q, at_q.tag[K]}"},
      {"an entry counts after a write to satp", "== {level_q, writes_q, at_q.tag[K]}",
       "== {level_q, entry_q.owner.writes, at_q.tag[K]}"},
      {"the rows are not cleared when the number of writes comes back", "row_q <= wraps ? '0 :", "row_q <=", true},
      {"old entries count in the cycle in which the number comes back", "blind_q <= clears || wraps",
       "blind_q <= clears", true},
      {"old entries count while the rows are cleared", "!blind_q && ({entry_q", "({entry_q", true},
      {"the last row is not cleared", "assign clears = !row_q[IW]", "assign clears = !row_q[IW] && !(&row_q[IW-1:0])"},
      {"all levels have one return stack", "if (put) stack_ram[{level_q, put_at}]", "if (put) stack_ram[{2'd3, put_at}]"},
      {"a write to satp leaves the return stack", "if (satp_q || ((i / 8) == 2))", "if ((i / 8) == 2)"},
      {"a call that has just moved survives the write", "<= {put && !satp_q,", "<= {put,"},
      {"a call of another level stays in the ring", "{from.newest.in_ring, from.top} = {1'b0, top_q[priv_i]}",
       "from.top = top_q[priv_i]"},
      {"calls of another level move to the stack of this one", "moved_q <= fresh ? old_q.next :", "moved_q <="}},
     {},
     true},
    {"tlb2",
     {"rtl/core/slop_tlb2.sv"},
     {},
     {"-G SETS=2", "-G SETS=512"},
     20,
     false,
     {{"one way is never cleared", "if (we_q[w]) ram", "if (we_q[w] && !((w == 3) && (&we_q))) ram"},
      {"another address space finds the page", "(out_q[w].asid == asid_i)", "1'b1"},
      {"every page counts as global", "found.d, 1'b1, found.g", "found.d, 1'b1, 1'b1"},
      {"a store uses a page without D", "(out_q[w].d || !write_i)", "1'b1"},
      {"an old page without D stays", "end else if ((|match) && !hit_o) begin",
       "end else if (1'b0) begin", true},
      {"the size of a page is not compared", "(out_q[w].size == size)", "1'b1"},
      {"a page of 2 MiB comes in as one of 4 KiB", "(put_level_i == 2'd1) ? P2M : P4K", "P4K"},
      {"a page of 1 GiB comes in", "(put_level_i != 2'd2) ? 4'd1", "1'b1 ? 4'd1"},
      {"a lookup uses sets that are still to be cleared", "on_q <= !sweep_q", "on_q <= 1'b1"},
      {"the last set is not cleared", "we_q <= (set_q == '1) ? 4'd0",
       "we_q <= (set_q >= set_t'(SETS - 2)) ? 4'd0", true},
      {"SFENCE.VMA for an address forgets pages of 2 MiB", "(clear_q == 2'd2) ? P2M : P64K",
       "P64K"},
      {"two SFENCE.VMA one after another: the second one is lost",
       "(!flush_one_i || (clear_q != 2'd0))", "!flush_one_i"},
      {"a lookup starts while its set is being written", "busy_o = (we_q != 4'd0) && !sweep_q",
       "busy_o = 1'b0"},
      {"the tag is one bit short", "(out_q[w].tag == page_q[26:IW])",
       "(out_q[w].tag[25-IW:0] == page_q[25:IW])"},
      {"two pages that fit are mixed", "fits & ~{fits[2] || fits[1] || fits[0], fits[1] || fits[0], fits[0], 1'b0}", "fits", true}}},
    // The joint induction query hit the CI deadline at DW=64. Prove the
    // same six obligations separately within the same per-width budget.
    {"axi_memeng",
     {"rtl/fpga/slop_axi_memeng.sv"},
     {},
     {"", "-G DW=64", "-G DW=128", "-G DW=256"},
     8,
     false,
     {{"one bit per byte goes unchecked", "m_axi_rdata[8*i +: 8] != expected[8*i +: 8]", "m_axi_rdata[8*i +: 7] != expected[8*i +: 7]"},
      {"a later error replaces the first", "if (mism_q == 32'd0) fail_addr_q", "if (1'b1) fail_addr_q", true}},
     {},
     true},
    {"mbus_axi4",
     {"rtl/fpga/slop_mbus_axi4.sv"},
     {},
     {"-G DW=128 -G LANE=7", "-G DW=64", "-G DW=512 -G LANE=5", "-G DW=256 -G LANE=3"},
     30,
     true,
     {{"a read of a line does not wait for its write", "(open_line_q[i] == req_addr_i[17:6])", "1'b0", true},
      {"a read waits only for the oldest write", "near[i] = left[i] &&",
       "near[i] = left[i] && (oldest_q == place_t'(i)) &&", true},
      {"a single read does not wait for the lines before it", "(!req_line || (open_line_q[i]", "((open_line_q[i]", true},
      {"what a read waits for depends on the request behind it", "wait_q <= wait_q & left;", "wait_q <= near;", true},
      {"idle although a write is open", "&& !ack_q && (open_q == '0) &&", "&& !ack_q &&", true},
      {"idle although a read is open", "(open_q == '0) && !answering;", "(open_q == '0);", true},
      {"idle although the last words of a read are to come", "(reads_q != '0) || here_q;", "(reads_q != '0);", true},
      {"a fifth write is taken", "req_write_i ? (&open_q) || awvalid_q", "req_write_i ? awvalid_q", true},
      {"a fifth read is taken", "reads_q[OPEN_W] || arvalid_q)", "arvalid_q)", true},
      {"the next read takes the place of an AR that waits", "reads_q[OPEN_W] || arvalid_q)", "reads_q[OPEN_W])", true},
      {"the zeros of a read come before the answers it has to wait for", "zeros_q <= drained &&", "zeros_q <=", true},
      {"a written line takes the place of an AR that waits", "        end else begin\n          araddr_q <=",
       "        end\n        begin\n          araddr_q <=", true},
      {"the first address behind the window counts as inside", "req_addr_i} < MEM_END", "req_addr_i} <= MEM_END", true},
      {"the next write takes the place of an AW that waits", "(&open_q) || awvalid_q || wvalid_q", "(&open_q) || wvalid_q", true},
      {"the next write takes the place of a W that waits", "(&open_q) || awvalid_q || wvalid_q", "(&open_q) || awvalid_q", true},
      {"a single write is acked before its B", "(st_q == S_WB && open_q == '0)", "(st_q == S_WB)", true},
      {"a line outside of the window is acked", "ack_q <= !req_line;", "ack_q <= req_last_i;", true},
      {"the error of a write is reported for the next one", "txn_ram[{1'b0, oldest_q}]", "txn_ram[{1'b0, oldest_q + 2'd1}]", true},
      {"the error of a read is reported for the last one", "!out_q ? {1'b1, rd_oldest_q}", "!out_q ? {1'b1, rd_put_q}", true},
      {"the error of a read hides that of a request in the same cycle", "!out_q ? {1'b1, rd_oldest_q}",
       "(!out_q || r_bad) ? {1'b1, rd_oldest_q}", true},
      {"two errors in one cycle count as one", "33'(b_bad) + 33'(r_bad) + 33'(out_q)", "33'(ev)", true},
      {"bytes that a line does not write are written", "          filled_q <= '0;", "          filled_q <= filled_q;", true},
      {"a stalled W beat changes", "!wvalid_q && !filled_q[i]", "!filled_q[i]", true},
      {"a later word overwrites a gathered word", "!wvalid_q && !filled_q[i]", "!wvalid_q", true}}},
    {"ooo_decode",
     {"rtl/core/slop_pkg.sv", "rtl/core/slop_bext_pkg.sv", "rtl/core/slop_decoder.sv",
      "rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_decode.sv"},
     {},
     {"-D SLOP_VECTOR=1", "-D SLOP_VECTOR=0"},
     2,
     false,
     {{"a fetch fault keeps a valid instruction", "c.valid && !fault_i", "c.valid"},
      {"a page fault becomes an access fault", "fault_page_i ? STOP_PAGE : STOP_ACCESS", "STOP_ACCESS"},
      {"vector FP ignores FS", "|| ((opcode == OP_V) && (funct3[1:0] == 2'b01))", ""},
      {"a vector store ignores VS", "(HAS_V && (opcode == OP_V)) || vec_mem",
       "(HAS_V && (opcode == OP_V)) || (vec_mem && !opcode[3])"},
      {"FP arithmetic bypasses the head", "{OP_FP, AMO, SYSTEM}", "{AMO, SYSTEM}"},
      {"FP loads and stores always run at the head", "fp_mem ? slower_i.fp", "fp_mem ? 1'b1"},
      {"an atomic bypasses the head", "{OP_FP, AMO, SYSTEM}", "{OP_FP, SYSTEM}"},
      {"a load may pass an SC", "insn[31:27] != 5'b00010", "insn[31:28] != 4'b0001"},
      {"a vector store lets loads pass", "(vec_mem && opcode[3]) || new_mode", "new_mode"},
      {"cycle keeps rename open", "insn[31:20] == 12'hC01", "insn[31:21] == 11'h600"},
      {"a write of status lets stores pass", "|| new_mode);", ");"},
      {"a FENCE ignores devices in its successor", "insn[27] || insn[26] || insn[23] || insn[22]",
       "insn[27] || insn[26]"},
      {"FENCE.I leaves rename open", "((opcode == MISC_MEM) && (funct3 == 3'b001))", "1'b0"},
      {"every vector instruction is safe", "(opcode == OP_V) && (funct3 == 3'b111);", "(opcode == OP_V);"},
      {"a head instruction ignores the request to run alone", "alone = slower_i.head;", "alone = 1'b0;"}}},
    {"ooo_head",
     {"rtl/core/slop_pkg.sv", "rtl/core/slop_vec_pkg.sv", "rtl/ooo/slop_ooo_pkg.sv",
      "rtl/core/slop_cache_pkg.sv", "rtl/core/slop_amo.sv", "rtl/core/slop_vlegal.sv",
      "rtl/ooo/slop_ooo_head.sv"},
     {},
     {"--allow-use-before-declare -D SLOP_VECTOR=1", "--allow-use-before-declare -D SLOP_VECTOR=0"},
     10,
     true,
     {{"a fence loses its ordering flag on entry", "in[l].orders = !in[l].stop &&", "in[l].orders = 1'b0 &&"},
      {"a stop starts behind older work", "first.stop ? alone && drained", "first.stop ? drained"},
      {"a stop passes an older store", "first.stop ? alone && drained", "first.stop ? alone"},
      {"a start while an older instruction can fail",
       "certain(progress_i.any_other, progress_i.other, first.rob)", "1'b1"},
      {"an access passes an older load", "left_i.load && rob_before(left_i.load_rob, first.rob)", "1'b0"},
      {"an atomic accepts a stale store queue answer", "&& asked_q && none_before_i", "&& none_before_i"},
      {"an atomic ignores a conflicting store", "asked_q && none_before_i", "asked_q"},
      {"the store queue looks at the next word", "store: first.store, offset: ahead_opnd_q[0][11:3]",
       "store: first.store, offset: ahead_opnd_q[0][11:3] + 9'd1"},
      {"status does not wait for a possible Dirty bit", "first.status && gets_dirty", "1'b0"},
      {"a change of SUM passes older loads", "MODE = 64'h000E_1800", "MODE = 64'h000A_1800"},
      {"a CSR passes an outstanding FPU result", "(first.c.csr || first.c.sc) && fpu_left_q",
       "first.c.sc && fpu_left_q"},
      {"the next instruction overlaps a busy FPU", "(state_q == FPU) && fpu_waits[2]", "(state_q == FPU)"},
      {"a scalar starts in the last cycle of vset", "(vset_last && first.c.vec)", "vset_last"},
      {"a lost booking leaves the head free", "(state_q == BOOK) && !book_taken_i &&", "(state_q == BOOK) &&"},
      {"a flush still lets work start", "(ready[take_q] || whole) && !flush_i.valid", "(ready[take_q] || whole)"},
      {"the queue skips a place", "take_q + at_t'(start);", "take_q + at_t'(1);"},
      {"the following instruction runs instead", "if (start) run_q <= first;", "if (start) run_q <= item_q[second];"}}},
    {"ooo_alu",
     {"rtl/core/slop_pkg.sv", "rtl/core/slop_bext_pkg.sv", "rtl/core/slop_alu.sv",
      "rtl/core/slop_bext.sv", "rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_alu.sv"},
     {},
     {""},
     2,
     false,
     {{"a shift to the left keeps one bit too few", "b_i[4:0]} <= 6'(i)", "b_i[4:0]} < 6'(i)"},
      {"sh3add.uw loses a bit that it shifted over the middle", "i - 32 < int'(c_i.scale)",
       "i - 32 < int'(c_i.scale[1:1]) * 2"},
      {"an unsigned comparison looks at the sign of a", "{a_i[63] && !c_i.unsigned_, x, 1'b1}",
       "{a_i[63], x, 1'b1}"},
      {"the sign of a W shift is missing", "(c_i.add && sum[31]) || s[31]", "(c_i.add && sum[31])"},
      {"maximum of two equal ones is 0", "((less_o ^ c_i.max) ? a_i : b_i)",
       "((less_o ^ c_i.max) ? a_i : (a_i == b_i) ? 64'd0 : b_i)"}}},
    {"ooo_branch",
     {"rtl/ooo/slop_ooo_branch.sv"},
     {},
     {""},
     2,
     false,
     {{"the carry of bit 0 does not count for the guess", "carries[0] = a_i[0] & offset[0]",
       "carries[0] = 1'b0"},
      {"the guess is compared with the sum and its bit 0", "carries[0] = a_i[0] & offset[0]",
       "carries[0] = a_i[0] | offset[0]"},
      {"the offset has no sign", "{{52{offset_i[11]}}, offset_i}", "{52'd0, offset_i}"},
      {"a JALR goes to an odd address", "{sum, 1'b0}", "{sum, unused}"},
      {"BGE is taken like BLT", "(a_i == b_i)) ^ invert_i", "(a_i == b_i) ^ invert_i)"}}},
    {"ooo_regfile",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_regfile.sv"},
     {},
     {"-G READS=6", "-G READS=3"},
     3,
     false,
     {{"a disabled write changes the register", "if (we_i) ram_q", "if (1'b1) ram_q", true},
      {"the last copy misses the write", "if (we_i) ram_q", "if (we_i && r != READS-1) ram_q"},
      {"one bit of the data is lost", "<= wdata_i;", "<= {1'b0, wdata_i[62:0]};"},
      {"write addresses alias in the top bit", "ram_q[waddr_i]", "ram_q[{1'b0, waddr_i[REG_W-2:0]}]"},
      {"the last port reads the first port's address", "ram_q[raddr_i[r]]",
       "ram_q[raddr_i[r == READS-1 ? 0 : r]]"},
      {"read sees the incoming data before the edge", "assign rdata_o[r] =",
       "assign rdata_o[r] = we_i && waddr_i == raddr_i[r] ? wdata_i :"}}},
    {"ooo_iq",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_iq.sv"},
     {},
     {""},
     12,
     true,
     {{"the reader of a result that comes in this cycle waits for it",
       "!(wake_i.sure && (wake_i.sure_fp == fp) && same(wake_i.sure_tag, src.from.tag))", "1'b1"},
      {"the reader of an instruction that leaves in this cycle waits for it",
       "need[l][s].place & ~gone", "need[l][s].place"},
      {"a bet is good for longer than one cycle", "load_q[q][i][s]  <= load[q][i][s];",
       "load_q[q][i][s]  <= load[q][i][s] && !bet[q][i][s];"},
      {"a bet that may be lost counts as certain", "bet[q][i][s] && wake_i.bet_won;", "bet[q][i][s];"},
      {"what has come out of M2 is for everybody", "late = load_q & ~(m2_q &", "late = load_q & ~(load_q &"},
      {"who enters does not see what is in M2", "same(src[q][i][s], wake_i.m2_tag);",
       "same(src_q[q][i][s], wake_i.m2_tag);"},
      {"a new instruction counts as the oldest", "before_q[q][i][j] <= fresh[q][j]",
       "before_q[q][i][j] <= fresh[q][i]"},
      {"the last ALU starts one although it is lent", "start[q][i] = ready[q][i] && !(pause_i.alu && (q == NUM_LANES - 1))",
       "start[q][i] = ready[q][i]"},
      {"a flush leaves the instructions that do not start",
       "end else if (flush_i.valid) begin\n      valid_q <= '0;",
       "end else if (flush_i.valid) begin\n      valid_q <= valid_q & ~gone;"},
      {"an instruction that has left starts again", "valid_q <= (valid_q & ~gone) | fresh",
       "valid_q <= valid_q | fresh"},
      {"a new instruction goes into a place that is taken", "room[q][i] = !valid_q[q][i];", "room[q][i] = 1'b1;"},
      {"the ALU gets the wrong one of two that are ready", "if (start[q][i]) at_start", "if (ready[q][i]) at_start"},
      {"the ALU gets an instruction that a flush has removed", "(start[q] != '0) && !flush_i.valid",
       "(start[q] != '0)"},
      {"a lost bet counts as won", "(flush_i.valid || !came_i[q]) ? '0", "flush_i.valid ? '0"},
      {"what depends on a bet counts as certain", "((waits_q[q][i][s] & ~won_q) != '0)",
       "((view_q[q][i][s] & ~won_q) != '0)"},
      {"after a lost bet nobody waits any more", "waits_q[q][i][s] <= waits[q][i][s] & ~gone",
       "waits_q[q][i][s] <= waits[q][i][s] & ~start"},
      {"who could still win starts again", "!try_q[q][i] && !won_q[q][i]", "!try_q[q][i]"}}},
    {"ooo_pages",
     {"rtl/ooo/slop_ooo_pages.sv"},
     {},
     {"", "-G REGISTER_ASK=0", "-G HAS_MMU=0", "-G REGISTER_ASK=0 -G HAS_MMU=0"},
     8,
     false,
     {{"a page hits without its valid bit", "REGISTER_ASK && (&same)", "REGISTER_ASK && (&same[2:0])"},
      {"a fault does not end the request", "!pa_ok_i && !fault_i", "!pa_ok_i"}}},
    {"ooo_mem",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_mem.sv"},
     {},
     {"-G PLACES=4 -G STORES=4", "-G PLACES=4 -G STORES=4 -G EARLY=1", "-G PLACES=8 -G STORES=8 -G EARLY=1"},
     16,
     true,
     {{"an instruction starts again while it is on its way", "valid_q[i] && !away_q[i] && !rest_q[i]",
       "valid_q[i] && !rest_q[i]"},
      {"a load does not wait for the store beside it", "(is_store[0] ? place[0] : '0)", "'0"},
      {"a load starts although an access of the head before it is not over",
       "((stores_q[i] & ~won_q) == '0) && !held_q[i];", "((stores_q[i] & ~won_q) == '0);"},
      {"a load does not wait for the access beside it", ": uop_i[0].d.bars));", ": 1'b0));"},
      {"a store does not wait for the CSR instruction beside it", "(is_store[1] ? bars_stores(uop_i[0].d)",
       "(is_store[1] ? 1'b0"},
      {"a store does not wait for a CSR instruction at the head", "(!is_store[1] || hold_i.stores)", "!is_store[1]"},
      {"a store waits for every access of the head", "(!is_store[0] || hold_i.stores)", "1'b1"},
      {"a load waits for an access behind it",
       ": held_q[i] && hold_i.valid && rob_before(hold_i.rob, rob_q[i]);", ": held_q[i] && hold_i.valid;"},
      {"a result that was only announced early counts for good", "late(n, wake), n.fp, n.tag",
       "late(n, wake) && n.hold, n.fp, n.tag"},
      {"what has come out of M2 is for everybody", "n.load && !(n.m2 && wake.sure)", "n.load && !wake.sure"},
      {"one that has started without its operand goes on", "book_valid_q || (go_o.valid && came_i);",
       "book_valid_q || go_o.valid;"},
      {"after a lost bet it never starts again", "away_q[i] && !answer[i] && !(g_at[i] && !came_i)",
       "away_q[i] && !answer[i]"},
      {"a store that has only bet counts as tried", "(start[i] && !open(need_q[i], wake_i, won_i)) || won_q[i]",
       "start[i] || won_q[i]"},
      {"the next data go although those before them have not come", "data_go_q <= data_start && !data_lost;",
       "data_go_q <= data_start;"},
      {"data that have not come are forgotten", "take_q    <= data_lost ? data_at_q :", "take_q    <= 1'b0 ? data_at_q :"},
      {"what comes in the cycle of a flush stays", "valid_q[i] <= !flush_i && (fresh[i] || (valid_q[i] &&",
       "valid_q[i] <= fresh[i] || (!flush_i && (valid_q[i] &&"},
      {"an answer behind a flush counts", "else if (flush_i.valid) {book_valid_q, x_valid_q, m1_valid_q, m2_valid_q} <= '0;",
       "else if (flush_i.valid) {book_valid_q, x_valid_q, m1_valid_q} <= '0;"},
      {"a booked result is announced behind a flush",
       "else if (flush_i.valid) {book_valid_q, x_valid_q, m1_valid_q, m2_valid_q} <= '0;",
       "else if (flush_i.valid) {x_valid_q, m1_valid_q, m2_valid_q} <= '0;"},
      {"data of a store that did not come wake the loads", "(data_go_o.valid && !data_go_o.bet) || data_won_q",
       "data_go_o.valid || data_won_q", true},
      {"nobody wakes up without an event", "wakes[i] = (timer_q == '1) ||", "wakes[i] =", true},
      {"the hint for a line that comes wakes other loads, too", "cache_tell_i.comes ? 4'b1000 : 4'b0010", "4'b1010", true},
      {"the hint for a line that comes wakes nobody", "cache_tell_i.comes ? 4'b1000 : 4'b0010", "4'b0010", true},
      {"a hint for the line before counts for the one that comes now", "if (idle_i) for", "if (1'b0) for", true},
      {"a second try forgets that the first one found the page",
       "known_q[i] <= !fresh[i] &&", "known_q[i] <= !fresh[i] && !start[i] &&", true},
      {"one that can still be removed reads the page tables", "walk = ask_q.certain && (", "walk = ("},
      {"the walk for a store does not wait for older ones", "(ask_q.first && !ask_q.behind)", "!ask_q.behind"},
      {"the walk for a store does not wait for older loads", "(ask_q.first && !ask_q.behind)", "ask_q.first"},
      {"one that is certain waits for the question of another", "(m2_certain_q || (!busy && !kept &&", "((!busy && !kept &&"},
      {"the page of one that is certain can be pushed out before it was used", "!busy && !kept &&", "!busy &&", true},
      {"the place is free as soon as anybody has its page", "passes && (keep_q.rob == m2_q.rob);", "passes;"},
      {"nobody hears that a place is free again", "soon_q || (lets_go && blocks_q);", "soon_q;", true},
      {"a load goes on although its walk wrote the A bit", "load_ok: page_i.load_ok && !again,", "load_ok: page_i.load_ok,", true},
      {"a store goes on although its walk wrote the D bit", "store_ok: page_i.store_ok && !again,", "store_ok: page_i.store_ok,", true},
      {"a block of 2 MiB goes into its table although the walk for it wrote a bit", "page_i.load_ok && !wrote_q;",
       "page_i.load_ok;", true},
      {"a result that came too late for its place counts", "(!m2_q.bets || book_ok_i)", "(!m2_q.bets || 1'b1)"},
      {"the second question of a load whose walk wrote a bit gets the page", "sure_q       <= asks ? m2_certain_q : walk;", "sure_q       <= !asks && walk;", true},
      {"a question stays after a flush", "if (flush_i.valid || page_end_i.done ||", "if (page_end_i.done ||"},
      {"the MMU is told the page of M1 while another question waits", "page_ahead_o = busy ? ", "page_ahead_o = 1'b0 ? "},
      {"a line comes for a load that may not read its page", "fetch: m2_valid_q && allowed_q &&", "fetch: m2_valid_q &&"},
      {"it reports its page with every try", "shut: allowed_q && !m2_q.known, fail", "shut: allowed_q, fail", true},
      {"the data of two stores that come together go to one place", "put[1] = behind(put_q, puts[0]);",
       "put[1] = put_q;"}}},
    {"ooo_dcache_ram",
     {"rtl/core/slop_cache_pkg.sv", "rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_dcache.sv"},
     {},
     {"-G DEPTH=4", "-G DEPTH=512"},
     5,
     false,
     {{"a partial write updates every byte", "if (we_i[b]) mem_q", "if (|we_i) mem_q"},
      {"a disabled write changes byte zero", "if (we_i[b]) mem_q", "if (we_i[b] || b == 0) mem_q"},
      {"the high byte is never written", "if (we_i[b]) mem_q", "if (we_i[b] && b != 7) mem_q"},
      {"adjacent bytes are swapped", "wdata_i[8*b+:8]", "wdata_i[8*(b^1)+:8]"},
      {"writes ignore the high address bit", "mem_q[waddr_i]", "mem_q[{1'b0, waddr_i[$clog2(DEPTH)-2:0]}]"},
      {"the read address is inverted", "mem_q[raddr_i]", "mem_q[~raddr_i]"},
      {"a collision returns the new word", "read_q  <= mem_q[raddr_i];",
       "read_q  <= (&we_i && waddr_i == raddr_i) ? wdata_i : mem_q[raddr_i];"},
      {"the result comes one cycle early", "rdata_o <= read_q;", "rdata_o <= mem_q[raddr_i];"},
      {"a write stalls the output", "rdata_o <= read_q;", "if (we_i == 0) rdata_o <= read_q;"}}},
    {"ooo_dcache",
     {"rtl/core/slop_cache_pkg.sv", "rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_dcache.sv"},
     {"fv_mbus.sv"},
     {"", "-G LANE=5", "-D SLOP_DCACHE_COPY", "-G LANE=5 -D SLOP_DCACHE_COPY"},
     24,
     true,
     {{"a hit is decided by the bits that pick the way", "!(|(m2_tags_q[k].tag ^ m2_addr.tag))",
       "!(|(m2_tags_q[k].tag[PART-1:0] ^ m2_addr.tag[PART-1:0]))"},
      {"a miss does not replace the line with the same bits that pick the way",
       "(same_q != '0) ? same_q : ", ""},
      {"a load in the cycle in which the old line is read counts as read",
       "m1_lost_q   <= line_reads || !load_reads", "m1_lost_q   <= !load_reads"},
      {"a load in the cycle in which a line of its set goes in counts as read",
       "((line_q == POST) && (m1_set == set_q))", "1'b0"},
      {"a load gets the store that is being written without the bytes that it lacks",
       "(m1_clash && !m1_covers)", "1'b0"},
      {"a load gets the store that is being written from another line",
       "m2_new_q && !(|(m2_new_part_q ^ m2_addr.tag[PART-1:0]))", "m2_new_q"},
      {"a store goes in after the old line was read", " || near;", ";"},
      {"the old line is read while a store goes in", "(near && !w_q && (old_state_q == NONE)",
       "(near && (old_state_q == NONE)"},
      {"tags from before the swap count", "(line_q inside {INIT, SWAP, POST, SCAN})",
       "(line_q inside {INIT, SWAP, SCAN})"},
      {"a store comes between look and write of the walker",
       "(side_q == FREE) && !walk_lock_i && !ahead_q", "(side_q == FREE) && !ahead_q"},
      {"a store comes between the two halves of an AMO", "!ahead_q && !then_q && !asked_q;", "!ahead_q && !then_q;"},
      {"a store is compared with the tags for the next request of the head",
       "!ahead_q && !then_q && !asked_q;", "!then_q && !asked_q;"},
      {"a store is compared with the tags that a vector load wants next",
       "!ahead_q && !then_q && !asked_q;", "!ahead_q && !asked_q;"},
      {"an atomic reaches a device before the older stores", "(early_q ? FREE : DEVICE)", "DEVICE"},
      {"a walk for a guess reads a table that is not cached", "walk_goes ? walk_guess_i : head_early_i",
       "!walk_goes && head_early_i"},
      {"a walk that was dropped tells the next one to come again", "walker_q && !dropped_q && early_q",
       "walker_q && early_q"},
      {"the walker reads while a store is written", "side_free = side_idle && !w_q;",
       "side_free = side_idle;"},
      {"the head reads while a store is written", "side_idle && !(w_q && !apart_q)", "side_idle"},
      {"the head reads the word that is being written",
       "apart_q <= head_pre_i && put_may && (head_pre_addr_i[3+:PRE_W] != put_i.addr[3+:PRE_W]);", "apart_q <= head_pre_i && put_may;"},
      {"what was read ahead for the head may be older than the last store", "read_q && !stale", "read_q"},
      {"a load may have used the RAMs in place of the head", "read_q && !stale", "!stale"},
      {"the word that was guessed may be older than the last store", "guess1_q && !w_q && head_pre_i",
       "guess1_q && head_pre_i"},
      {"tags that were read for the walker count for the next request of the head",
       "head_pre_i && !head_goes && !walk_reads", "head_pre_i && !head_goes", true},
      {"a store is compared with tags that were read for the walker", "put_i.valid && !walked_q", "put_i.valid"},
      {"it comes from any way", "((head_match & w_way_q) != '0)", "1'b1"},
      {"it was read while a line went in", "!load_reads && !tags_move && !w_q", "!load_reads && !w_q"},
      {"the guess was another word", "head_pre_i && (pre_at == guess_at_q)", "head_pre_i"},
      {"the head goes somewhere else than it said", "(head_addr_i[3+:AT_W] == ahead_at_q)", "1'b1"},
      {"the tags read ahead count although a line goes in", "tries && !tags_move", "tries"},
      {"the old line is taken from the RAMs a cycle too early",
       "if (old_state_q == READ2) old_q <= ram", "if (old_state_q == READ1) old_q <= ram"},
      {"a device is asked before memory has the old line",
       "((side_q == DEVICE) && (line_q == IDLE))));",
       "((side_q == DEVICE) && (line_q == IDLE)))) || ((old_state_q == READ1) && (side_q == DEVICE));"},
      {"CLEAN is over before memory has the last line",
       "(line_q == SCAN) && (old_state_q == NONE) && (written == '0) && last_set",
       "(line_q == SCAN) && (written == '0) && last_set"},
      {"a line comes for a load that is not certain", "load_misses = page_i.fetch && !wrong_bank && !m2_hit",
       "load_misses = page_i.ok && !page_i.other && !wrong_bank && !m2_hit"},
      {"the answer to a walk that was dropped goes to the next one",
       "walker_q && !dropped_q && !walk_drop_i", "walker_q && !walk_drop_i"},
      {"a walk dropped as it finishes still replies",
       "walker_q && !dropped_q && !walk_drop_i", "walker_q && !dropped_q"},
      {"a walk that the PMP forbids is answered in a cycle in which the head asks",
       "(walk_lock_i || !head_req_i));", "1'b1);"},
      {"the walker reads what the PMP does not allow", "walk_req_i && walk_ok_i && walk_allow_i &&",
       "walk_req_i && walk_ok_i &&"},
      {"sets are not empty after the reset", "tag_new = {line_q != INIT,", "tag_new = {1'b1,"},
      {"a load of the head that is answered at once is not counted", "(quick && at_once) ||", ""},
      {"a word that head or walker read from the cache is not counted", "(side_q == DATA) || (quick", "(quick"},
      {"a device that is read is not counted",
       "((side_q == ANSWER) && bus_rsp_valid_i && (side_op_q == DOP_LOAD))", "1'b0"},
      {"a device that is written is not counted", "(side_op_q == DOP_STORE) && (side_hits || device_goes)",
       "(side_op_q == DOP_STORE) && side_hits"},
      {"only the lines of loads are counted", "miss_o <= miss;", "miss_o <= miss && load_misses;"},
      {"a store of some bytes only is taken for a line that is not there",
       "put_may && (&put_i.bytes) &&", "put_may &&"},
      {"a store for another line is taken for it", "!(|(put_i.addr[55:3+WORD_W] ^ {tag_q, set_q}))",
       "!(|(put_i.addr[55:3+AT_W] ^ tag_q))"},
      {"memory overwrites the words of the stores", "(fill_at == word_t'(r)) && !have_q[count_q]",
       "(fill_at == word_t'(r))"},
      {"the line counts as not written", "w_q || (swaps && (have_q != '0))", "w_q", true},
      {"the words of the last line count for the next one, too", "(line_q == PICK) ? '0 : have_q", "have_q"},
      {"a store is taken for a line that memory was asked for",
       "!whole_q && (hold_q || (old_state_q != NONE))", "!whole_q"},
      {"a store for a line that is not there comes between look and write of the walker",
       "joins = collects && put_may &&",
       "joins = collects && put_i.valid && (side_q == FREE) && !ahead_q && !then_q && !asked_q &&"},
      {"a store for a line that is not there comes between the two halves of an AMO",
       "joins = collects && put_may &&", "joins = collects && put_i.valid && (side_q == FREE) && !walk_lock_i &&"},
      {"a line that stores have written goes in while the last old one is on its way",
       "(line_q == ASK) && whole_q && (old_state_q == NONE) && !w_q", "(line_q == ASK) && whole_q && !w_q"},
      {"it goes in while a store is written into the old one",
       "(line_q == ASK) && whole_q && (old_state_q == NONE) && !w_q",
       "(line_q == ASK) && whole_q && (old_state_q == NONE)", true},
      {"a line that stores have written is fetched all the same", "&& !hold_q && !whole_q)", "&& !hold_q)"},
      {"a load gets a word of the line that comes a cycle too early", "count_q > m1_offset_q[3+:WORD_W]",
       "count_q >= m1_offset_q[3+:WORD_W]"},
      {"it gets it from another set", "(same_q == '0) &&\n                    (m1_set == set_q)", "(same_q == '0)"},
      {"it gets it from another line", "(m2_comes_q && m2_line)",
       "(m2_comes_q && !(|(tag_q[PART-1:0] ^ m2_addr.tag[PART-1:0])))"},
      {"it gets it although another line has the same bits that pick the way", ": swaps) && (same_q == '0) &&",
       ": swaps) &&"},
      {"it gets it from the line that CLEAN has written", ": swaps) &&", ": (line_q == SWAP)) &&"}}},
    {"ooo_rename",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_rename.sv"},
     {},
     {"-G PLACES=8"},
     45,
     true,
     {{"the commits in the cycle of a flush are lost", "give_q <= take[LANES];",
       "give_q <= take_q;", true},
      {"a flush leaves the names of the window", "        spec_q <= '0;\n      end\n    end\n",
       "      end\n    end\n", true},
      {"two commits of the same name put the same register back",
       "if (com_i[m] && (com_name_i[m] == com_name_i[l])) com_old[l] = com_new[m].tag;",
       "if (1'b0) com_old[l] = com_new[m].tag;", true},
      {"both lanes write the same name, and the first one counts",
       "if (we_i[0] && !same) a_q", "if (we_i[0]) a_q", true},
      {"a source does not see the lane before it",
       "if (d[m].writes && (d[m].fpd == fp[l][s]) && (d[m].rd == names[l][s])) begin", "if (1'b0) begin", true},
      {"a place in the window is free in the cycle of its commit",
       "rob_full |= rob[l] == {!rob_take_q[ROB_W], rob_take_q[ROB_W-1:0]}",
       "rob_full |= rob[l] == {!rob_take[ROB_W], rob_take[ROB_W-1:0]}", true},
      {"a queue has room for one, and gets two",
       "for (int m = 0; m < l; m++) if (to[m][q]) left = minus1(left);",
       "for (int m = 0; m < l; m++) if (1'b0) left = minus1(left);", true},
      {"two leave a queue at once, and one place is lost", "places_i.gone[a][j]) gone2[a] = 1'b1;",
       "places_i.gone[a][j]) gone2[a] = 1'b0;", true},
      {"after a flush a queue still waits for those that are gone",
       "for (int q = 0; q < QUEUES; q++) free_q[q] <= size_of(q);\n        {wrong_q", "{wrong_q", true},
      {"something goes in behind a wrong branch", "flush_i.valid || wrong_q ||", "flush_i.valid ||", true},
      {"one goes in together with the stop instruction before it", "|| (d[m].unit == U_STOP) ||", "||", true},
      {"whatever is over at the head opens rename behind a stop instruction",
       "!(|(over_i.rob ^ stop_rob_q))", "1'b1", true},
      {"the second lane never takes a multiply", "if (to[l][q] && (left == '0)) go[l] = 1'b0;",
       "if (to[l][q] && ((left == '0) || ((l == 1) && (q == Q_SLOW)))) go[l] = 1'b0;", true},
      {"an interrupt in the place of a vset* cannot fail", "{d[0].bars, d[0].safe,", "{d[0].bars,", true},
      {"after a wrong branch the next load goes to the head", "first_q <= flush_i.steer && flush_i.to_head;",
       "first_q <= flush_i.to_head;", true}},
     {"-G PLACES=32"},
     true},
    {"ooo_fetch_look",
     {"rtl/core/slop_pkg.sv", "rtl/core/slop_cache_pkg.sv", "rtl/ooo/slop_ooo_pkg.sv",
      "rtl/ooo/slop_ooo_fetch.sv"},
     {},
     {""},
     2,
     false,
     {{"a step includes a parcel before its start", "(2'(i) >= start_i)", "1'b1"},
      {"a word fetch uses the next word", "word_i && (i >= 2)", "1'b0 && (i >= 2)"},
      {"a split instruction starts again", "begins[0] = !half_i", "begins[0] = 1'b1"},
      {"a split instruction loses its low half", "? low_i : parcel_i", "? 16'b0 : parcel_i"},
      {"a compressed branch is missed", "(p[15:14] == 2'b11)", "(p[15:13] == 3'b110)"},
      {"a call with x5 is a jump", "|| (r == 5'd5)", ""},
      {"a JALR forgets the high bits of its base", "&& (rs1[3:2] == 2'b00)", ""},
      {"the last branch wins", "for (int i = 3; i >= 0; i--)", "for (int i = 0; i < 4; i++)"},
      {"a branch hides another jump", "more: (kind[i] == BRANCH) && (meets_o.kind != NOTHING)", "more: 1'b0"},
      {"a guess with the wrong width passes", "&& (said_i.wide != begins[i])", ""},
      {"a guess misses the next branch", "(said_i.more == more)", "1'b1"}}},
    {"ooo_rob",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_rob.sv"},
     {},
     {"-G PLACES=8", "-G PLACES=6", "-G PLACES=32"},
     20,
     true,
     {{"the next one retires together with one that failed", "if (fail) more = 1'b0;", ""},
      {"one retires although it can still fail", "(!open_q[at_t'(at[l])] || (fail && (l == 0)))",
       "1'b1"},
      {"two branches retire together", "!(branch && out[l].commit.is_branch)", "1'b1"},
      {"something retires in the cycle of a flush", "more = !flush_o.valid;", "more = 1'b1;"},
      {"the result of a removed instruction stays", "done_d = '0;", "done_d = done_d;"},
      {"a retired one leaves its place done", "(at_t'(left) == at_t'(i))) done_d[i] = 1'b0;",
       "(at_t'(left) == at_t'(i))) done_d[i] = 1'b1;"},
      {"one that is safe can fail", " && !uop_i[l].d.safe", ""},
      {"nobody is told of a group that has just come in", "uop_i[l].d.valid && in_open[l]", "1'b0"},
      {"a place with the wrong lap", "from[ROB_W] ^ !any_on", "from[ROB_W]"},
      {"the one that ran at the head before still counts as running",
       "head_runs_i.valid && (at_t'(head_runs_i.rob) == at_t'(i))",
       "at_t'(head_runs_i.rob) == at_t'(i)"},
      {"what failed no longer counts as open", "open_d[i] &= !report_i[k].shut;",
       "open_d[i] &= !(report_i[k].shut || report_i[k].fail);"},
      {"one that never could fail can as soon as somebody says that it cannot",
       "open_d[i] &= !report_i[k].shut;", "open_d[i] ^= report_i[k].shut;"},
      {"a place is free in the cycle in which its instruction retires",
       "progress_d.oldest = head_q;", "progress_d.oldest = go[0] ? at[1] : head_q;"}}},
    {"ooo_exec",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_alu.sv", "rtl/ooo/slop_ooo_branch.sv",
      "rtl/ooo/slop_ooo_regfile.sv", "rtl/ooo/slop_ooo_exec.sv"},
     {},
     {""},
     6,
     false,
     {{"a constant is read as a register", "{alu_go_i[l].use_konst, 1'b0}", "2'b00"},
      {"a bank ignores the read port", "from_x[b][p % PORTS]", "from_x[b][0]"},
      {"the integer banks use another source's address", "raddr_i(tag[PORTS-1:0]), .rdata_o(from_x[l])",
       "raddr_i({PORTS{tag[0]}}), .rdata_o(from_x[l])"},
      {"an FP result overwrites an integer", "load_write_i.valid && !load_write_i.fp", "load_write_i.valid"},
      {"a load writes the wrong f register", "&& load_write_i.fp), .waddr_i(load_write_i.tag)",
       "&& load_write_i.fp), .waddr_i(~load_write_i.tag)"},
      {"the ALUs write each other's results", ".wdata_i(result[l])", ".wdata_i(result[1-l])"},
      {"a forwarded result comes from the other ALU", "{cache_tell_i.data, result}",
       "{cache_tell_i.data, result[0], result[1]}"},
      {"a load miss wins a bet", "(from != BANK_W'(BANK_L)) || ok", "1'b1"},
      {"the address uses the store data bet", "wins(mem_go_i.bet,", "wins(data_go_i.bet,"},
      {"store data wait on the address", "data_go_i.bet, now[ADDR+1]", "data_go_i.bet, now[ADDR]"},
      {"a lost bet still writes a register", "valid && came_o.alu[l] && !flush_i.valid) ?",
       "valid && !flush_i.valid) ?"},
      {"the slow unit reads an immediate", "other[SLOW+:2] = '0;", "other[SLOW+:2] = '1;"},
      {"x0 takes a value from the bank", "if (!other[p] && (tag[p] == '0))", "if (1'b0)"},
      {"f0 cannot be forwarded", "m2_fp_q && (m2_f_q == tag[p])", "m2_fp_q && |tag[p] && (m2_f_q == tag[p])"},
      {"a flush keeps a load announcement", "bet_q   <= wake_i.bet && !flush_i.valid;", "bet_q   <= wake_i.bet;"},
      {"a reset keeps a pending integer load", "m2_x_q  <= '0;", "m2_x_q  <= '1;"}}},
    {"ooo_sq",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/ooo/slop_ooo_sq.sv"},
     {},
     {"-G PLACES=4", "-G PLACES=8"},
     10,
     true,
     {{"a younger store decides", "(lap_q[i] != search_i.store[STORE_W]) && !below[i]", "!below[i]"},
      {"the oldest store that overlaps decides", "for (int i = 0; i < 2 * int'(PLACES); i++)",
       "for (int i = 2 * int'(PLACES) - 1; i >= 0; i--)"},
      {"a store with only a part of the bytes decides alone",
       "all = !(|(search_i.bytes & ~bytes_q[i%PLACES]))", "all = 1'b1"},
      {"a store gives its data before they are there", "(page_q[at_q] && data_q[at_q])",
       "page_q[at_q]"},
      {"a store is not found any more in the cycle after its write", "same[i] = known_q[i] &&",
       "same[i] = known_q[i] && ((free_q == left_q) || (at_t'(free_q) != at_t'(i))) &&", true},
      {"a store that is in the cache for long is still found", "free_q <= left_q;",
       "free_q <= (put_valid_q && put_ready_i) ? after(left_q) : left_q;", true},
      {"a flush removes a store that retires in the same cycle", "flush_i.valid && !final_d[i]",
       "flush_i.valid && !final_q[i]", true},
      {"data that a flush removed count for the next store in the place",
       "data_go_i.valid && !flush_i.valid", "data_go_i.valid"},
      {"a store goes to the cache before it has retired", "put_valid_q <= final_d[at_t'(next_q)]",
       "put_valid_q <= page_q[at_t'(next_q)] && data_q[at_t'(next_q)]"},
      {"a store is reported again when the queue is full",
       "(told_q != {!free_q[STORE_W], free_q[STORE_W-1:0]})", "1'b1", true},
      {"a store is given to the cache twice", "if (final_d[at_t'(next_q)]) next_q",
       "if (final_d[at_t'(next_q)] && !put_valid_q) next_q", true},
      {"a load gets the data of a small store as they were in the register",
       "page: page_m[at_q], data: lanes(size_m[at_q], data_m[at_q])", "page: page_m[at_q], data: data_m[at_q]"},
      {"a store is reported before its data are there",
       "valid: page_q[at_t'(told_q)] && data_q[at_t'(told_q)]", "valid: page_q[at_t'(told_q)]"},
      {"a store is reported in the name of the oldest one", "at: rob_m[at_t'(told_q)]",
       "at: rob_m[at_t'(left_q)]"},
      {"the head hears that a store is written before the cache takes it", "left_o = left_q;",
       "left_o = next_q;"},
      {"a load does not wait for the atomic before it", "(|over) || locked;", "|over;"},
      {"a store gives its data over an atomic between it and the load", "all && !locked;", "all;"},
      {"a load waits for an atomic behind it", "&&\n                rob_before(lock_i[k].rob, search_i.rob);", ";"},
      {"an atomic does not wait for an older store of the lap before",
       "((lap_q[i] == before_i.store[STORE_W]) == low[i])", "(lap_q[i] == before_i.store[STORE_W]) && low[i]"},
      {"an atomic waits for a store behind it",
       "&&\n             ((lap_q[i] == before_i.store[STORE_W]) == low[i]);", ";"},
      {"an atomic waits only for stores that have their data",
       "one |= known_q[i] &&", "one |= known_q[i] && data_q[i] &&"},
      {"the cache is told of the store that it takes, not of the next one",
       "next_o = NEXT_W'({page_m[at_t'(next_q)][1:0], offset_m[at_t'(next_q)]})", "next_o = NEXT_W'({page_m[at_t'(left_q)][1:0], offset_m[at_t'(left_q)]})"}}},
    {"ooo_slow",
     {"rtl/ooo/slop_ooo_pkg.sv", "rtl/core/slop_bext_pkg.sv", "rtl/ooo/slop_ooo_slow.sv"},
     {},
     {""},
     20,
     true,
     {{"nobody waits for the second operand if a load brings it",
       "!(need_q[i][s].hold && late[i][s])", "!(need_q[i][0].hold && late[i][0])"},
      {"a bet that a load can still lose counts", "wake.bet && wake.bet_won &&", "wake.bet &&"},
      {"an ALU instruction that may still lose its bet counts", "& ~places_i.gone", "& ~places_i.started"},
      {"what has come out of M2 is for everybody", "!(need_q[i][s].m2 && wake_i.sure)", "!wake_i.sure"},
      {"a younger one starts first", "else if (place[0][j] || place[1][j]) before_q[i][j] <= 1'b1;", ""},
      {"a divide starts while another one runs", "free[C_DIV] = !div_q;", "free[C_DIV] = 1'b1;", true},
      {"a multiply starts while the vector unit has the multiplier", "free[C_MUL] = !vec_busy_i;",
       "free[C_MUL] = 1'b1;"},
      {"an instruction that has started announces its result after a flush",
       "flush_i.valid) begin\n      {go_q, div_q,", "flush_i.valid) begin\n      {div_q,"},
      {"after a flush the divider is never free again",
       "flush_i.valid) begin\n      {go_q, div_q,", "flush_i.valid) begin\n      {go_q,", true},
      {"what comes in with a flush stays", "flush_i.valid ? '0 : (valid_q", "(valid_q"},
      {"a divide books two slots", "(from_q[1] != FROM_DIV) && ", "", true},
      {"the crypto unit has its result at the other output", "? FROM_CRYPTO_HI : FROM_CRYPTO_LO",
       "? FROM_CRYPTO_LO : FROM_CRYPTO_HI", true},
      {"the result of SHA and others is taken one cycle too early", ".LATE(1'b1)",
       ".LATE(1'b0)", true},
      {"the round number of the AES key is lost", "x_round_q <= g.round;", "x_round_q <= '0;", true},
      {"the divider gives its result away before it was taken", "(from_q[3] == FROM_DIV);",
       "(from_q[2] == FROM_DIV);", true}}},
};

string tools, build;
using Clock = std::chrono::steady_clock;
constexpr std::chrono::seconds kLimit{1800};  // for all answers that one step needs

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
  Clock::time_point start = {};
};
struct Answer {
  bool ok;
  string text;
};
// Milliseconds until the step has used up its time.
int64_t time_left(const Step& s) {
  return std::chrono::duration_cast<std::chrono::milliseconds>(s.start + kLimit - Clock::now()).count();
}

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
  if (gates) script += "chformal -assert -remove c:h_* c:*.h_*\nchformal -cover -remove\n";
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
  size_t questions = 0;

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
    ++questions;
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

// Keep the clock outside Bitwuzla so even a stuck startup or shutdown is
// bounded. Write to a file since waiting for a line or EOF could also hang.
// Return the wait status, or -1 only for a kill by this watchdog.
int solve_until(string file, const string& log, Clock::time_point deadline) {
  string exe = tools + "/bin/bitwuzla";
  char* argv[] = {exe.data(), file.data(), nullptr};
  posix_spawnattr_t attr;
  posix_spawn_file_actions_t io;
  if (posix_spawnattr_init(&attr) || posix_spawnattr_setpgroup(&attr, 0) ||
      posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP) || posix_spawn_file_actions_init(&io) ||
      posix_spawn_file_actions_addopen(&io, STDOUT_FILENO, log.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600) ||
      posix_spawn_file_actions_adddup2(&io, STDOUT_FILENO, STDERR_FILENO))
    fail("cannot prepare " + exe);
  pid_t pid;
  const int error = posix_spawn(&pid, exe.c_str(), &io, &attr, argv, environ);
  posix_spawn_file_actions_destroy(&io);
  posix_spawnattr_destroy(&attr);
  if (error) fail("cannot run " + exe + ": error " + to_string(error));

  bool killed = false;
  int status;
  for (;;) {
    const pid_t done = waitpid(pid, &status, killed ? 0 : WNOHANG);
    if (done == pid) break;
    if (done < 0 && errno != EINTR) fail("cannot wait for " + exe);
    if (killed) continue;
    const auto now = Clock::now();
    if (now < deadline) {
      std::this_thread::sleep_until(std::min(deadline, now + std::chrono::milliseconds(10)));
    } else if (kill(-pid, SIGKILL) == 0) {
      killed = true;
    } else if (errno != ESRCH) {
      fail("cannot stop " + exe);
    }
  }
  return killed && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL ? -1 : status;
}

// Proofs need every answer and a successful exit.
vector<string> proof_answers(const Step& s, const string& file, size_t questions) {
  const auto end = s.start + kLimit;
  const bool small = s.proof->name == "axi_memeng" || s.proof->name == "ooo_pages";
  for (int attempt = 0; Clock::now() < end; ++attempt) {
    // These single queries normally take seconds. Give a silent stall one
    // fresh process with the same input, within the original step budget.
    const auto start = Clock::now();
    const bool first = small && questions == 1 && attempt == 0;
    const auto deadline = first ? std::min(end, start + std::chrono::seconds(60)) : end;
    const string log = file + (attempt ? ".retry.log" : ".log");
    const int status = solve_until(file, log, deadline);
    const string output = read(log);
    if (status == -1) {
      const bool retry = output.empty() && deadline < end && Clock::now() < end;
      const std::chrono::duration<double> took = Clock::now() - start;
      std::fprintf(stderr, "formal: %s timed out after %.3f s%s\n", file.c_str(), took.count(),
                   retry ? ", retrying silent query once" : "");
      if (retry) continue;
      if (!output.empty()) return {"timeout after partial output, see " + log};
      return {};
    }
    if (WIFSIGNALED(status)) return {"Bitwuzla signal " + to_string(WTERMSIG(status)) + ", see " + log};
    if (status != 0) return {"Bitwuzla exit " + to_string(WEXITSTATUS(status)) + ", see " + log};
    if (Clock::now() >= end) return {};
    const auto answers = lines_of(output);
    if (answers.size() != questions) return {"wrong answer count, see " + log};
    for (const auto& answer : answers)
      if (answer != "unsat" && answer != "sat") return {"invalid solver answer, see " + log};
    return answers;
  }
  return {};
}

// Cover may stop early. Deep bug checks also use the solver's own timer.
vector<string> bitwuzla(const Step& s, const Smt& q, const string& name,
                        const std::function<bool(const string&)>& enough = nullptr) {
  if (s.kind == "prove" && Clock::now() >= s.start + kLimit) return {};
  const string file = s.dir + "/" + name + ".smt2";
  write(file, q.text);
  if (s.kind == "prove") return proof_answers(s, file, q.questions);
  const int64_t left = time_left(s);
  if (left <= 0) return {};
  vector<string> got =
      lines_of(run(tools + "/bin/bitwuzla -t " + to_string(left) + " " + file, nullptr, enough));
  got.erase(std::find(got.begin(), got.end(), "unknown"), got.end());
  return got;
}
// Those that are not proven: first what the solver found wrong or could not
// read, then what it had no time for.
string unproven(const vector<string>& names, const vector<string>& answers) {
  string wrong, late;
  for (size_t i = 0; i < names.size(); i++) {
    const string got = i < answers.size() ? answers[i] : "";
    if (got.empty()) late += " " + names[i];
    else if (got != "unsat") wrong += " " + names[i] + (got == "sat" ? "" : " (" + got + ")");
  }
  return wrong + (late.empty() ? "" : " NO ANSWER IN TIME:" + late);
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
    string left;
    if (s.proof->apart && q == &step) {
      // The facts first. What is proven for state t is known for the rest.
      vector<string> answers(q->asserts.size());
      for (bool fact : {true, false}) {
        for (size_t i = 0; i < q->asserts.size(); i++) {
          if ((q->asserts[i][0] == 'h') != fact) continue;
          const string holds = q->is("a " + to_string(i), state);
          Smt one = *q;
          one.ask("(not " + holds + ")");
          const vector<string> got = bitwuzla(s, one, string(name) + "-" + to_string(i));
          if (!got.empty()) answers[i] = got[0];
          if (answers[i] == "unsat") q->add(holds);
        }
      }
      left = unproven(q->asserts, answers);
    } else {
      Smt all = *q, each = *q;
      all.ask("(not " + q->is("a", state) + ")");
      left = unproven({"all"}, bitwuzla(s, all, name));
      if (left == " all") {
        for (size_t i = 0; i < q->asserts.size(); i++)
          each.ask("(not " + q->is("a " + to_string(i), state) + ")");
        const string names = unproven(q->asserts, bitwuzla(s, each, string(name) + "-each"));
        if (!names.empty()) left = names;
      }
    }
    if (left.empty()) continue;
    proven = false;
    open += string(" ") + name + ":" + left;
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
  std::set<string> open(names.begin(), names.end());
  const vector<string> answers = bitwuzla(s, q, "cover", [&](const string& out) {
    const vector<string> got = lines_of(out);
    if (got.back() == "sat") open.erase(names[(got.size() - 1) % names.size()]);
    return open.empty();
  });
  if (!names.empty() && open.empty()) return {true, to_string(names.size()) + " situations reached"};
  string text = names.empty() ? "NO SITUATIONS IN THE HARNESS" : "NOT REACHED";
  for (const string& name : open) text += " " + name;
  if (answers.size() < size_t(s.proof->depth) * names.size()) text += ", NO ANSWER IN TIME";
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
      // Each cycle alone: the later ones take long, and most bugs need only one.
      Smt one = q;
      one.ask("(not " + kept + "))");
      const vector<string> got = bitwuzla(s, one, "deep");
      if (got == vector<string>{"sat"})
        return {true, "found " + to_string(i) + " cycles after a good state: " + s.bug->what};
      if (got != vector<string>{"unsat"})
        return {false, "NOT FOUND," + unproven({s.bug->what}, got)};
    }
    return {false, "NOT FOUND: " + s.bug->what};
  }
  model(s, true);
  const string out = run(tools + "/bin/yosys-abc -c \"read_aiger " + s.dir + "/model.aig; fold; strash; bmc3 -F " +
                         to_string(s.proof->depth) + " -T " + to_string(time_left(s) / 1000) + "\"");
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

  // Only the proofs that read a file of this list (git diff --name-only). Half of them
  // read the OOO package. Include both decoders, banks, fetch and head arbitration.
  if (const char* list = std::getenv("CHANGED"); list && *list) {
    const string changed = "\n" + read(list) + "\n";
    auto in_list = [&](const string& f) { return changed.find("\n" + f + "\n") != string::npos; };
    const bool flow = in_list(kWorkflow) || in_list(kHere + "run.cpp") || in_list("scripts/install_formal.sh");
    auto same = [&](const Proof* p) {
      for (const string& f : files_of(*p))
        if (in_list(f) && (f != "rtl/ooo/slop_ooo_pkg.sv" || p->name == "ooo_alu" ||
                           p->name == "ooo_decode" || p->name == "ooo_regfile" || p->name == "ooo_exec" ||
                           p->name == "ooo_head" || p->name == "ooo_fetch_look"))
          return false;
      return !flow;
    };
    proofs.erase(std::remove_if(proofs.begin(), proofs.end(), same), proofs.end());
    for (const Proof* p : proofs) std::printf("changed: %s\n", p->name.c_str());
    if (proofs.empty()) std::printf("no proof reads a file that changed\n");
  }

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
      s.start = Clock::now();
      const Answer a = s.kind == "prove" ? prove(s) : s.kind == "cover" ? cover(s) : bug(s);
      const std::chrono::duration<double> took = Clock::now() - s.start;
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
