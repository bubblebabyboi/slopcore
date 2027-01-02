// Prove RAM select over every 64-bit address, including the device boundary
// and addresses above the physical RAM window. Other fabric logic is unchanged.
// yosys -p "read_slang -D SYNTHESIS -Wno-unconnected-input-port -Wno-unconnected-output-port \
//   --top fv_soc_fabric rtl/soc/slop_soc_fabric.sv tb/formal/fv_soc_fabric.sv; \
//   prep -top fv_soc_fabric; sat -verify -prove ok 1"
`default_nettype none
module fv_soc_fabric (
    input wire [63:0] addr,
    input wire valid,
    output wire ok
);
  localparam logic [63:0] BASE [0:4] = '{
      64'h8000_0000, 64'h8000_0001, 64'h1_0000_0000, 64'h0, 64'hffff_ffff_ffff_ffff
  };
  wire [4:0] agree;
  for (genvar i = 0; i < 5; i++) begin : g_base
    wire ram_valid;
    slop_soc_fabric #(.RAM_BASE(BASE[i])) dut (
        .m_req_addr_i(addr), .m_req_valid_i(valid), .r_req_valid_o(ram_valid));
    assign agree[i] = (ram_valid == (valid && (addr >= BASE[i])));
  end
  assign ok = &agree;
endmodule
`default_nettype wire
