// Compare the three four-entry PMP tables with the original update rule.
// The checker is shared. Its inputs from the tables are the three misses.
// Invalid entries may already have different payloads before the step.
`default_nettype none
module fv_pmp_table (
    input wire clk_i, rst_ni, kill_i,
    input wire [15:0][7:0] cfg_i,
    input wire [15:0][53:0] addr_i,
    input wire [2:0] vld_i, m_i, wide_i,
    input wire [2:0][55:2] pa_i,
    input wire [2:0][1:0] acc_i,
    output wire aligned, verdicts, cleared, collision, hidden, evict
);
  wire [2:0] rdy, allow, page, big;
  slop_pmp dut (.clk_i, .rst_ni, .kill_i, .cfg_i, .addr_i, .vld_i,
                .m_i, .wide_i, .pa_i, .acc_i,
                .rdy_o(rdy), .allow_o(allow), .block_o(page), .big_o(big));

  typedef struct packed {
    logic split, wide;
    logic [53:0] care, a;
    logic [2:0] m, su;
  } block_t;
  wire [2:0] rows_ok, outputs_ok;
  for (genvar p = 0; p < 3; p++) begin : g_model
    logic [1:0] ptr;
    logic [3:0] valid;
    block_t [3:0] rows;
    wire [3:0] hits, permitted, pages, large_pages, same;
    for (genvar b = 0; b < 4; b++) begin
      wire [2:0] rights = m_i[p] ? rows[b].m : rows[b].su;
      wire wide = wide_i[p] && !pa_i[p][2];
      assign hits[b] = valid[b] &&
                       ((pa_i[p] & rows[b].care) == (rows[b].a & rows[b].care)) &&
                       (!rows[b].split || (rows[b].wide == wide));
      assign permitted[b] = hits[b] && (|(rights & (3'b001 << acc_i[p])));
      assign pages[b] = permitted[b] && !rows[b].care[9];
      assign large_pages[b] = permitted[b] && !rows[b].care[18];
      assign same[b] = !valid[b] || (rows[b] == dut.g_port[p].b_q[b]);
    end

    // No write on kill, even if the checker has a completed answer.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        {ptr, valid, rows} <= '0;
      end else if (kill_i) begin
        valid <= '0;
      end else if (dut.done_q && (dut.p_q == p) && !hits[ptr]) begin
        valid[ptr] <= 1'b1;
        rows[ptr] <= dut.fill;
        ptr <= ptr + 1'b1;
      end
    end
    assign rows_ok[p] = (valid == dut.g_port[p].v_q) && (ptr == dut.g_port[p].ptr_q) && (&same) &&
                        (rst_ni || (dut.g_port[p].b_q == '0));
    assign outputs_ok[p] = (hits == dut.g_port[p].hit) &&
        ({rdy[p], allow[p], page[p], big[p], dut.miss[p]} ==
         {|hits, |permitted, |pages, |large_pages, vld_i[p] && !(|hits)});
  end
  assign aligned = &rows_ok;
  assign verdicts = &outputs_ok;
  assign cleared = !(dut.done_q || dut.busy_q || dut.b_v_q || dut.step_q) &&
                   !(|rdy) && !(|allow) && !(|page) && !(|big);

  // Witnesses and mutation checks only. The proof above needs no stimulus.
  assign collision = rst_ni && kill_i && dut.done_q && (dut.p_q == 0);
  assign hidden = rst_ni && cleared && aligned && verdicts &&
                  (g_model[0].rows != dut.g_port[0].b_q);
  assign evict = rst_ni && !kill_i && dut.done_q && (dut.p_q == 0) &&
                 g_model[0].valid[3] && (g_model[0].ptr == 3) && !g_model[0].hits[3];
endmodule
`default_nettype wire
