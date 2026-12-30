// The head asks for a translation in the same cycles with either placement
// of the page comparison. No assumptions on the requests or the replies.
`default_nettype none
module fv_ooo_pages #(
    parameter bit REGISTER_ASK = 1'b1,
    parameter bit HAS_MMU = 1'b1
) (
    input wire        clk_i,
    input wire        rst_ni,
    input wire        empty_i,
    input wire [3:0]  mode_i,
    input wire        soon_i,
    input wire        access_i,
    input wire [63:0] va_i,
    input wire        write_i,
    input wire        pa_ok_i,
    input wire [63:12] pa_i,
    input wire        allow_i,
    input wire        page_allow_i,
    input wire        fault_i,
    input wire        fault_page_i
);
  logic ask;
  slop_ooo_pages #(.REGISTER_ASK(REGISTER_ASK), .HAS_MMU(HAS_MMU)) dut (
      .clk_i, .rst_ni, .empty_i, .mode_i, .soon_i, .access_i, .va_i, .write_i,
      .ask_o(ask), .pa_ok_i, .pa_i, .allow_i, .page_allow_i, .fault_i, .fault_page_i,
      .ok_o(), .pa_o(), .allow_o(), .fault_o(), .fault_page_o(), .va_o(), .write_o());

  // Reference: compare the whole tag, then mask the pending request on a hit.
  logic pending_q, hit_q;
  always_ff @(posedge clk_i)
    if (!rst_ni) begin
      pending_q <= 1'b0;
      hit_q <= 1'b0;
    end else if (!access_i) begin
      pending_q <= soon_i;
      hit_q <= dut.valid_q[{write_i, va_i[15:12]}] &&
               (dut.e.mode == mode_i) && (dut.e.tag == va_i[63:16]);
    end else if (pending_q && !hit_q) begin
      pending_q <= !pa_ok_i && !fault_i;
    end

  logic started = 1'b0;
  always_ff @(posedge clk_i) started <= started || !rst_ni;
  always_comb if (started && rst_ni) begin
    h_match: assert (hit_q == (&dut.same_q));
    a_ask:   assert (ask == (pending_q && !hit_q));
    c_hit:   cover (access_i && pending_q && hit_q);
    c_wait:  cover (access_i && ask && !pa_ok_i && !fault_i);
    c_fault: cover (access_i && ask && fault_i && !pa_ok_i);
  end
endmodule
`default_nettype wire
