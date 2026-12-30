// slop_ooo_fetch alone, with registers in front of its inputs and behind its
// outputs, so that a timing tool sees all of its paths from register to register
// (#155).
`default_nettype none
module slop_ooo_fetch_top
  import slop_ooo_pkg::*;
#(
    parameter int unsigned NEAR  = 256,
    parameter int unsigned FAR   = 4096,
    parameter int unsigned TAG   = 13,
    parameter int unsigned PAGES = 16
) (
    input  wire                      clk_i,
    input  wire                      rst_ni,
    input  wire  [63:0]              boot_pc_i,
    input  wire                      room_i,
    input  wire flush_t              flush_i,
    input  wire resolve_t            resolve_i,
    input  wire                      commit_i,
    input  wire  [1:0]               calls_i, priv_i,
    input  wire                      satp_i,
    input  wire                      pa_ok_i, fault_i, fault_page_i, allow_i, page_allow_i,
    input  wire  [63:0]              pa_i,
    input  wire                      block_i, ireq_ready_i, irsp_valid_i, irsp_wide_i,
    input  wire  [63:0]              irsp_rdata_i,
    output logic [1:0]               give_o,
    output slop_pkg::fetched_t [1:0] instr_o,
    output branch_t                  branch_o,
    output logic                     fault_o, fault_page_o, take_back_o, ireq_valid_o, ireq_first_o, page_first_o,
    output logic [63:0]              fault_addr_o, va_o, ireq_addr_o
);
  flush_t      flush_q;
  resolve_t    resolve_q;
  logic        room_q, commit_q, satp_q, pa_ok_q, fault_q, fault_page_q, allow_q, page_allow_q;
  logic        block_q, ireq_ready_q, irsp_valid_q, irsp_wide_q;
  logic [1:0]  calls_q, priv_q;
  logic [63:0] pa_q, irsp_rdata_q;
  always_ff @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) begin
      flush_q <= '0;
      resolve_q <= '0;
      {room_q, commit_q, satp_q, pa_ok_q, fault_q, ireq_ready_q, irsp_valid_q, calls_q} <= '0;
      priv_q <= '1;
    end else begin
      flush_q <= flush_i;
      resolve_q <= resolve_i;
      {room_q, commit_q, satp_q, pa_ok_q, fault_q, ireq_ready_q, irsp_valid_q, calls_q, priv_q} <=
        {room_i, commit_i, satp_i, pa_ok_i, fault_i, ireq_ready_i, irsp_valid_i, calls_i, priv_i};
    end
  always_ff @(posedge clk_i) begin
    {fault_page_q, allow_q, page_allow_q, block_q, irsp_wide_q} <=
      {fault_page_i, allow_i, page_allow_i, block_i, irsp_wide_i};
    pa_q <= pa_i;
    irsp_rdata_q <= irsp_rdata_i;
  end

  wire  [1:0]               give;
  slop_pkg::fetched_t [1:0] instr;
  branch_t                  branch;
  wire                      fault, fault_page, take_back, ireq_valid, ireq_first, page_first;
  wire  [63:0]              fault_addr, va, ireq_addr;
  slop_ooo_fetch #(.NEAR(NEAR), .FAR(FAR), .TAG(TAG), .PAGES(PAGES)) u_fetch (
      .clk_i, .rst_ni, .boot_pc_i, .room_i(room_q), .give_o(give), .take_back_o(take_back), .instr_o(instr), .branch_o(branch),
      .fault_o(fault), .fault_page_o(fault_page), .fault_addr_o(fault_addr), .flush_i(flush_q),
      .resolve_i(resolve_q), .commit_i(commit_q), .calls_i(calls_q), .priv_i(priv_q), .satp_i(satp_q), .va_o(va), .pa_ok_i(pa_ok_q), .pa_i(pa_q),
      .fault_i(fault_q), .fault_page_i(fault_page_q), .allow_i(allow_q),
      .page_allow_i(page_allow_q), .page_first_o(page_first), .block_i(block_q), .ireq_valid_o(ireq_valid), .ireq_ready_i(ireq_ready_q),
      .ireq_addr_o(ireq_addr), .ireq_first_o(ireq_first), .irsp_valid_i(irsp_valid_q),
      .irsp_rdata_i(irsp_rdata_q), .irsp_wide_i(irsp_wide_q));
  always_ff @(posedge clk_i) begin
    {give_o, fault_o, fault_page_o, take_back_o, ireq_valid_o, ireq_first_o, page_first_o} <=
      {give, fault, fault_page, take_back, ireq_valid, ireq_first, page_first};
    {instr_o, branch_o, fault_addr_o, va_o, ireq_addr_o} <= {instr, branch, fault_addr, va, ireq_addr};
  end
endmodule
`default_nettype wire
