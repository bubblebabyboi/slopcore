// Event accounting in the two-lane core (#193). The boundary is the
// current ROB classification table and unit outputs. Their contents
// are arbitrary. This proof does not establish that the classifications
// are correct or that a CSR is programmed to select a particular event.
`default_nettype none
module fv_ooo_events import slop_ooo_pkg::*; (
    input wire clk_i, rst_ni, ev_imiss_i, ireq_ready_i,
    output wire ok
);
  slop_ooo_core dut (.clk_i, .rst_ni, .ev_imiss_i, .ireq_ready_i);

  // Decode the slot numbers separately so slot 31 followed by slot 0
  // exercises the same arithmetic as any other pair. Bits 5..0 are
  // vector, FP, store, load, jump and conditional branch.
  wire [ROB_W-1:0] first = dut.progress.oldest[ROB_W-1:0];
  wire [ROB_W-1:0] second = (&first) ? '0 : first + 1'b1;
  wire [6:0] oldest = dut.kind_q[first];
  wire [6:0] following = dut.kind_q[second];
  wire [5:0] a = dut.commit[0].valid ? oldest[5:0] : '0;
  wire [5:0] b = dut.commit[1].valid ? following[5:0] : '0;
  wire wrong = dut.flush.valid && !dut.flush.steer;
  wire held = dut.taken_q[first] && !dut.commit[0].valid;
  wire waiting = !(dut.fetch_xlate || dut.fetch_mmu_fault);

  logic [25:0] one, both, one_q, both_q;
  always_comb begin
    one = '0;
    both = '0;
    for (int i = 0; i < 6; i++) begin
      // A pair is encoded by setting BOTH the event and its second bit.
      automatic int code = i == 0 ? 1 : i == 1 ? 3 : i + 3;
      automatic logic [1:0] count = 2'(a[i]) + 2'(b[i]);
      one[code] = count != 0;
      both[code] = count == 2;
    end
    one[2] = wrong && a[0];
    one[4] = wrong && a[1];
    one[9] = dut.commit[1].valid;
    one[10] = dut.fetch_stall;
    one[11] = dut.head_access;
    one[15:12] = held ? {oldest[5:4], oldest[6], oldest[2]} : '0;
    one[16] = dut.ireq_valid_o && ireq_ready_i;
    one[18] = dut.ev_load;
    one[19] = dut.store_o;
    one[21] = waiting && !dut.fetch_waits_q;
    one[22] = dut.data_miss;
    one[24:23] = !dut.trap ? 2'b00 : dut.trap_cause[63] ? 2'b10 : 2'b01;
    one[25] = dut.tlb2_hit;
  end

  // All but the cache miss pulses pass through one register stage.
  logic waiting_q;
  always_ff @(posedge clk_i) begin
    one_q <= rst_ni ? one : '0;
    both_q <= rst_ni ? both : '0;
    waiting_q <= rst_ni && waiting;
  end
  logic [25:0] expected;
  always_comb begin
    expected = rst_ni ? one_q : '0;
    expected[17] = ev_imiss_i;
    expected[20] = dut.ev_dmiss;
  end
  assign ok = dut.events == expected && {dut.two_q, 1'b0} == (rst_ni ? both_q : '0) &&
              dut.fetch_waits_q == (rst_ni && waiting_q);
endmodule
`default_nettype wire
