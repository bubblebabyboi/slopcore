// The OOO FPGA walker can use the PMP check at launch until its reply.
// Prove this with the real core wiring and arbitrary inputs, including
// interrupts, cache stalls and bus responses. No protocol assumptions.
`default_nettype none
module fv_ooo_walk (
    input wire clk_i, rst_ni, rst_soon_i, cache_en_i, ireq_ready_i,
    input wire irsp_valid_i, irsp_wide_i, dbus_req_ready_i, dbus_rsp_valid_i, dbus_rsp_last_i,
    input wire trap_halt_i, irq_m_timer_i, irq_m_soft_i, irq_m_ext_i, irq_s_timer_i, irq_s_ext_i, ev_imiss_i,
    input wire [63:0] boot_pc_i, irsp_rdata_i, dbus_rsp_rdata_i, time_i
);
  // Use the F2 DDR + HBM address window (80 GiB).
  slop_ooo_core #(.C0_SIZE(64'h0000_0014_0000_0000)) core (
      .clk_i, .rst_ni, .rst_soon_i, .cache_en_i, .ireq_ready_i,
      .irsp_valid_i, .irsp_wide_i, .dbus_req_ready_i, .dbus_rsp_valid_i, .dbus_rsp_last_i,
      .trap_halt_i, .irq_m_timer_i, .irq_m_soft_i, .irq_m_ext_i, .irq_s_timer_i, .irq_s_ext_i, .ev_imiss_i,
      .boot_pc_i, .irsp_rdata_i, .dbus_rsp_rdata_i, .time_i
  );

  wire idle = core.u_dcache.side_q == 3'd0;  // FREE
  wire live = !idle && core.u_dcache.walker_q && !core.u_dcache.dropped_q;
  wire permitted = core.pmp_ready[2] && core.pmp_walk;
  logic started = 1'b0;
  logic checked_q;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    if (!rst_ni || core.u_dcache.walk_drop_i) checked_q <= 1'b0;
    else if (idle) checked_q <= core.walk_req && core.u_dcache.side_goes && core.u_dcache.walk_goes && permitted;
  end

  always_comb if (started && rst_ni) begin
    if (live) begin
      a_no_clean: assert (core.u_dcache.side_q != 3'd6); // CLEAN is head-only
      a_launch: assert (checked_q);
      a_req: assert (core.walk_req);
      a_addr: assert (core.walk_addr == core.u_dcache.side_addr_q);
      a_op: assert (core.u_dcache.side_op_q == (core.walk_we ? slop_cache_pkg::DOP_STORE : slop_cache_pkg::DOP_LOAD));
      a_pmp: assert (permitted);
    end
    // A PMP write aborts the MMU even on the reply cycle and prevents
    // delivery in all later cycles, including a launch in this cycle.
    if (core.u_csr.g_pmp_tab.u_pmp.kill_i)
      a_kill: assert (core.context_changes && core.u_dcache.walk_drop_i && core.g_mmu.u_mmu.abort_i);
    if (idle && core.walk_grant)
      a_denied: assert (core.pmp_ready[2] && !core.pmp_walk && !core.walk_allowed);
    if (core.u_dcache.walk_reply)
      a_success: assert (live && permitted);
    // Compare the actual MMU input with the original grant-qualified check.
    a_allow: assert (core.g_mmu.u_mmu.walk_pmp_allow_i == (core.walk_grant && (!core.pmp_ready[2] || core.pmp_walk)));
    a_reply: assert (core.walk_allowed == core.u_dcache.walk_reply);
    a_cycle: assert (core.u_dcache.walk_reply == (live && (core.u_dcache.side_q == 3'd5))); // DONE
    c_fill: cover (core.u_dcache.walk_reply && core.walk_allowed && !core.u_dcache.walk_drop_i &&
                   core.g_mmu.u_mmu.walk_fills);
  end
endmodule
`default_nettype wire
