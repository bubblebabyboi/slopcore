// Fetch requests at the instruction cache boundary (#193).
// The predictors, page lookup and decode queue can give arbitrary answers.
// Check the selected address, cancellation and accounting, not those answers.
`default_nettype none
module fv_ooo_fetch_req import slop_ooo_pkg::*; (
    input wire clk_i, rst_ni, block_i, ireq_ready_i, irsp_valid_i, irsp_wide_i,
    input wire [63:0] irsp_rdata_i,
    input wire flush_t flush_i,
    input wire resolve_t resolve_i,
    output wire ok
);
  slop_ooo_fetch dut (.clk_i, .rst_ni, .flush_i, .resolve_i,
                      .block_i, .ireq_ready_i, .irsp_valid_i, .irsp_wide_i, .irsp_rdata_i);
  // A steer cancels everything. A resolution with no concurrent flush
  // may request the new target immediately, even with a queued address.
  wire steer = flush_i.valid && flush_i.steer;
  wire redirect = !flush_i.valid && resolve_i.redirect;
  wire discard = steer || redirect;
  wire queued = dut.ask_q != dut.want_q;
  wire current = dut.runs && !dut.known_far && dut.page_ok && dut.want_q == dut.put_q;
  wire issue = redirect ? dut.look_ok : !dut.bad_q && (queued || current);
  wire valid = !block_i && !steer && issue;
  wire accepted = valid && ireq_ready_i;
  wire first = dut.queue_idle && !discard && dut.ask_q == dut.take_q;
  wire oldest = dut.queue_idle && !dut.bad_q && dut.put_q == dut.take_q;
  wire [55:2] addr = redirect ? {dut.look_page, resolve_i.pc[11:2]} :
                     queued ? dut.pa_ram[dut.ask_q[1:0]] : {dut.page, dut.pc_q[11:2]};

  // Book each request on acceptance. A reply for a cancelled request
  // cannot advance the byte queue, even if a new request leaves that cycle.
  logic [2:0] asked, received;
  logic pending, stale;
  wire rewind_step = dut.undo || dut.late_moves;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      {asked, received, pending, stale} <= '0;
    end else begin
      asked <= dut.ask_q + 3'(accepted);
      received <= dut.got_q + 3'(irsp_valid_i && !dut.out_old_q);
      if (discard) begin
        asked <= 3'(accepted);
        received <= '0;
      end else if (rewind_step) begin
        asked <= dut.d1_at_q + 3'(!dut.bad_target_q);
        received <= dut.d1_at_q + 3'(!dut.bad_target_q);
      end
      pending <= accepted || (!irsp_valid_i && dut.out_q);
      stale <= !accepted && ((discard || rewind_step) && !irsp_valid_i ?
                             dut.out_q : dut.out_old_q);
    end

  // Compare every cycle with an immediate write into the four byte slots.
  // Include the pending write in the starting contents. The response is
  // arbitrary, even on a redirect, rewind or two writes to the same slot.
  wire [3:0][64:0] contents;
  logic [3:0][64:0] expected;
  logic [1:0] selected;
  for (genvar s = 0; s < 4; s++) begin
    assign contents[s] = (dut.wr_valid_q && (dut.wr_slot_q == s)) ?
                         dut.wr_bytes_q : dut.bytes_ram[s];
    always_ff @(posedge clk_i)
      expected[s] <= (irsp_valid_i && (dut.got_q[1:0] == s)) ?
                     {irsp_wide_i, irsp_rdata_i} : contents[s];
  end
  always_ff @(posedge clk_i) selected <= dut.take_q[1:0] + 2'(dut.d1_may);

  assign ok = contents == expected && dut.d1_bytes == expected[selected] &&
              dut.ireq_valid_o == valid &&
              (!valid || dut.ireq_addr_o == {8'd0, addr, 2'b00}) &&
              dut.ireq_first_o == first &&
              dut.page_first_o == (dut.page_asks && oldest) &&
              dut.ask_q == asked && dut.got_q == received &&
              dut.out_q == pending && dut.out_old_q == stale;
endmodule
`default_nettype wire
