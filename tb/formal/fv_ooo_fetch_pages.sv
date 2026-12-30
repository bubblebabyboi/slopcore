// One transition of the 16-entry instruction translation and PMP cache
// (#193). Start with arbitrary rows, flags and MMU replies. Translation
// and permission checks inside the MMU are outside this proof.
`default_nettype none
module fv_fetch_pages_case #(parameter bit MMU) (
    input wire [3:0] probe_i,
    input wire clk_i, rst_ni, wants_i, moves_i, step_i, empty_i,
    input wire [63:1] pc_i, next_i, look_i,
    input wire pa_ok_i, fault_i, fault_page_i, allow_i, page_allow_i,
    input wire [63:0] pa_i,
    output wire ok
);
  wire ok_o, split_o, fault_o, fault_page_o, look_ok_o, asks_o;
  wire [43:0] page_o, look_page_o;
  wire [63:0] va_o;
  slop_ooo_fetch_pages #(.PAGES(16), .HAS_MMU(MMU)) dut (.*);

  // Follow an arbitrary row across the edge. The free choice of probe_i
  // checks both installation and preservation of every other row.
  // A valid row grants its entire 4 KiB page. A split page grants one word
  // to the waiting PC and must not grant a hit on the other read port.
  wire selected = dut.va_q[15:12] == probe_i;
  logic [3:0] at;
  logic [91:0] row;
  logic valid;
  always_ff @(posedge clk_i) begin
    at <= probe_i;
    row <= (selected && dut.keep_q) ? {dut.va_q[63:16], dut.page_q} : dut.ram[probe_i];
    valid <= rst_ni && !empty_i &&
             (selected && dut.keep_q && !dut.ask_q ? !dut.split_q : dut.valid_q[probe_i]);
  end
  wire intact = dut.ram[at] == row && dut.valid_q[at] == (rst_ni && valid);
  wire [91:0] here = dut.ram[pc_i[15:12]];
  wire [91:0] other = dut.ram[look_i[15:12]];
  wire hit = dut.valid_q[pc_i[15:12]] && here[91:44] == pc_i[63:16];
  wire seen = dut.valid_q[look_i[15:12]] && other[91:44] == look_i[63:16];
  wire grant = hit || dut.word_q;
  wire replies = ok_o == grant && split_o == (dut.word_q && dut.split_q) &&
                 page_o == (MMU ? here[43:0] : pc_i[55:12]) &&
                 look_ok_o == seen && look_page_o == (MMU ? other[43:0] : look_i[55:12]) &&
                 fault_o == dut.fault_q && fault_page_o == dut.fault_page_q &&
                 asks_o == dut.ask_q && va_o == {dut.va_q, 2'b00};

  // Ask until translation or fault. Capture the entire response together
  // and install an allowed word one cycle later. Redirects discard the
  // pending reply. A context change can restart without a lookup.
  wire allowed = allow_i && pa_i < (64'd1 << 56);
  wire success = pa_ok_i && !fault_i && allowed;
  wire error = fault_i || (pa_ok_i && !allowed);
  wire start = wants_i && !grant && !dut.fault_q && !dut.keep_q;
  wire consume = moves_i || (step_i && (dut.word_q || dut.fault_q));
  logic ask, keep, word_valid, fault, page_fault, split;
  logic [63:2] va;
  logic [43:0] page;
  always_ff @(posedge clk_i) begin
    ask <= rst_ni && (moves_i ? empty_i : dut.ask_q ? !(success || error) : start);
    keep <= rst_ni && !moves_i && dut.ask_q && success;
    word_valid <= rst_ni && !consume && (dut.word_q || (dut.keep_q && !dut.ask_q));
    fault <= rst_ni && !consume && (dut.ask_q ? error : dut.fault_q);
    va <= empty_i ? next_i[63:2] : (dut.ask_q || dut.keep_q) ? dut.va_q : pc_i[63:2];
    page <= dut.ask_q ? pa_i[55:12] : dut.page_q;
    split <= dut.ask_q ? !page_allow_i : dut.split_q;
    page_fault <= dut.ask_q ? (fault_i && fault_page_i) : dut.fault_page_q;
  end
  wire state_ok = {dut.ask_q, dut.keep_q, dut.word_q, dut.fault_q} ==
                  (rst_ni ? {ask, keep, word_valid, fault} : '0);
  assign ok = intact && replies && state_ok && dut.va_q == va &&
              dut.page_q == page && dut.split_q == split && dut.fault_page_q == page_fault;
endmodule

module fv_ooo_fetch_pages (
    input wire [3:0] probe_i,
    input wire clk_i, rst_ni, wants_i, moves_i, step_i, empty_i,
    input wire [63:1] pc_i, next_i, look_i, said_i,
    input wire pa_ok_i, fault_i, fault_page_i, allow_i, page_allow_i,
    input wire [63:0] pa_i,
    input wire [20:1] hop_i,
    output wire ok
);
  wire translated, bare;
  fv_fetch_pages_case #(.MMU(1)) sv39 (.ok(translated), .*);
  fv_fetch_pages_case #(.MMU(0)) physical (.ok(bare), .*);

  // Compute the target in bytes and compare with the full address,
  // independently of the early carry test on halfword addresses.
  wire [63:1] to_o;
  wire right_o;
  slop_ooo_fetch_target target (.*);
  wire [63:0] dest = {pc_i, 1'b0} + 64'($signed({hop_i, 1'b0}));
  assign ok = translated && bare && {to_o, 1'b0} == dest && right_o == ({said_i, 1'b0} == dest);
endmodule
`default_nettype wire
