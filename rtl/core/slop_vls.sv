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
// and skips elements below vstart (and masked-off elements) at one cycle
// each, without an access. On a fault the elements before it are committed
// and vstart is set to the faulting index (resumable traps);
// fault-only-first loads instead trim vl and do not trap unless element 0
// itself faults (RVV 1.0 7.7). Whole-register transfers iterate bytes; their
// vstart (in encoded-EEW elements) is scaled to bytes on entry and back to
// elements on a fault.
//
// Packing (#111). A consecutive access (unit-stride, whole-register, mask,
// fault-only-first; no segments) moves every element that lies in the same
// 64-bit memory word and the same VRF word at once. The first of them is
// active, so a page fault is that element's. A packed access needs a
// cacheable word that the PMP allows as a whole; if not (unpack_o), nothing
// is accessed and the rest of the instruction goes element by element, with
// exact device accesses and exact PMP faults.
`default_nettype none
module slop_vls import slop_pkg::*, slop_cache_pkg::*; #(
    // Cacheable windows, as in the caches
    parameter logic [63:0] C0_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C0_SIZE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] C1_BASE = 64'h0,
    parameter logic [63:0] C1_SIZE = 64'h0,
    // An access starts from registers. If its translation would come in the same
    // cycle, an indexed element takes one cycle more.
    parameter bit          ADDR_REG = FPGA_TIMING
) (
    input  wire         clk_i,
    input  wire         rst_ni,
    input  wire         cache_en_i,
    // The instruction. It stays, with all its operands, until done_o or
    // fault_o (with FPGA_TIMING: and until wait_i is 0).
    input  wire         valid_i,
    input  wire         kill_i,       // an older one traps: write nothing, start again
    /* verilator lint_off UNUSEDSIGNAL */ // only the fields of vector loads and stores
    input  wire ctrl_t  ctrl_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire         vm_i,         // 1 = unmasked
    input  wire [4:0]   vs2_i,        // group of the indices
    input  wire [4:0]   vd_i,         // of the data, also those of a store
    input  wire [2:0]   nf_i,
    input  wire [63:0]  base_i,       // rs1
    input  wire [63:0]  stride_i,     // rs2
    input  wire [2:0]   sew_i,        // vtype
    input  wire [2:0]   lmul_i,
    input  wire [63:0]  vl_i,
    input  wire [63:0]  vstart_i,
    input  wire [511:0] v0_i,
    // Its end, in its last cycle
    output wire         done_o,       // without a trap
    output wire         trim_o,       // and vl becomes elem_o (fault-only-first)
    output wire         fault_o,      // element elem_o traps
    output wire [9:0]   elem_o,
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
    output wire [63:0]  addr_o,       // this virtual address
    output wire         wide_o,       // the PMP has to allow all 8 bytes around it
    output wire [7:0]   mem_be_o,     // bytes of the aligned doubleword
    output wire [63:0]  mem_wdata_o,
    output wire         misalign_o,   // no access: the element traps, whatever its translation says
    output wire         unpack_o,     // no access: its elements come again one by one
    output wire         next_o,       // no access yet, but addr_o is the next one,
    output wire         late_o,       // or its index is still being read
    output wire         blind_o,      // with late_o: the VRF still gives another word than that of the
                                      // index, so addr_o is wrong. Else it is mostly right
    output wire [11:3]  then_o,       // not with next_o: where the one after it goes. Not if it has an
                                      // index, or if elements are skipped
    // What became of it
    /* verilator lint_off UNUSEDSIGNAL */ // FPGA_TIMING only
    input  wire         wait_i,       // the translation is still being looked up
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire         pa_ok_i,      // translated, and the PMP's verdict is known
    input  wire [63:0]  pa_i,
    input  wire         allow_i,      // the PMP allows it
    input  wire         fault_i,      // it faults: page or access fault (never with unpack_o)
    input  wire         mem_done_i,   // memory has answered
    input  wire [63:0]  mem_rdata_i
);
  // VLS_RW (VRF_OREG only): the cycle between an element's VRF
  // read in VLS_RD and its use in VLS_ACC (two-cycle VRF reads).
  localparam logic [1:0] VLS_RD = 2'd0, VLS_ACC = 2'd1, VLS_WO = 2'd2,
                         VLS_RW = 2'd3;
  logic        vls_elem_done;
  logic        vls_whole, vls_strided, vls_indexed, vls_ff, vls_maskls;
  logic        vls_started_q;
  logic [1:0]  vls_ph_q, vls_ph;
  logic [9:0]  vls_i_q, vls_i, vls_vl10, vls_start10;
  logic [2:0]  vls_f_q, vls_f;
  logic [63:0] vls_ea_q, vls_ea;
  logic [63:0] vls_cur, vls_index, vls_step, vls_addr;
  logic [63:0] vls_vl_eff, vls_start_eff;
  logic        vls_vm_eff;
  logic        vls_in_range, vls_act, vls_last_field;
  logic [2:0]  vls_eew_code, vls_idx_eew;
  logic [63:0] vls_seg_q [8];
  assign vls_whole = ctrl_i.bext_op == VLS_WHOLE;
  assign vls_strided = ctrl_i.bext_op == VLS_STRIDED;
  assign vls_indexed = ctrl_i.bext_op == VLS_INDEXED;
  assign vls_ff = ctrl_i.bext_op == VLS_FF;
  assign vls_maskls = ctrl_i.bext_op == VLS_MASK;
  assign vls_idx_eew = (ctrl_i.funct3 == 3'b000) ? 3'd0 :
                       (ctrl_i.funct3 == 3'b101) ? 3'd1 :
                       (ctrl_i.funct3 == 3'b110) ? 3'd2 : 3'd3;
  // Data EEW: bytes for whole-register, SEW for indexed.
  assign vls_eew_code = vls_whole ? 3'd0 :
                        vls_indexed ? sew_i : vls_idx_eew;
  assign vls_vl_eff = vls_whole
      ? {54'd0, ({1'b0, nf_i} + 4'd1), 6'd0}
      : vls_maskls ? ((vl_i + 64'd7) >> 3) : vl_i;
  // Whole-register transfers iterate bytes; vstart counts
  // elements of the encoded EEW, so it is scaled to bytes.
  assign vls_start_eff = !vls_whole ? vstart_i : (vstart_i << vls_idx_eew);
  assign vls_vm_eff = (vls_whole || vls_maskls) ? 1'b1 : vm_i;
  assign vls_vl10 = (vls_vl_eff > 64'd512) ? 10'd512 : vls_vl_eff[9:0];
  assign vls_start10 = (vls_start_eff > 64'd512) ? 10'd512
                                                 : vls_start_eff[9:0];
  // Effective sequencer state (initial values before the
  // first cycle of an instruction).
  assign vls_ph = vls_started_q ? vls_ph_q : VLS_RD;
  assign vls_i = vls_started_q ? vls_i_q : 10'd0;
  assign vls_f = vls_started_q ? vls_f_q : 3'd0;
  assign vls_ea = vls_started_q ? vls_ea_q : base_i;
  assign vls_cur = {54'd0, vls_i};
  assign vls_in_range = vls_i < vls_vl10;
  assign vls_act = vls_in_range && (vls_i >= vls_start10) &&
                   (vls_vm_eff || v0_i[vls_i[8:0]]);
  // Segments (nf>0, non-whole classes) iterate fields inside
  // each element; field f of element i lives in memory right
  // after field f-1 and in the register file at register
  // vd + f*EMUL, element i at EEW.
  logic        vls_seg;
  logic [3:0]  vls_nfields, vls_field_stride;
  logic signed [3:0] vls_emul_log2;
  assign vls_seg = !vls_whole && (nf_i != 3'd0);
  assign vls_nfields = vls_seg
      ? ({1'b0, nf_i} + 4'd1) : 4'd1;
  // EMUL for the destination group: (EEW/SEW)*LMUL.
  always_comb begin
    logic signed [3:0] lmul_log2;
    unique case (lmul_i)
      3'd5: lmul_log2 = -4'sd3;
      3'd6: lmul_log2 = -4'sd2;
      3'd7: lmul_log2 = -4'sd1;
      default: lmul_log2 = 4'(signed'({1'b0, lmul_i}));
    endcase
    vls_emul_log2 = vls_maskls ? 4'sd0
        : (4'(signed'({1'b0, vls_eew_code})) -
           4'(signed'({1'b0, sew_i})) + lmul_log2);
  end
  assign vls_field_stride =
      4'd1 << ((vls_emul_log2 < 0) ? 3'd0 : vls_emul_log2[2:0]);
  assign vls_last_field = ({1'b0, vls_f} == (vls_nfields - 4'd1));
  // VRF word addressing (element idx at width code w in the
  // group at register r; groups wrap mod 32 registers).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [7:0] vls_el_addr(
      input logic [4:0] r, input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    vls_el_addr = {r, 3'b000} + bo[10:3];
  endfunction
  function automatic logic [2:0] vls_el_off(
      input logic [9:0] idx, input logic [2:0] w);
    logic [12:0] bo;
    bo = 13'(idx) << w;
    vls_el_off = bo[2:0];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // Bytes moved up by n lanes, around the word.
  function automatic logic [63:0] vls_rotl(input logic [63:0] d,
                                           input logic [2:0] n);
    vls_rotl = 64'({d, d} >> (7'd64 - {1'b0, n, 3'b000}));
  endfunction
  function automatic logic [63:0] vls_ones(input logic [2:0] w);
    unique case (w)
      3'd0: vls_ones = 64'h0000_0000_0000_00ff;
      3'd1: vls_ones = 64'h0000_0000_0000_ffff;
      3'd2: vls_ones = 64'h0000_0000_ffff_ffff;
      default: vls_ones = 64'hffff_ffff_ffff_ffff;
    endcase
  endfunction
  logic [4:0] vls_freg;
  assign vls_freg = vd_i + 5'({1'b0, vls_f} * vls_field_stride);
  assign re_a_o = valid_i && (vls_ph == VLS_RD) && vls_act && vls_indexed;
  assign raddr_a_o = vls_el_addr(vs2_i, vls_i, vls_idx_eew);
  assign re_c_o = valid_i && (vls_ph == VLS_RD) && vls_act &&
                  ctrl_i.mem_write;
  assign raddr_c_o = vls_el_addr(vls_freg, vls_i, vls_eew_code);
  assign vls_index = (rdata_a_i >> {vls_el_off(vls_i, vls_idx_eew), 3'b000}) &
                     vls_ones(vls_idx_eew);

  // ---- Element group of the current access ----
  // vls_lanes: VRF byte lanes of the active elements in the group that
  // starts at element vls_i; vls_n: elements it steps over. One element
  // unless the access is packed. Computed in RD, used from ACC on.
  logic        vls_pack, vls_slow_q, vls_pack_q;
  logic [2:0]  vls_vo, vls_mo, vls_rot;
  logic [3:0]  vls_room, vls_n, vls_n_q, vls_adv;
  logic [7:0]  vls_v0b, vls_slot_act, vls_lanes, vls_lanes_q;
  assign vls_vo = vls_el_off(vls_i, vls_eew_code);
  assign vls_mo = vls_ea[2:0];
  assign vls_pack = !vls_seg && !vls_strided && !vls_indexed &&
                    !(vls_started_q && vls_slow_q) &&
                    (vls_eew_code != 3'd3) &&
                    !((vls_eew_code == 3'd1) && base_i[0]) &&
                    !((vls_eew_code == 3'd2) && |base_i[1:0]);
  // Bytes up to the end of the memory word or of the VRF word.
  assign vls_room = 4'd8 - {1'b0, (vls_mo > vls_vo) ? vls_mo : vls_vo};
  assign vls_n = vls_pack ? (vls_room >> vls_eew_code) : 4'd1;
  assign vls_v0b = v0_i[{vls_i[8:3], 3'b000} +: 8];
  always_comb begin
    logic [9:0] idx;
    // Elements of the VRF word that holds element vls_i, by slot.
    for (int k = 0; k < 8; k++) begin
      unique case (vls_eew_code)
        3'd0: idx = {vls_i[9:3], 3'(k)};
        3'd1: idx = {vls_i[9:2], 2'(k)};
        3'd2: idx = {vls_i[9:1], 1'(k)};
        default: idx = vls_i;
      endcase
      vls_slot_act[k] = (idx < vls_vl10) && (idx >= vls_start10) &&
                        (vls_vm_eff || vls_v0b[idx[2:0]]);
    end
    for (int b = 0; b < 8; b++) begin
      vls_lanes[b] = vls_slot_act[3'(b) >> vls_eew_code] &&
          (vls_pack ? ((4'(b) >= {1'b0, vls_vo}) &&
                       (4'(b) < ({1'b0, vls_vo} + vls_room)))
                    : ((3'(b) >> vls_eew_code) == (vls_vo >> vls_eew_code)));
    end
  end
  // Elements passed when this group is done: all of them after an
  // access or if none is active, else one (up to the first active one).
  assign vls_adv = (vls_ph != VLS_RD) ? vls_n_q
                 : (vls_lanes == 8'd0) ? vls_n : 4'd1;
  assign vls_step = vls_strided ? stride_i
                  : vls_seg ? ({60'd0, vls_nfields} << vls_eew_code)
                            : ({60'd0, vls_adv} << vls_eew_code);
  always_ff @(posedge clk_i) begin
    if (vls_ph == VLS_RD) begin
      vls_lanes_q <= vls_lanes;
      vls_n_q <= vls_n;
      vls_pack_q <= vls_pack;
    end
  end
  assign vls_addr = (vls_indexed ? (base_i + vls_index) : vls_ea) +
                    ({61'd0, vls_f} << vls_eew_code);
  function automatic logic vls_uneven(input logic [2:0] at, input logic [2:0] w);
    vls_uneven = ((w == 3'd1) && at[0]) || ((w == 3'd2) && |at[1:0]) || ((w == 3'd3) && |at);
  endfunction
  assign next_o = valid_i && (((vls_ph == VLS_RD) && vls_in_range) || (vls_ph == VLS_RW) ||
                              ((vls_ph == VLS_ACC) && !acc_o));
  assign late_o = vls_indexed && (vls_ph != VLS_ACC);
  assign blind_o = (vls_idx_eew == 3'd3) ||
                   ((vls_i != 10'd0) && (vls_el_off(vls_i, vls_idx_eew) == 3'd0));
  // From an access until the next one is announced: all is in registers by then.
  logic [11:0] vls_hop;
  assign vls_hop = (vls_strided && vls_last_field) ? stride_i[11:0]
                                                   : {8'd0, {1'b0, vls_f} + vls_n_q} << vls_eew_code;
  assign then_o = 9'((vls_ea_q[11:0] + vls_hop) >> 3);
  if (ADDR_REG) begin : g_addr
    // An indexed element, whose index is there only in ACC, has its first cycle in
    // ACC for that. With FPGA_TIMING its translation is looked up in that cycle.
    logic [63:0] addr_q;
    logic        uneven_q, acc_q;
    always_ff @(posedge clk_i) begin
      addr_q <= vls_addr;
      uneven_q <= vls_uneven(vls_addr[2:0], vls_eew_code);
      acc_q <= vls_ph == VLS_ACC;
    end
    assign acc_o = valid_i && (vls_ph == VLS_ACC) && (acc_q || !vls_indexed);
    assign addr_o = acc_o ? addr_q : vls_addr;
    assign misalign_o = acc_o && uneven_q;
    assign vls_rot = addr_q[2:0] - vls_vo;
  end else begin : g_addr_off
    assign acc_o = valid_i && (vls_ph == VLS_ACC);
    assign addr_o = vls_addr;
    assign misalign_o = acc_o && vls_uneven(addr_o[2:0], vls_eew_code);
    assign vls_rot = addr_o[2:0] - vls_vo;
  end
  // VRF lane 0 of the element group is memory lane vls_rot.
  assign mem_be_o = 8'({vls_lanes_q, vls_lanes_q} >> (4'd8 - {1'b0, vls_rot}));
  // Store data read from the VRF in RD.
  assign mem_wdata_o = vls_rotl(rdata_c_i, vls_rot);
  assign unpack_o = acc_o && vls_pack_q && pa_ok_i &&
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
  assign trim_o = vls_ff && vls_fault_raw && (vls_cur != 64'd0);
  assign done_o = valid_i &&
                  (trim_o || ((vls_ph == VLS_RD) && !vls_in_range));
  assign fault_o = vls_fault_raw && !trim_o;
  assign elem_o = vls_i;
  assign vstart_o = !fault_o ? 9'd0 :
                    vls_whole ? (vls_i[8:0] >> vls_idx_eew) : vls_i[8:0];
  // Load data write-back: one element group per completed access,
  // or the buffered fields of a segment in the write-out
  // phase. Never while an older instruction traps.
  logic [63:0] vls_ld_wd;
  assign vls_ld_wd = vls_rotl(mem_rdata_i, 3'd0 - vls_rot);
  always_comb begin
    we_o = 1'b0;
    wdata_o = vls_ld_wd;
    if (valid_i && ctrl_i.mem_read && !kill_i) begin
      if (vls_ph == VLS_WO) begin
        we_o = 1'b1;
        wdata_o = vls_seg_q[vls_f];
      end else if (vls_elem_done && !vls_seg) begin
        we_o = 1'b1;
      end
    end
    waddr_o = vls_el_addr(vls_freg, vls_i, vls_eew_code);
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
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
      vls_i_q <= 10'd0;
      vls_ea_q <= 64'd0;
      vls_slow_q <= 1'b0;
    end else if (vls_clear) begin
      vls_started_q <= 1'b0;
      vls_slow_q <= 1'b0;
      vls_ph_q <= VLS_RD;
      vls_f_q <= 3'd0;
    end else begin
      vls_started_q <= 1'b1;
      vls_ph_q <= vls_ph;
      vls_f_q <= vls_f;
      vls_i_q <= vls_i;
      vls_ea_q <= vls_ea;
      unique case (vls_ph)
        VLS_RD: begin
          if (vls_act && re_a_o && hold_i) begin
            // again in the next cycle
          end else if (vls_act) begin
            vls_ph_q <= (VRF_OREG && (re_a_o || re_c_o)) ? VLS_RW : VLS_ACC;
          end else begin
            vls_i_q <= vls_i + 10'(vls_adv);  // skip
            vls_ea_q <= vls_ea + vls_step;
          end
        end
        VLS_ACC: begin
          if (vls_elem_done) begin
            if (!vls_last_field) begin
              vls_f_q <= vls_f + 3'd1;
              vls_ph_q <= VLS_RD;
            end else if (vls_seg && ctrl_i.mem_read) begin
              vls_f_q <= 3'd0;
              vls_ph_q <= VLS_WO;
            end else begin
              vls_f_q <= 3'd0;
              vls_ph_q <= VLS_RD;
              vls_i_q <= vls_i + 10'(vls_adv);
              vls_ea_q <= vls_ea + vls_step;
            end
          end else if (unpack_o) begin
            vls_slow_q <= 1'b1;
            vls_ph_q <= VLS_RD;
          end
        end
        VLS_RW: vls_ph_q <= VLS_ACC;
        default: begin  // VLS_WO
          if (!vls_last_field) begin
            vls_f_q <= vls_f + 3'd1;
          end else begin
            vls_f_q <= 3'd0;
            vls_ph_q <= VLS_RD;
            vls_i_q <= vls_i + 10'd1;
            vls_ea_q <= vls_ea + vls_step;
          end
        end
      endcase
    end
  end
  // Segment field buffer (no reset needed: written before read).
  always_ff @(posedge clk_i) begin
    if (vls_elem_done && vls_seg && ctrl_i.mem_read) begin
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
  assign wide_o = (vls_eew_code[1:0] == 2'b11) || (acc_o && vls_pack_q) ||
      (valid_i && vls_whole && (vls_idx_eew == 3'd3) &&
       (base_i[2:0] == 3'd0) && pmp_el_off0);
endmodule
`default_nettype wire
