// Shared definitions for the L1 caches and the core memory
// interface (see docs/CORE.md "Memory interface").
`default_nettype none
package slop_cache_pkg;
  // SLOP_SRAM_OREG adds an output register to the synchronous L1
  // arrays and the vector register file. The caches, vector unit and
  // vector load/store sequencer wait one extra cycle for each read.
  // The FPGA build registers only the vector ports (SLOP_VRF_OREG).
  /* verilator lint_off UNUSEDPARAM */
`ifdef SLOP_SRAM_OREG
  localparam bit SRAM_OREG = 1'b1;
`else
  localparam bit SRAM_OREG = 1'b0;
`endif
`ifdef SLOP_VRF_OREG
  localparam bit VRF_OREG = 1'b1;
`else
  localparam bit VRF_OREG = SRAM_OREG;
`endif
  // FPGA timing structures (#53, docs/FPGA_TIMING_53.md). Modules
  // built without this package (slop_csr, slop_mmu) take the setting
  // as a parameter from slop_core.
`ifdef SLOP_FPGA_TIMING
  localparam bit FPGA_TIMING = 1'b1;
`else
  localparam bit FPGA_TIMING = 1'b0;
`endif
  // Core data-port operations (dreq_op).
  localparam logic [1:0] DOP_LOAD  = 2'd0;  // read the aligned 64-bit word
  localparam logic [1:0] DOP_STORE = 2'd1;  // byte-masked write
  localparam logic [1:0] DOP_CLEAN = 2'd2;  // write back every dirty line (FENCE.I)
  // Direction predictor (slop_bpred): four tables of 8,192 entries,
  // with 10-bit tags and the histories below, fill 20 block RAMs.
  // Target predictor (slop_jpred): three tables of 512 entries fill
  // one block RAM each. The second-level TLB (slop_tlb2) has 512
  // sets of four pages, using three half block RAMs per way.
  localparam int unsigned BPRED_IW = 13;
  localparam int unsigned BPRED_TABLES = 4;
  localparam int unsigned BPRED_TAG = 10;
  localparam logic [3:0][7:0] BPRED_HISTORY = {8'd130, 8'd47, 8'd17, 8'd6};
  localparam int unsigned JPRED_IW = 9;
  localparam int unsigned TLB2_SETS = 512;
  /* verilator lint_on UNUSEDPARAM */

  // Physical-memory attribute: cacheable iff the cache is
  // enabled and the PA lies in one of two [base, base+size)
  // windows (size 0 disables a window). Everything else is
  // I/O: accessed uncached, one bus beat per access, in order.
  function automatic logic pma_cacheable(
      input logic [63:0] pa, input logic en,
      input logic [63:0] b0, input logic [63:0] s0,
      input logic [63:0] b1, input logic [63:0] s1);
    // A single window of N whole 2 GiB blocks starting at block 1
    // (N=40 on F2). The six-bit test fits one LUT alongside a separate
    // high-bit check. Keep the wide carry chain off the fetch ready path.
    if (b0 == 64'h8000_0000 && s0[63:37] == 0 && s0[30:0] == 0 && s1 == 0)
      return en && !(|pa[63:37]) && (|pa[36:31]) && (pa[36:31] <= s0[36:31]);

    // Compare both bounds in parallel. The windows are parameters, so
    // their ends are constants. Keep bit 64 for a window reaching 2^64.
    pma_cacheable = en &&
        (((s0 != 64'd0) && (pa >= b0) && ({1'b0, pa} < ({1'b0, b0} + {1'b0, s0}))) ||
         ((s1 != 64'd0) && (pa >= b1) && ({1'b0, pa} < ({1'b0, b1} + {1'b0, s1}))));
  endfunction
endpackage
`default_nettype wire
