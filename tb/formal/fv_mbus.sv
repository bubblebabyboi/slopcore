// The other end of the memory bus for the proofs: any legal slave (the
// protocol is in slop_cpu.sv). It takes a beat and answers whenever the free
// inputs ready_i and go_i say so, as fast or as slowly as they like, but
// never answers what was not asked. A written line gets no answer.
//
// It also checks the master: one transaction at a time, an offered beat
// stays until it is taken, and the beats of a write burst belong together.
`default_nettype none
module fv_mbus #(
    parameter int unsigned AW = 8
) (
    input  wire          clk_i,
    input  wire          rst_ni,
    input  wire          check_i,        // after the first reset
    input  wire          ready_i,
    input  wire          go_i,
    input  wire          req_valid_i,
    input  wire          req_write_i,
    input  wire [63:0]   req_addr_i,
    input  wire [7:0]    req_len_i,
    input  wire [63:0]   req_wdata_i,
    input  wire [7:0]    req_be_i,
    input  wire          req_last_i,
    output logic         req_ready_o,
    output logic         rsp_valid_o,
    output logic         rsp_last_o,
    output logic         rsp_read_o,
    output logic [AW-1:0] rsp_addr_o     // of this response beat
);
  logic          owes_q, read_q, burst_q;  // answer due; of a read; inside a write burst
  logic [7:0]    left_q;                   // beats after this one
  logic [AW-1:0] addr_q;
  assign req_ready_o = ready_i && !owes_q;
  assign rsp_valid_o = go_i && owes_q;
  assign rsp_last_o = left_q == '0;
  assign rsp_read_o = read_q;
  assign rsp_addr_o = addr_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      owes_q <= 1'b0;
      burst_q <= 1'b0;
    end else begin
      if (req_valid_i && req_ready_o) begin
        read_q <= !req_write_i;
        burst_q <= req_write_i && !req_last_i;
        owes_q <= !req_write_i || (req_len_i == '0);
        addr_q <= req_addr_i[AW-1:0];
        left_q <= req_write_i ? (req_last_i ? 8'd0 : burst_q ? left_q - 1'b1 : req_len_i - 1'b1)
                              : req_len_i;
      end
      if (rsp_valid_o) begin
        owes_q <= !rsp_last_o;
        left_q <= left_q - 1'b1;
        addr_q <= addr_q + AW'(8);
      end
    end
  end

  logic         waits_q;                   // a beat was offered and not taken
  logic [145:0] beat, beat_q;
  assign beat = {req_write_i, req_last_i, req_be_i, req_len_i, req_addr_i, req_wdata_i};
  always_ff @(posedge clk_i) begin
    waits_q <= rst_ni && req_valid_i && !req_ready_o;
    beat_q <= beat;
  end
  always_comb if (check_i && rst_ni) begin
    if (waits_q) a_stable: assert (req_valid_i && (beat == beat_q));
    if (owes_q) a_one_transaction: assert (!req_valid_i);
    if (burst_q && req_valid_i) begin
      a_burst: assert (req_write_i && (req_addr_i[AW-1:0] == AW'(addr_q + 8)));
      a_burst_last: assert (req_last_i == (left_q == '0));
    end
    if (req_valid_i && !burst_q) a_first: assert (req_last_i == (!req_write_i || (req_len_i == '0)));
  end
endmodule
`default_nettype wire
