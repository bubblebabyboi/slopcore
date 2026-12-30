// From the source named in G to the data actually seen in X (#193).
// The queues supply bank numbers and bets. Ownership is outside this
// proof. fv_ooo_regfile checks the banks once written. Before that their
// contents are arbitrary, and selection must still be correct.
// No input assumptions. Check legal sources on the ports in use: integer
// registers on the first six, FP on the last three (bank BANK_L). A bet
// names a real register. uop_i is only for the simulation assertions.
`default_nettype none
module fv_ooo_exec import slop_ooo_pkg::*; (
    input wire                         clk_i,
    input wire                         rst_ni,
    input var flush_t                  flush_i,
    input var alu_go_t [NUM_LANES-1:0] alu_go_i,
    input var slow_go_t                slow_go_i,
    input var mem_go_t                 mem_go_i,
    input var data_go_t                data_go_i,
    input var head_go_t                head_go_i,
    input var wake_t                   wake_i,
    input var cache_tell_t             cache_tell_i,
    input wire                         m2_ok_i,
    input var write_t                  load_write_i
);
  localparam int A = 2 * NUM_LANES;
  localparam int L = NUM_LANES - 1;
  localparam bank_t LOAD = bank_t'(BANK_L);
  came_t came;
  logic [1:0][63:0] slow;
  logic [2:0][63:0] opnd;
  slop_ooo_exec dut (
      .clk_i, .rst_ni, .flush_i, .uop_i('0), .alu_go_i, .slow_go_i, .mem_go_i,
      .data_go_i, .head_go_i, .wake_i, .cache_tell_i, .m2_ok_i, .load_write_i,
      .came_o(came), .slow_opnd_o(slow), .opnd_o(opnd), .write_o(), .report_o(), .resolve_o());

  // An announcement survives two edges, unless either one is a flush.
  typedef struct packed { logic valid, fp; tag_t tag; } producer_t;
  producer_t m1, m2;
  logic started = 0;
  logic [NUM_LANES-1:0] admitted;
  tag_t [NUM_LANES-1:0] dst;
  write_t last;
  always_ff @(posedge clk_i) begin
    started <= started || !rst_ni;
    m1 <= rst_ni && !flush_i.valid ? {wake_i.bet, wake_i.bet_fp, wake_i.bet_tag} : '0;
    m2 <= rst_ni && !flush_i.valid ? m1 : '0;
    last <= rst_ni && !flush_i.valid ? load_write_i : '0;
    for (int l = 0; l < NUM_LANES; l++) begin
      admitted[l] <= rst_ni && !flush_i.valid && alu_go_i[l].valid && came.alu[l];
      dst[l] <= alu_go_i[l].dst;
    end
  end

  // Observe the real ports, before selection and after the operand registers.
  logic [BANKS-1:0][A+1:0][63:0] bank;
  logic [A-1:0][63:0] alu;
  logic [NUM_LANES-1:0][63:0] result;
  reg_t [A+2:0] src;
  logic [A+2:0] konst, ready, legal, hit;
  logic [A+2:0][63:0] value, expected;
  logic [A+2:0] check;
  tag_t [A+2:0] addr;
  logic [NUM_LANES-1:0] reads, writes;
  for (genvar p = 0; p < A+3; p++) assign addr[p] = src[p].tag;
  for (genvar l = 0; l < NUM_LANES; l++) begin : g_lane
    assign reads[l] = dut.g_bank[l].u_x.raddr_i == addr[A+1:0];
    assign bank[l] = dut.g_bank[l].u_x.rdata_o;
    assign result[l] = dut.g_alu[l].u_alu.result_o;
    assign writes[l] = dut.g_bank[l].u_x.we_i == (admitted[l] && dst[l] != '0) &&
        (!dut.g_bank[l].u_x.we_i || (dut.g_bank[l].u_x.waddr_i == dst[l] &&
                                    dut.g_bank[l].u_x.wdata_i == result[l]));
    assign alu[2*l+:2] = {dut.g_alu[l].u_alu.b_i, dut.g_alu[l].u_alu.a_i};
    wire borrowed = l == L && slow_go_i.valid;
    assign src[2*l+:2] = borrowed ? slow_go_i.src : alu_go_i[l].src;
    assign konst[2*l+:2] = {alu_go_i[l].use_konst && !borrowed, 1'b0};
  end
  assign bank[BANK_L] = dut.u_x.rdata_o;
  assign src[A] = head_go_i.valid ? head_go_i.src[0] : mem_go_i.base;
  assign src[A+1] = head_go_i.valid ? head_go_i.src[1] : data_go_i.src;
  assign src[A+2] = head_go_i.src[2];
  assign konst[A+:3] = '0;

  // Start with the bank output. Bypass an ALU writing now or a matching
  // M2 result a cycle before its bank write. x0 is always zero, f0 can
  // be forwarded. Data on a rejected M2 match are unspecified.
  always_comb begin
    for (int p = 0; p < A+3; p++) begin
      reg_t r;
      r = src[p];
      legal[p] = r.fp ? p >= A && r.bank == LOAD : p < A+2 && r.bank <= LOAD;
      hit[p] = m2.valid && m2.fp == r.fp && m2.tag == r.tag && r.bank == LOAD &&
               (r.fp || r.tag != '0);
      ready[p] = hit[p] && m2_ok_i;
      value[p] = '0;
      if (legal[p]) value[p] = r.fp ? dut.u_f.rdata_o[p-A] : bank[r.bank][p];
      if (ready[p]) value[p] = cache_tell_i.data;
      for (int b = 0; b < NUM_LANES; b++)
        if (!r.fp && r.bank == bank_t'(b) && admitted[b] && dst[b] == r.tag && r.tag != '0) begin
          ready[p] = 1'b1;
          value[p] = result[b];
        end
      if (!r.fp && r.tag == '0) value[p] = '0;
      if (konst[p]) value[p] = alu_go_i[p/2].konst;
    end
  end
  always_ff @(posedge clk_i) begin
    expected <= value;
    for (int p = 0; p < A+3; p++)
      check[p] <= started && rst_ni && (konst[p] || (legal[p] && (!hit[p] || m2_ok_i)));
  end

  // A bet concerns a real register, never a constant or x0.
  function automatic logic usable(input int p);
    return legal[p] && !konst[p] && (src[p].fp || src[p].tag != '0);
  endfunction
  logic [NUM_LANES-1:0] issued, correct;
  logic [A+2:0] operands;
  always_comb begin
    for (int l = 0; l < NUM_LANES; l++) begin
      logic [1:0] bet;
      bet = alu_go_i[l].bet;
      issued[l] = dut.x_q[l].valid == admitted[l] && dut.x_q[l].dst == (admitted[l] ? dst[l] : '0);
      correct[l] = (l == L && slow_go_i.valid) || (bet[0] && !usable(2*l)) ||
          (bet[1] && !usable(2*l+1)) || came.alu[l] == ((bet & ~ready[2*l+:2]) == '0);
    end
    for (int p = 0; p < A; p++) operands[p] = !check[p] || alu[p] == expected[p];
    for (int p = 0; p < 2; p++)
      if (check[A-2+p]) operands[A-2+p] &= slow[p] == expected[A-2+p];
    for (int p = 0; p < 3; p++)
      operands[A+p] = !check[A+p] || opnd[p] == expected[A+p];
  end
  always_comb if (started && rst_ni) begin
    h_announcement: assert (dut.bet_q == m1.valid &&
        (!m1.valid || {dut.bet_fp_q, dut.bet_tag_q} == {m1.fp, m1.tag}));
    h_m2: assert (dut.m2_x_q == (m2.valid && !m2.fp ? m2.tag : '0) &&
        dut.m2_fp_q == (m2.valid && m2.fp) && (!dut.m2_fp_q || dut.m2_f_q == m2.tag));
    a_read: assert (&reads && dut.u_x.raddr_i == addr[A+1:0] && dut.u_f.raddr_i == addr[A+:3]);
    a_writes: assert (&writes && dut.u_x.we_i == (load_write_i.valid && !load_write_i.fp) &&
        dut.u_f.we_i == (load_write_i.valid && load_write_i.fp));
    if (load_write_i.valid) begin
      a_destination: assert ((load_write_i.fp ? {dut.u_f.waddr_i, dut.u_f.wdata_i} :
                                                {dut.u_x.waddr_i, dut.u_x.wdata_i}) ==
                             {load_write_i.tag, load_write_i.data});
    end
    a_start: assert (&issued);
    a_alu: assert (&correct);
    if (!head_go_i.valid) begin
      if (!mem_go_i.bet || usable(A)) a_address: assert (came.mem == (!mem_go_i.bet || ready[A]));
      if (!data_go_i.bet || usable(A+1)) a_store: assert (came.data == (!data_go_i.bet || ready[A+1]));
    end
    a_operands: assert (&operands);

    if (!flush_i.valid) begin
      c_bank: cover (alu_go_i[0].valid && alu_go_i[0].bet == '0 && usable(0) && !hit[0] &&
          last.valid && !last.fp && last.tag == src[0].tag && src[0].bank == LOAD &&
          value[0] == last.data && value[0] != bank[0][0] && value[0] != bank[1][0]);
      c_constant: cover (alu_go_i[0].valid && konst[1] && alu_go_i[0].bet == '0 &&
          alu_go_i[0].konst != '0 && src[1].tag == '0);
      c_both: cover (alu_go_i[0].valid && &alu_go_i[0].bet && came.alu[0] &&
          usable(0) && usable(1) && src[0].tag != src[1].tag && src[0].bank == 1 &&
          hit[1] && result[1] != cache_tell_i.data);
      c_miss: cover (mem_go_i.valid && !head_go_i.valid && mem_go_i.bet && usable(A) &&
          hit[A] && !m2_ok_i && !came.mem);
      c_f0: cover (data_go_i.valid && !head_go_i.valid && data_go_i.bet && usable(A+1) &&
          src[A+1].fp && src[A+1].tag == '0 && hit[A+1] && came.data && cache_tell_i.data != '0);
      c_head: cover (head_go_i.valid && !mem_go_i.valid && !data_go_i.valid && legal[A] &&
          src[A].tag == '0 && !src[A].fp && legal[A+1] && legal[A+2] && hit[A+2] && m2_ok_i);
      c_slow: cover (slow_go_i.valid && !alu_go_i[L].valid && alu_go_i[L].use_konst &&
          usable(A-1) && ready[A-1] && value[A-1] != alu_go_i[L].konst);
      c_reject: cover (alu_go_i[0].valid && alu_go_i[0].bet == 1 && usable(0) &&
          hit[0] && !m2_ok_i && !came.alu[0] && alu_go_i[0].dst != '0);
    end
    c_flush: cover (flush_i.valid && m1.valid && m1.fp && admitted[0] && dst[0] != '0);
  end
endmodule
`default_nettype wire
