// Vector load/store sequencer: makes the memory accesses of one vector load
// or store, one at a time, on the caller's way to memory (MMU, PMP, data
// port). For each it gives an address and learns what became of it.
//
// All classes (unit-stride, strided, indexed, segment, whole-register,
// mask, fault-only-first) step one element (one field of a segment) at a
// time, with no register-group snapshots: index and store-data elements are
// read from the VRF word ports in an RD cycle, the access happens in an ACC
// cycle (held across translation misses), and each completed load element is
// written straight back to the VRF with byte enables. Segment loads buffer
// the fields of one element and write them out after the last field, so a
// fault never leaves a partial segment. Element addresses advance by
// accumulation (no address multiplier); the loop always starts at element 0
// and passes elements below vstart (and masked-off elements) at one cycle
// each, without an access. On a fault the elements before it are committed
// and vstart is set to the faulting index (resumable traps);
// fault-only-first loads instead trim vl and do not trap unless element 0
// itself faults (RVV 1.0 7.7). Whole-register transfers iterate bytes; their
// vstart (in encoded-EEW elements) is scaled to bytes on entry and back to
// elements on a fault.
//
// Packing (#111). A consecutive access (unit-stride, whole-register, mask,
// fault-only-first; no segments) moves every element that lies in the same
// 64-bit memory word and the same VRF word at once, if one of them is active.
// All lie in one page, so a page fault is that of the first active one. A
// packed access needs a cacheable word that the PMP allows as a whole; if not
// (unpack_o), nothing is accessed and the rest of the instruction goes element
// by element, with exact device accesses and exact PMP faults.
//
// Where the next group lies follows from this one alone, whether it is accessed
// or not. So VLS_RD puts that into registers, and the answer of memory, which
// comes late in its cycle, only moves the phase and the field.
`default_nettype none
module slop_vls import slop_pkg::*, slop_cache_pkg::*, slop_vec_pkg::vls_ctl_t; #(
    // Cacheable windows, as in the caches
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0,
    // An access starts from registers. If its translation would come in the same
    // cycle, an indexed element takes one cycle more.
    parameter bit          ADDR_REG = FPGA_TIMING,
    // rdata_a_i comes from in front of its output register, so in VLS_RW. Then the address of an
    // indexed element is made there. Only with VRF_OREG and ADDR_REG.
    parameter bit          INDEX_EARLY = 1'b0
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         cache_en_i,
    // The instruction. It stays, with all its operands, until done_o or
    // fault_o (with FPGA_TIMING: and until wait_i is 0).
    input  wire         valid_i,
    input  wire         kill_i,       // an older one traps: write nothing, start again
    input  wire vls_ctl_t ctl_i,      // vls_ctl() of the instruction, vtype, vl and vstart
    input  wire [4:0]   vs2_i,        // group of the indices
    input  wire [4:0]   vd_i,         // of the data, also those of a store
    input  wire [63:0]  base_i,       // rs1
    input  wire [63:0]  stride_i,     // rs2
    input  wire [511:0] v0_i,
    // Its end, in its last cycle
    output wire         done_o,       // without a trap
    output wire         trim_o,       // and vl becomes elem_o (fault-only-first)
    output wire         fault_o,      // element elem_o traps
    output wire [9:0]   elem_o,
    output wire [2:0]   low_o,        // lowest bits of its address: the others are those of addr_o
    output wire [8:0]   vstart_o,     // vstart after it
    // VRF, as in slop_vec. A: indices, C: store data
    output wire         re_a_o,
    output wire [7:0]   raddr_a_o,
    input  wire [63:0]  rdata_a_i,
    input  wire         hold_i,       // the index cannot be read in this cycle
    output wire         re_c_o,
    output wire [7:0]   raddr_c_o,
    input  wire [63:0]  rdata_c_i,
    output logic        we_o,
    output logic [7:0]  waddr_o,
    output logic [7:0]  wbe_o,
    output logic [63:0] wdata_o,
    // The access
    output wire         acc_o,        // now, at
    output wire [63:0]  addr_o,       // this virtual address, where the group begins
    output wire         wide_o,       // the PMP has to allow all 8 bytes around it
    output wire [7:0]   mem_be_o,     // bytes of the aligned doubleword
    output wire [63:0]  mem_wdata_o,
    output wire         misalign_o,   // no access: the element traps, whatever its translation says
    output wire         packed_o,     // several elements at once. If that is refused, it does not trap:
    output wire         unpack_o,     // no access: its elements come again one by one
    output wire         next_o,       // no access yet, but addr_o is the next one,
    output wire         late_o,       // or its index is still being read
    output wire [11:3]  then_o,       // not with next_o: where the one after it goes. Not if it has an
                                      // index, or if elements are skipped
    // What became of it
    /* verilator lint_off UNUSEDSIGNAL */ // FPGA_TIMING only
    input  wire         wait_i,       // the translation is still being looked up
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire         pa_ok_i,      // translated, and the PMP's verdict is known
    input  wire [63:0]  pa_i,
    input  wire         allow_i,      // the PMP allows it
    input  wire         fault_i,      // it faults: page or access fault (the latter never with packed_o)
    input  wire         mem_done_i,   // memory has answered
    input  wire [63:0]  mem_rdata_i
);
  // VLS_RW (VRF_OREG only): the cycle between an element's VRF
  // read in VLS_RD and its use in VLS_ACC (two-cycle VRF reads).
  localparam logic [1:0] VLS_RD = 2'd0, VLS_ACC = 2'd1, VLS_WO = 2'd2,
                         VLS_RW = 2'd3;
  logic        vls_elem_done;
  logic        vls_started_q;
  logic [1:0]  vls_ph_q, vls_ph;
  logic [2:0]  vls_f_q, vls_f;
  // The next group. In VLS_RD that is the one that is looked at.
  logic [9:0]  vls_b_q, vls_x_q;         // its place in the registers and that of its index, in bytes
  logic [63:0] vls_el_q;                 // its address
  logic [63:0] vls_ea_q, vls_ea;         // address of the next access: the next group or the next field
  // The access
  logic [9:0]  vls_at_q;                 // place of its first active element
  logic [63:0] vls_index, vls_addr;
  logic        vls_in_range, vls_new, vls_some, vls_again, vls_last_field;
  logic [63:0] vls_seg_q [8];
  // Between two instructions phase, element and field are at their first values.
  assign vls_ph = vls_ph_q;
  assign vls_f = vls_f_q;
  assign vls_ea = vls_started_q ? vls_ea_q : base_i;
  // Is there a next group? Known when its place is, since much waits for that: vls_b_q < len.
  logic        vls_in_q;
  assign vls_in_range = vls_started_q ? vls_in_q : ctl_i.some;
  assign vls_new = (vls_ph == VLS_RD) && (vls_f == 3'd0);
  // Segments (nf>0, non-whole classes) iterate fields inside
  // each element; field f of element i lives in memory right
  // after field f-1 and in the register file at register
  // vd + f*EMUL, element i at EEW.
  assign vls_last_field = vls_f == ctl_i.last_field;
  // Word of the VRF with this byte of the group at register r (groups wrap mod 32 registers).
  function automatic logic [7:0] vls_word(input logic [4:0] r, input logic [9:3] row);
    vls_word = {r, 3'b000} + {1'b0, row};
  endfunction
  // Bytes moved up or down by n lanes, around the word: by 4, by 2 and by 1.
  function automatic logic [63:0] vls_rotl(input logic [63:0] d,
                                           input logic [2:0] n);
    logic [63:0] by4, by2;
    by4 = n[2] ? {d[31:0], d[63:32]} : d;
    by2 = n[1] ? {by4[47:0], by4[63:48]} : by4;
    vls_rotl = n[0] ? {by2[55:0], by2[63:56]} : by2;
  endfunction
  function automatic logic [63:0] vls_rotr(input logic [63:0] d,
                                           input logic [2:0] n);
    logic [63:0] by4, by2;
    by4 = n[2] ? {d[31:0], d[63:32]} : d;
    by2 = n[1] ? {by4[15:0], by4[63:16]} : by4;
    vls_rotr = n[0] ? {by2[7:0], by2[63:8]} : by2;
  endfunction
  // The same for one bit per lane.
  function automatic logic [7:0] vls_turn(input logic [7:0] d, input logic [2:0] n);
    logic [7:0] by4, by2;
    by4 = n[2] ? {d[3:0], d[7:4]} : d;
    by2 = n[1] ? {by4[5:0], by4[7:6]} : by4;
    vls_turn = n[0] ? {by2[6:0], by2[7]} : by2;
  endfunction
  // The number of the element at this byte. Choices and not shifters, here and for the sizes below:
  // two shifters that never work in the same cycle become one, and then what says whose turn it
  // is stands in front of both. That made the next instruction wait for the last group of this one.
  function automatic logic [9:0] vls_number(input logic [9:0] at, input logic [2:0] w);
    unique case (w)
      3'd0:    vls_number = at;
      3'd1:    vls_number = {1'b0, at[9:1]};
      3'd2:    vls_number = {2'b00, at[9:2]};
      default: vls_number = {3'b000, at[9:3]};
    endcase
  endfunction
  function automatic logic [3:0] vls_bytes(input logic [2:0] w);
    vls_bytes = {w == 3'd3, w == 3'd2, w == 3'd1, w == 3'd0};
  endfunction
  logic [3:0] vls_size, vls_idx_size;    // bytes of an element and of an index
  assign vls_size = vls_bytes(ctl_i.eew);
  assign vls_idx_size = vls_bytes(ctl_i.idx_eew);
  // The first register of this field: counted, not multiplied.
  logic [4:0] vls_freg, vls_freg_q;
  logic       vls_f_step;
  assign vls_f_step = vls_elem_done || (vls_ph == VLS_WO);
  assign vls_freg = (vls_f == 3'd0) ? vd_i : vls_freg_q;
  always_ff @(posedge clk_i)
    if (vls_f_step) vls_freg_q <= vls_freg + {1'b0, ctl_i.field_stride};
  // Also for a group without an active element: that is known late, and then nobody uses the word.
  // Not behind the last one: the first hint of the in-order core comes from the index that is still there.
  logic       vls_idx;                   // the address needs an index. Later fields follow the first
  logic [2:0] vls_xo, vls_xo_q;          // the byte of its word where the index begins
  assign vls_idx = ctl_i.indexed && (vls_f == 3'd0);
  assign re_a_o = valid_i && vls_new && vls_in_range && ctl_i.indexed;
  assign raddr_a_o = vls_word(vs2_i, vls_x_q[9:3]);
  assign re_c_o = valid_i && (vls_ph == VLS_RD) && !ctl_i.load;
  assign raddr_c_o = vls_word(vls_freg, vls_new ? vls_b_q[9:3] : vls_at_q[9:3]);
  // With ADDR_REG nobody looks at the address before ACC: the place comes from a register then.
  assign vls_xo = (!ADDR_REG && vls_new) ? vls_x_q[2:0] : vls_xo_q;
  // An index lies at a multiple of its size, so its higher bytes have fewer places than the lowest
  // one: eight, four, two and one.
  always_comb begin
    vls_index = 64'd0;
    for (int k = 0; k < 8; k++) begin
      vls_index[k] = rdata_a_i[{vls_xo, 3'(k)}];
      vls_index[8 + k] = (ctl_i.idx_eew != 3'd0) && rdata_a_i[{vls_xo[2:1], 1'b1, 3'(k)}];
    end
    for (int k = 0; k < 16; k++) vls_index[16 + k] = ctl_i.idx_eew[1] && rdata_a_i[{vls_xo[2], 1'b1, 4'(k)}];
    if (ctl_i.idx_eew[1:0] == 2'd3) vls_index[63:32] = rdata_a_i[63:32];
  end

  // ---- Element group of the current access ----
  // vls_lanes: VRF byte lanes of the active elements in the group that
  // starts at vls_b_q. One element unless the access is packed. Computed in RD, used from ACC on.
  logic        vls_pack, vls_slow_q, vls_pack_q;
  logic [2:0]  vls_vo, vls_rot;
  logic [7:0]  vls_mask, vls_lanes, vls_lanes_q;
  assign vls_vo = vls_b_q[2:0];
  assign vls_pack = ctl_i.packs && !vls_slow_q &&
                    !((ctl_i.eew == 3'd1) && base_i[0]) &&
                    !((ctl_i.eew == 3'd2) && |base_i[1:0]);
  // Packed, a group ends with the memory word or with the VRF word. In the memory a border lies in
  // front of the first lane k with base + k = 8, and the group has the lanes from its first one on that
  // lie on the same side. So the lanes, and where the next group begins, are functions of six bits,
  // without a sum.
  logic [7:0] vls_far, vls_group;        // lanes behind the border; lanes of the group, active or not
  logic       vls_far_o;                 // the group is behind it
  logic [9:0] vls_b_n;                   // where the next one begins in the registers
  logic [2:0] vls_neg, vls_next_o;       // 8 - base, vls_vo + vls_size
  always_comb for (int k = 0; k < 8; k++) vls_far[k] = base_i[2:0] > 3'(7 - k);
  assign vls_far_o = vls_far[vls_vo];
  always_comb
    for (int k = 0; k < 8; k++)
      vls_group[k] = vls_pack ? (3'(k) >= vls_vo) && (vls_far[k] == vls_far_o)
                              : (3'(k) >> ctl_i.eew) == (vls_vo >> ctl_i.eew);
  assign vls_neg = {base_i[2] ^ (|base_i[1:0]), base_i[1] ^ base_i[0], base_i[0]};
  always_comb
    unique case (ctl_i.eew)
      3'd0:    vls_next_o = {vls_vo[2] ^ (&vls_vo[1:0]), vls_vo[1] ^ vls_vo[0], !vls_vo[0]};
      3'd1:    vls_next_o = {vls_vo[2] ^ vls_vo[1], !vls_vo[1], vls_vo[0]};
      3'd2:    vls_next_o = {!vls_vo[2], vls_vo[1:0]};
      default: vls_next_o = vls_vo;
    endcase
  assign vls_b_n = {vls_b_q[9:3] + {6'd0, vls_group[7]},
                    !vls_pack ? vls_next_o : vls_group[7] ? 3'd0 : vls_neg};
  logic       vls_in_n;                  // vls_b_n < len: its word is the same one or the next
  always_comb begin
    logic below, same, next_same, low;
    below = vls_b_q[9:3] < ctl_i.len[9:3];
    same = vls_b_q[9:3] == ctl_i.len[9:3];
    next_same = (vls_b_q[9:3] + 7'd1) == ctl_i.len[9:3];
    low = vls_b_n[2:0] < ctl_i.len[2:0];
    vls_in_n = vls_group[7] ? next_same ? low : below : below || (same && low);
  end
  // The elements of a VRF word have their mask bits in one byte of v0. The next byte is
  // fetched when the group ends the last word of this one: with 1 << eew words to a byte.
  // A masked instruction does not write v0. The next byte is counted, beside vls_mask_q.
  logic [5:0]  vls_v0b_q, vls_v0b_at_q;  // the next byte, and that of vls_mask_at_q
  /* verilator lint_off UNUSEDSIGNAL */
  logic [9:0]  vls_no;                   // number of the element at vls_b_q
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]  vls_mask_q, vls_mask_at_q, vls_mask_n;
  logic        vls_mask_ends;
  assign vls_no = vls_number(vls_b_q, ctl_i.eew);
  always_comb for (int k = 0; k < 8; k++) vls_mask_n[k] = v0_i[{vls_v0b_q, 3'(k)}];
  assign vls_mask = vls_started_q ? vls_mask_q : v0_i[7:0];
  assign vls_mask_ends = vls_group[7] &&
                         (&(vls_b_q[5:3] | (3'b111 << ctl_i.eew)));
  always_comb begin
    logic       before_end, at_end, behind_first, at_first;
    logic [2:0] no;
    before_end = vls_b_q[9:3] < ctl_i.len[9:3];
    at_end = vls_b_q[9:3] == ctl_i.len[9:3];
    behind_first = vls_b_q[9:3] > ctl_i.first[9:3];
    at_first = vls_b_q[9:3] == ctl_i.first[9:3];
    for (int k = 0; k < 8; k++) begin
      unique case (ctl_i.eew)
        3'd0: no = 3'(k);
        3'd1: no = {vls_b_q[3], 2'(k >> 1)};
        3'd2: no = {vls_b_q[4:3], 1'(k >> 2)};
        default: no = vls_b_q[5:3];
      endcase
      vls_lanes[k] = vls_group[k] && (ctl_i.unmasked || vls_mask[no]) &&
                     (before_end || (at_end && (3'(k) < ctl_i.len[2:0]))) &&
                     (behind_first || (at_first && (3'(k) >= ctl_i.first[2:0])));
    end
  end
  assign vls_some = vls_lanes != 8'd0;
  // An indexed element is alone in its group. So whether it is active is known without the lanes:
  // all that moves to the next group waits for this.
  logic        vls_active;
  assign vls_active = vls_in_range && (ctl_i.unmasked || vls_mask[vls_no[2:0]]) && (vls_b_q >= ctl_i.first);
  assign vls_again = vls_active && ctl_i.indexed && hold_i;   // the same in the next cycle
  function automatic logic [2:0] vls_lowest(input logic [7:0] lanes);
    vls_lowest = 3'd0;
    for (int k = 7; k >= 0; k--) if (lanes[k]) vls_lowest = 3'(k);
  endfunction
  // Where the next group begins, and what comes behind this access: the next field or that group.
  // Packed: with the next memory word, or behind the border, where the registers begin a new word.
  logic [63:0] vls_el_n, vls_then, vls_acc_addr;
  assign vls_el_n = {vls_ea[63:3], vls_pack ? 3'd0 : vls_ea[2:0]} +
                    (ctl_i.strided ? stride_i : {57'd0, !vls_pack ? ctl_i.step : vls_far_o ? {4'd0, base_i[2:0]} : 7'd8});
  assign vls_then = vls_last_field ? vls_el_q : vls_acc_addr + {60'd0, vls_size};
  always_ff @(posedge clk_i) begin
    vls_in_q <= unpack_o || ((vls_new && !vls_again) ? vls_in_n : vls_in_range);
    vls_mask_q <= unpack_o ? vls_mask_at_q
                : (vls_new && !vls_again && vls_mask_ends) ? vls_mask_n : vls_mask;
    if (vls_new) begin
      vls_mask_at_q <= vls_mask;
      vls_v0b_at_q <= vls_v0b_q;
      vls_at_q <= {vls_b_q[9:3], vls_lowest(vls_lanes)};
      vls_lanes_q <= vls_lanes;
      vls_pack_q <= vls_pack;
      vls_xo_q <= vls_x_q[2:0];
      vls_el_q <= vls_el_n;
      vls_ea_q <= vls_el_n;
    end else if (ctl_i.seg ? acc_o : unpack_o) begin
      vls_ea_q <= ctl_i.seg ? vls_then : {vls_acc_addr[63:3], low_o};
    end
  end
  // One sum for all, and the choice in front of it: the index comes late, straight from the registers.
  assign vls_addr = ((vls_idx || !vls_started_q) ? base_i : vls_ea_q) + (vls_idx ? vls_index : 64'd0);
  function automatic logic vls_uneven(input logic [2:0] at, input logic [2:0] w);
    vls_uneven = ((w == 3'd1) && at[0]) || ((w == 3'd2) && |at[1:0]) || ((w == 3'd3) && |at);
  endfunction
  assign next_o = valid_i && (((vls_ph == VLS_RD) && (vls_in_range || !vls_new)) || (vls_ph == VLS_RW) ||
                              ((vls_ph == VLS_ACC) && !acc_o));
  assign late_o = vls_idx && (vls_ph != VLS_ACC);
  assign then_o = vls_then[11:3];
  // The address of VLS_RD stays for the access. That of an indexed element is known only in ACC,
  // with INDEX_EARLY from a register. With ADDR_REG its first cycle in ACC is for that, and with
  // FPGA_TIMING its translation is looked up in that cycle.
  logic        vls_kept, acc_q, uneven, uneven_q;
  logic [2:0]  rot, rot_q;
  logic [63:0] addr_q;
  assign vls_kept = (vls_ph != VLS_RD) &&
                    (!vls_idx || (INDEX_EARLY ? vls_ph != VLS_RW : ADDR_REG && acc_q));
  assign uneven = vls_uneven(vls_addr[2:0], ctl_i.eew);
  assign rot = vls_addr[2:0] - (vls_new ? vls_vo : vls_at_q[2:0]);
  always_ff @(posedge clk_i) begin
    acc_q <= vls_ph == VLS_ACC;
    if (!vls_kept) {addr_q, uneven_q, rot_q} <= {vls_addr, uneven, rot};
  end
  assign acc_o = valid_i && (vls_ph == VLS_ACC) && (!ADDR_REG || !vls_idx || acc_q);
  // With INDEX_EARLY nothing that leaves here comes from the sum. In VLS_RW nobody looks: late_o.
  assign addr_o = INDEX_EARLY ? ((vls_ph == VLS_RD) ? vls_ea : addr_q) : vls_kept ? addr_q : vls_addr;
  assign misalign_o = acc_o && ((ADDR_REG || vls_kept) ? uneven_q : uneven);
  assign vls_rot = (ADDR_REG || vls_kept) ? rot_q : rot;
  assign vls_acc_addr = (ADDR_REG || vls_kept) ? addr_q : vls_addr;   // addr_o, as long as acc_o
  // VRF lane 0 of the element group is memory lane vls_rot.
  assign mem_be_o = vls_turn(vls_lanes_q, vls_rot);
  // Store data read from the VRF in RD.
  assign mem_wdata_o = vls_rotl(rdata_c_i, vls_rot);
  assign packed_o = acc_o && vls_pack_q;
  assign unpack_o = packed_o && pa_ok_i &&
      (!allow_i ||
       !pma_cacheable(pa_i, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE));
  assign vls_elem_done = acc_o && !misalign_o && !unpack_o &&
                         pa_ok_i && allow_i &&
                         !(|pa_i[63:56]) && mem_done_i;
  // Fault-only-first: a fault after at least one completed
  // element trims vl to the faulting index, no trap.
  logic vls_fault_raw;
  assign vls_fault_raw = valid_i && (fault_i || misalign_o);
  // RVV 1.0 7.7: only a fault on element 0 traps; a fault on
  // any later element (even if element 0 was masked off or
  // below vstart) trims vl to that index.
  assign trim_o = ctl_i.ff && vls_fault_raw && (vls_at_q != 10'd0);
  assign done_o = valid_i &&
                  (trim_o || (vls_new && !vls_in_range));
  assign fault_o = vls_fault_raw && !trim_o;
  assign elem_o = vls_number(vls_at_q, ctl_i.eew);
  assign low_o = vls_at_q[2:0] + vls_rot;
  assign vstart_o = !fault_o ? 9'd0 : 9'(vls_number(vls_at_q, ctl_i.whole ? ctl_i.idx_eew : ctl_i.eew));
  // Load data write-back: one element group per completed access,
  // or the buffered fields of a segment in the write-out
  // phase. Never while an older instruction traps.
  logic [63:0] vls_ld_wd;
  assign vls_ld_wd = vls_rotr(mem_rdata_i, vls_rot);
  always_comb begin
    we_o = 1'b0;
    wdata_o = vls_ld_wd;
    if (valid_i && ctl_i.load && !kill_i) begin
      if (vls_ph == VLS_WO) begin
        we_o = 1'b1;
        wdata_o = vls_seg_q[vls_f];
      end else if (vls_elem_done && !ctl_i.seg) begin
        we_o = 1'b1;
      end
    end
    waddr_o = vls_word(vls_freg, vls_at_q[9:3]);
    wbe_o = vls_lanes_q;
  end

  // The sequence ends with the instruction leaving MEM. FPGA_TIMING
  // (#53): an element can be held in ACC while its translation is
  // looked up (registered in the MMU); a fault or trim seen then ends the
  // sequence only once the translation resolves and MEM moves on
  // (main's sequencer would restart at element 0 meanwhile).
  // Off: main's condition as written (same netlist as main).
  logic vls_clear;
  if (FPGA_TIMING) begin : g_vls_end
    logic vls_end;
    assign vls_end = (done_o || fault_o) && !wait_i;
    assign vls_clear = !valid_i || vls_end || kill_i;
  end else begin : g_vls_end_off
    assign vls_clear = !valid_i || done_o || fault_o || kill_i;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      vls_started_q <= 1'b0;
      vls_slow_q <= 1'b0;
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
      vls_b_q <= 10'd0;
      vls_x_q <= 10'd0;
      vls_v0b_q <= 6'd1;
    end else if (vls_clear) begin
      vls_started_q <= 1'b0;
      vls_slow_q <= 1'b0;
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
      vls_b_q <= 10'd0;
      vls_x_q <= 10'd0;
      vls_v0b_q <= 6'd1;
    end else begin
      vls_started_q <= 1'b1;
      if (vls_new && !vls_again) begin
        vls_b_q <= vls_b_n;
        vls_x_q <= vls_x_q + {6'd0, vls_idx_size};
        if (vls_mask_ends) vls_v0b_q <= vls_v0b_q + 6'd1;
      end
      if (unpack_o) begin
        vls_slow_q <= 1'b1;
        vls_b_q <= vls_at_q;             // back to the first active element
        vls_v0b_q <= vls_v0b_at_q;
      end
      if (vls_f_step) vls_f_q <= vls_last_field ? 3'd0 : vls_f + 3'd1;
      unique case (vls_ph)
        VLS_RD: if (!vls_new || (vls_some && !vls_again))
          vls_ph_q <= (VRF_OREG && (vls_idx || !ctl_i.load)) ? VLS_RW : VLS_ACC;
        VLS_RW: vls_ph_q <= VLS_ACC;
        VLS_ACC: begin
          if (vls_elem_done && vls_last_field && ctl_i.seg && ctl_i.load) vls_ph_q <= VLS_WO;
          else if (vls_elem_done || unpack_o) vls_ph_q <= VLS_RD;
        end
        default: if (vls_last_field) vls_ph_q <= VLS_RD;  // VLS_WO
      endcase
    end
  end
  // Segment field buffer (no reset needed: written before read).
  always_ff @(posedge clk_i) begin
    if (vls_elem_done && ctl_i.seg && ctl_i.load) begin
      vls_seg_q[vls_f] <= vls_ld_wd;
    end
  end

  // PMP checks both words of an 8-byte access. Whole-register loads
  // with EEW=64 move bytes but their elements are 8-byte accesses: the
  // first byte of each element (base 8-byte aligned) is checked as the
  // whole element, so a split element faults there (tval = element
  // address, vstart = its index), as on Spike and Sail. A misaligned
  // base keeps per-byte checks (a misaligned element may be split).
  // FPGA_TIMING (#53): the element's byte offset comes from pa_i
  // (flops) instead of the addr_o adder, so the PMP
  // check still starts from flops. The page offset is the same in the
  // VA and the PA, and the PMP verdict is only used with pa_ok_i, when
  // pa_i is this access's own translation.
  logic pmp_el_off0;
  if (FPGA_TIMING) begin : g_pmp_wide
    assign pmp_el_off0 = (pa_i[2:0] == 3'd0);
  end else begin : g_pmp_wide_off
    assign pmp_el_off0 = (addr_o[2:0] == 3'd0);
  end
  // A packed access is checked as the 8-byte word it reads or writes.
  assign wide_o = (ctl_i.eew[1:0] == 2'b11) || packed_o ||
      (valid_i && ctl_i.whole && (ctl_i.idx_eew == 3'd3) &&
       (base_i[2:0] == 3'd0) && pmp_el_off0);

`ifndef SYNTHESIS
  // What is counted from group to group is what the number of the element says.
  logic       chk_live_q;
  logic [9:0] chk_elem;
  assign chk_elem = vls_b_q >> ctl_i.eew;
  // A group has the bytes up to the end of the memory word or of the VRF word.
  logic [2:0] chk_mo;
  logic [3:0] chk_n;
  assign chk_mo = base_i[2:0] + vls_vo;
  assign chk_n = vls_pack ? 4'd8 - {1'b0, (chk_mo > vls_vo) ? chk_mo : vls_vo} : 4'd1 << ctl_i.eew;
  initial chk_live_q = 1'b0;
  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) chk_live_q <= 1'b1;
    else if (chk_live_q && valid_i) begin
      if (acc_o && ((mem_be_o != 8'({vls_lanes_q, vls_lanes_q} >> (4'd8 - {1'b0, vls_rot}))) ||
                    (mem_wdata_o != 64'({rdata_c_i, rdata_c_i} >> (7'd64 - {1'b0, vls_rot, 3'b000}))) ||
                    (vls_ld_wd != 64'({mem_rdata_i, mem_rdata_i} >> {vls_rot, 3'b000}))))
        $error("slop_vls: bytes are not moved by %0d lanes", vls_rot);
      if (packed_o && pa_ok_i && (!allow_i || (|pa_i[63:56])) && !unpack_o)
        $error("slop_vls: a packed access is refused, but not unpacked");
      if (we_o && (re_a_o || re_c_o)) $error("slop_vls: reads and writes the registers in one cycle");
      if (vls_freg != vd_i + 5'({1'b0, vls_f} * ctl_i.field_stride))
        $error("slop_vls: field %0d is not at register %0d", vls_f, vls_freg);
      if (vls_new && vls_in_range && ((vls_b_n != vls_b_q + 10'(chk_n)) ||
          (vls_group != 8'(((16'd1 << chk_n) - 16'd1) << vls_vo))))
        $error("slop_vls: the group at byte %0d does not have %0d bytes", vls_b_q, chk_n);
      if (vls_new && (vls_in_range != (vls_b_q < ctl_i.len)))
        $error("slop_vls: is byte %0d of %0d the next one?", vls_b_q, ctl_i.len);
      if (vls_new && vls_in_range && !ctl_i.indexed && (vls_ea !=
          base_i + 64'(chk_elem) * (ctl_i.strided ? stride_i : 64'(ctl_i.step))))
        $error("slop_vls: element %0d is not at %h", chk_elem, vls_ea);
      if (vls_new && ctl_i.indexed && (vls_active != vls_some))
        $error("slop_vls: is the indexed element %0d active?", chk_elem);
      if (vls_new && vls_in_range && ctl_i.indexed && (vls_x_q != (chk_elem << ctl_i.idx_eew)))
        $error("slop_vls: the index of element %0d is not at byte %0d", chk_elem, vls_x_q);
      if (vls_new && vls_in_range && !ctl_i.unmasked && (vls_mask != v0_i[{chk_elem[8:3], 3'b000} +: 8]))
        $error("slop_vls: element %0d has the wrong byte of the mask", chk_elem);
      if (vls_new && vls_in_range && (vls_v0b_q != chk_elem[8:3] + 6'd1))
        $error("slop_vls: element %0d has another byte of the mask in front of byte %0d", chk_elem, vls_v0b_q);
      if ((vls_ph == VLS_ACC) && vls_idx &&
          (vls_index != ((rdata_a_i >> {vls_xo, 3'b000}) & ((64'd1 << (7'd8 << ctl_i.idx_eew)) - 64'd1))))
        $error("slop_vls: %h is not the index at byte %0d", vls_index, vls_xo);
      if (INDEX_EARLY && (vls_ph == VLS_ACC) && vls_idx && (addr_q != base_i + vls_index))
        $error("slop_vls: an address was made before its index was there");
      if ((done_o || fault_o) && ((elem_o != (vls_at_q >> ctl_i.eew)) || (fault_o &&
          (vstart_o != 9'(vls_at_q >> (ctl_i.whole ? ctl_i.idx_eew : ctl_i.eew))))))
        $error("slop_vls: byte %0d belongs to another element than %0d", vls_at_q, elem_o);
    end
`endif
endmodule
`default_nettype wire
