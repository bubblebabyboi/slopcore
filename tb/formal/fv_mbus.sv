// The other end of the memory bus for the proofs: any legal slave (the
// protocol is in slop_cpu.sv). It takes a beat and answers whenever the free
// inputs ready_i and go_i say so, as fast or as slowly as they like, but
// never answers what was not asked. It takes up to OPEN reads of lines before it has
// answered the first one. A written line gets no answer.
//
// It also checks the master: a single beat is offered only when no answer is owed,
// and nothing before its answer; an offered beat stays until it is taken; nothing
// comes between the beats of a written line.
`default_nettype none
module fv_mbus #(
    parameter int unsigned AW = 8,
    parameter int unsigned OPEN = 1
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
  // Requests without their answer, oldest in place 0
  logic [OPEN-1:0]         owes_q;
  logic [OPEN-1:0][7:0]    left_q;         // beats after the next one
  logic [OPEN-1:0][AW-1:0] addr_q;         // of the next beat
  logic                    read_q;         // the last request was a read
  logic                    single_q;       // it was a single beat
  logic                    burst_q;        // inside a written line:
  logic [7:0]              beats_q;        // so many beats after the next one,
  logic [AW-1:0]           next_q;         // and its address
  logic                    push, pop;
  logic [OPEN-1:0]         stay;           // without the one that is answered completely now
  assign req_ready_o = ready_i && !owes_q[OPEN-1];
  assign rsp_valid_o = go_i && owes_q[0];
  assign rsp_last_o = left_q[0] == '0;
  assign rsp_read_o = read_q;
  assign rsp_addr_o = addr_q[0];
  assign push = req_valid_i && req_ready_o && (!req_write_i || (req_len_i == '0));
  assign pop = rsp_valid_o && rsp_last_o;
  assign stay = pop ? owes_q >> 1 : owes_q;
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      owes_q <= '0;
      burst_q <= 1'b0;
    end else begin
      if (rsp_valid_o && !pop) begin
        left_q[0] <= left_q[0] - 1'b1;
        addr_q[0] <= addr_q[0] + AW'(8);
      end
      if (pop) begin
        left_q <= left_q >> 8;
        addr_q <= addr_q >> AW;
      end
      owes_q <= stay;
      for (int i = 0; i < int'(OPEN); i++)
        if (push && !stay[i] && ((i == 0) || stay[(i + int'(OPEN) - 1) % int'(OPEN)])) begin
          owes_q[i] <= 1'b1;
          left_q[i] <= req_write_i ? 8'd0 : req_len_i;
          addr_q[i] <= req_addr_i[AW-1:0];
        end
      if (req_valid_i && req_ready_o) begin
        burst_q <= req_write_i && !req_last_i;
        beats_q <= burst_q ? beats_q - 1'b1 : req_len_i - 1'b1;
        next_q <= req_addr_i[AW-1:0] + AW'(8);
        if (push) read_q <= !req_write_i;
        if (push) single_q <= req_len_i == '0;
      end
    end
  end

  logic        waits_q;                    // a beat was offered and not taken
  logic [81:0] beat, beat_q;
  logic [63:0] wdata_q;
  assign beat = {req_write_i, req_last_i, req_be_i, req_len_i, req_addr_i};
  always_ff @(posedge clk_i) begin
    waits_q <= rst_ni && req_valid_i && !req_ready_o;
    beat_q <= beat;
    wdata_q <= req_wdata_i;
  end
  always_comb if (check_i && rst_ni) begin
    if (waits_q) a_stable: assert (req_valid_i && (beat == beat_q) && (!req_write_i || (req_wdata_i == wdata_q)));
    if (owes_q[0] && req_valid_i) a_alone: assert (!single_q && (req_len_i != '0));
    if (burst_q && req_valid_i) begin
      a_burst: assert (req_write_i && (req_len_i != '0) && (req_addr_i[AW-1:0] == next_q));
      a_burst_last: assert (req_last_i == (beats_q == '0));
    end
    if (req_valid_i && !burst_q) a_first: assert (req_last_i == (!req_write_i || (req_len_i == '0)));
  end
endmodule
`default_nettype wire
