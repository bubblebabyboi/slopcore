// The M1 translation and all cache state it sees can take arbitrary
// values (prove_pick.sh). Check after one edge, without assuming a hit,
// permission, mutually exclusive sources, valid tags or even a live load.
`default_nettype none
module fv_ooo_pick import slop_ooo_pkg::*; #(
    parameter bit HAS_MMU = 1'b1,
    parameter int unsigned SETS = 64, WAYS = 8, PART = 8
) (input wire clk_i, rst_ni, output wire ok);
  cache_page_t page;
  cache_keys_t keys;
  slop_ooo_mem #(.HAS_MMU(HAS_MMU)) mem (.clk_i, .rst_ni, .keys_o(keys), .cache_page_o(page));
  slop_ooo_dcache #(.SETS(SETS), .WAYS(WAYS), .PART(PART), .EARLY_PICK(1'b1)) dut (
      .clk_i, .rst_ni, .keys_i(keys), .page_i(page));

  // First check the page independently of the cache geometry. Compare
  // every RAM enable and the store/refill enable to the late comparison.
  logic [9:0] key_q;
  always_ff @(posedge clk_i) key_q <= keys.use_direct ? keys.direct : keys.tlb;
  logic [WAYS-1:0] old;
  for (genvar r = 0; r < int'(WAYS); r++)
    assign old[r] = dut.m2_there_q[r] && (dut.m2_part_q[r] == dut.m2_addr.tag[PART-1:0]);
  wire old_new = dut.m2_new_q && (dut.m2_new_part_q == dut.m2_addr.tag[PART-1:0]);
  assign ok = (key_q == page.page[9:0]) && ({old_new, old} == {dut.pick_new, dut.pick});
endmodule
`default_nettype wire
