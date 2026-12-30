// Boundary of the optional vector unit (#192, #193). Its engines can
// return any data or status. Check the control applied to those replies,
// including an arbitrary preceding vector register write from a load.
`default_nettype none
module fv_ooo_vec import slop_pkg::*; (
    input wire clk_i, rst_ni, held_i, wait_i, access_i, pa_ok_i, pa_allow_i,
    input wire [63:0] pa_i, vtype_i, scalar_i, vstart_i,
    input wire [1:0][63:0] opnd_i,
    input wire [31:0] insn_i,
    input wire ctrl_t ctrl_i,
    output wire ok
);
  slop_ooo_vec dut (.clk_i, .rst_ni, .held_i, .wait_i, .access_i, .pa_ok_i,
      .pa_allow_i, .pa_i, .vtype_i, .scalar_i, .vstart_i, .opnd_i, .insn_i, .ctrl_i);

  // A scalar taken from an FP register must be NaN-boxed for SEW=32.
  wire [63:0] src = held_i ? opnd_i[0] : scalar_i;
  wire box = ctrl_i.fp_rs1 && vtype_i[5:3] == 2 && !(&src[63:32]);
  wire operand = dut.scalar == (box ? 64'hffff_ffff_7fc0_0000 : src);

  // Distinguish an immediate AVL of zero from rs1=x0. With rs1=x0,
  // rd decides whether vl should be preserved or set to VLMAX.
  wire immediate = ctrl_i.fpu_aux == 1;
  wire [63:0] avl = immediate ? 64'(insn_i[19:15]) : opnd_i[0];
  wire [63:0] vtype = immediate ? 64'(insn_i[29:20]) :
                      ctrl_i.fpu_aux == 0 ? 64'(insn_i[30:20]) : opnd_i[1];
  wire [1:0] action = immediate || insn_i[19:15] != 0 ? 0 : insn_i[11:7] == 0 ? 1 : 2;
  wire settings = dut.vset_avl_o == avl && dut.vset_vtype_o == vtype &&
                  {dut.vset_max_o, dut.vset_keep_o} == action;

  // The writer on a memory operation is the previous load response.
  // An arithmetic operation writes immediately. Hold a matching index.
  logic valid_q;
  logic [79:0] write_q;
  always_ff @(posedge clk_i) begin
    valid_q <= rst_ni && dut.ls_we;
    write_q <= {dut.ls_wa, dut.ls_wbe, dut.ls_wd};
  end
  wire pending = rst_ni && valid_q;
  wire enabled = access_i ? pending : dut.vu_we;
  wire [79:0] write = access_i ? write_q : {dut.vu_wa, dut.vu_wbe, dut.vu_wd};
  wire port_ok = dut.vrf_we == enabled &&
                 (!enabled || {dut.vrf_wa, dut.vrf_wbe, dut.vrf_wd} == write) &&
                 dut.ls_hold == (pending && write_q[79:72] == dut.ls_ra_a);

  // A stalled result must not complete or update sticky flags.
  wire finish = !wait_i && dut.busy_o && dut.vec_done;
  wire mem = dut.access_done_o || dut.access_fault_o;
  wire state_change = dut.access_fault_o || (dut.access_done_o && ctrl_i.mem_read) ||
                      (finish && dut.writes_q) || ((finish || mem) && |vstart_i);
  wire status_ok = dut.done_o == finish && dut.sat_o == (finish && dut.vec_sat) &&
                   dut.fflags_we_o == (finish && dut.runs_fp_q) &&
                   dut.vstart_we_o == (finish || mem) && dut.dirty_o == state_change;
  wire translate = dut.acc && !dut.misalign;
  wire allowed = dut.packs || (pa_allow_i && pa_i[63:56] == 0);
  wire memory_ok = dut.access_o.xlate == translate &&
                   dut.access_req_o == (translate && pa_ok_i && allowed && !dut.unpack);
  assign ok = operand && settings && port_ok && status_ok && memory_ok;
endmodule
`default_nettype wire
