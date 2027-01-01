// Both address windows and the enable are arbitrary. A 65-bit end
// address allows a window to include the last physical byte.
`default_nettype none
module fv_pma (
    input wire [63:0] pa, b0, s0, b1, s1,
    input wire en,
    output wire ok
);
  wire in0 = pa >= b0 && {1'b0, pa} < ({1'b0, b0} + {1'b0, s0});
  wire in1 = pa >= b1 && {1'b0, pa} < ({1'b0, b1} + {1'b0, s1});
  assign ok = slop_cache_pkg::pma_cacheable(pa, en, b0, s0, b1, s1) == (en && (in0 || in1));
endmodule
`default_nettype wire
