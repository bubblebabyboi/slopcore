// Simulation-only record of a measured region on the out-of-order core, for
// `make -C sim perf` (docs/PERFORMANCE.md). It takes the place of slop_perf.svh,
// which knows the pipeline of the in-order core: the same markers and the same
// line for each region, and the counters of both files (all but stk_*) count the same things.
// It only reads signals.
//
// Every cycle of a region is one of these, by the oldest instruction in the window:
//   stk_retire   it commits (and perhaps the next one, too: ret_lane1)
//   stk_trap     a trap or an interrupt is taken
//   stk_load, stk_muldiv, stk_fpu, stk_vec
//                it is not over, and is a load, a multiply or divide, FP, vector
//   stk_oldest   it is not over, and is something else
//   stk_flush    the window is empty since it was emptied (a wrong guess, CSRs, FENCE.I, ...)
//   stk_fetch    the window is empty because fetch had nothing
/* verilator coverage_off */
  typedef enum logic [5:0] {
    PE_STK_RETIRE, PE_STK_TRAP, PE_STK_LOAD, PE_STK_MULDIV, PE_STK_FPU, PE_STK_VEC, PE_STK_OLDEST,
    PE_STK_FLUSH, PE_STK_FETCH,
    PE_CYCLES, PE_INSTRET, PE_RET_LANE1,
    PE_RET_LOAD, PE_RET_STORE, PE_RET_BRANCH, PE_RET_JUMP, PE_RET_MULDIV, PE_RET_FP, PE_RET_VEC,
    PE_RET_VLS, PE_RET_VSET,
    PE_BR_MISS, PE_JALR_REDIR,    // committed branches and jumps that were guessed wrong
    PE_FLUSH,                     // all times that the window was emptied
    PE_TRAP_EXC, PE_TRAP_IRQ, PE_TLB2_HIT,
    PE_IC_ACCESS, PE_IC_MISS, PE_IC_UNC, PE_DC_LOAD, PE_DC_STORE, PE_DC_MISS,
    PE_BUS_IFILL, PE_BUS_IUNC, PE_BUS_DFILL, PE_BUS_DWB, PE_BUS_DUNC,
    PE_BUS_BUSY_CYC, PE_BUS_REQ_WAIT, PE_BUS_RSP_WAIT,
    PE_COUNT
  } perf_ev_e;

  logic        perf_on, perf_flushed;       // a region is open; nothing came since the last flush
  logic [7:0]  perf_region;
  logic [63:0] perf_mcycle, perf_minstret;  // when it began
  longint      perf_cnt [int'(PE_COUNT)];
  // The core only knows "vector" (event 8). By place in the window: which of the three classes.
  perf_ev_e    perf_vec [slop_ooo_pkg::WINDOW];
  int          perf_seq, perf_fd;
  initial begin
    {perf_on, perf_flushed} = '0;
    perf_seq = 0;
    perf_fd = 0;
  end

  /* verilator lint_off BLKSEQ */            // in one process, in this order
  function automatic void perf(input perf_ev_e e, input logic happens);
    if (happens) perf_cnt[e]++;
  endfunction

  function automatic void perf_write();
    string path, name;
    longint stk_sum = 0;
    if (perf_fd == 0) begin
      perf_fd = 32'h8000_0002;               // stderr
      if ($value$plusargs("slop_perf=%s", path)) begin
        perf_fd = $fopen(path, "a");
        if (perf_fd == 0) $fatal(1, "slop_perf: cannot open %s", path);
      end
    end
    $fwrite(perf_fd, "SLOP_PERF v1 region=%0d seq=%0d", perf_region, perf_seq);
    for (int i = 0; i < int'(PE_COUNT); i++) begin
      automatic perf_ev_e e = perf_ev_e'(6'(i));
      name = e.name();
      name = name.substr(3, name.len() - 1);  // without PE_
      name = name.tolower();
      $fwrite(perf_fd, " %s=%0d", name, perf_cnt[i]);
      if (i <= int'(PE_STK_FETCH)) stk_sum += perf_cnt[i];
    end
    $fwrite(perf_fd, " mcycle_begin=%0d mcycle_delta=%0d minstret_delta=%0d", perf_mcycle,
            u_core.u_csr.mcycle_q - perf_mcycle, u_core.u_csr.minstret_q - perf_minstret);
    $fwrite(perf_fd, " cfg_sram_oreg=%0d cfg_vrf_oreg=%0d cfg_ic=%0dx%0dx%0d cfg_dc=%0dx%0dx%0d",
            SRAM_OREG, VRF_OREG, IC_SETS, IC_WAYS, LINE_BYTES, OOO_DC_SETS, DC_WAYS, LINE_BYTES);
    $fwrite(perf_fd, " cfg_cache_en=%0d stk_sum=%0d\n", cache_en_i, stk_sum);
    $fflush(perf_fd);
    perf_seq++;
  endfunction

  always @(posedge clk_i or negedge rst_ni)
    if (!rst_ni) perf_on = 1'b0;
    else begin
      if (u_core.csr_we && (u_core.csr_addr == 12'h33F) && (u_core.csr_wdata[63:16] == 48'h5045)) begin
        if (perf_on && (u_core.csr_wdata[7:0] == 8'd2)) perf_write();
        perf_on = u_core.csr_wdata[7:0] == 8'd1;
        perf_region = u_core.csr_wdata[15:8];
        perf_mcycle = u_core.u_csr.mcycle_q;
        perf_minstret = u_core.u_csr.minstret_q;
        perf_cnt = '{default: 0};
      end
      if (perf_on) begin
        automatic perf_ev_e stk = PE_STK_FETCH;
        automatic logic line = bus_req_len_o != 8'd0;
        // Not the other beats of a written line
        automatic logic first = bus_req_valid_o && bus_req_ready_i &&
                                !(line && ((bus_req_addr_o % 64'(LINE_BYTES)) != 64'd0));
        if (u_core.commit[0].valid)     stk = PE_STK_RETIRE;
        else if (u_core.trap)           stk = PE_STK_TRAP;
        else if (u_core.holds.load)     stk = PE_STK_LOAD;
        else if (u_core.holds.muldiv)   stk = PE_STK_MULDIV;
        else if (u_core.holds.fp)       stk = PE_STK_FPU;
        else if (u_core.holds.vec)      stk = PE_STK_VEC;
        else if (|u_core.taken_q)       stk = PE_STK_OLDEST;
        else if (perf_flushed)          stk = PE_STK_FLUSH;
        perf(stk, 1'b1);
        perf(PE_CYCLES, 1'b1);
        for (int l = 0; l < 2; l++) begin
          perf(PE_INSTRET, u_core.commit[l].valid);
          perf(PE_RET_LOAD, u_core.kind[l].load);
          perf(PE_RET_STORE, u_core.kind[l].store);
          perf(PE_RET_BRANCH, u_core.kind[l].branch);
          perf(PE_RET_JUMP, u_core.kind[l].jump);
          perf(PE_RET_MULDIV, u_core.kind[l].muldiv);
          perf(PE_RET_FP, u_core.kind[l].fp);
          perf(perf_vec[slop_ooo_pkg::ROB_W'(int'(u_core.progress.oldest) + l)], u_core.kind[l].vec);
        end
        perf(PE_RET_LANE1, u_core.commit[1].valid);
        // The events of the hardware counters (docs/CORE.md)
        perf(PE_BR_MISS, u_core.ev[2]);
        perf(PE_JALR_REDIR, u_core.ev[4]);
        perf(PE_FLUSH, u_core.flush.valid);
        perf(PE_TRAP_EXC, u_core.ev[23]);
        perf(PE_TRAP_IRQ, u_core.ev[24]);
        perf(PE_TLB2_HIT, u_core.ev[25]);
        perf(PE_IC_ACCESS, u_core.ev[16]);
        perf(PE_IC_MISS, ev_imiss);
        perf(PE_IC_UNC, ireq_valid && ireq_ready &&
                        !pma_cacheable(ireq_addr, cache_en_i, C0_BASE, C0_SIZE, C1_BASE, C1_SIZE));
        perf(PE_DC_LOAD, u_core.ev[18]);
        perf(PE_DC_STORE, u_core.ev[19]);
        perf(PE_DC_MISS, u_core.ev_dmiss);
        perf(PE_BUS_IFILL, first && bus_req_inst_o && line);
        perf(PE_BUS_IUNC, first && bus_req_inst_o && !line);
        perf(PE_BUS_DFILL, first && !bus_req_inst_o && !bus_req_write_o && line);
        perf(PE_BUS_DWB, first && !bus_req_inst_o && bus_req_write_o && line);
        perf(PE_BUS_DUNC, first && !bus_req_inst_o && !line);
        perf(PE_BUS_BUSY_CYC, u_arb.open_q[0] || bus_req_valid_o);
        perf(PE_BUS_REQ_WAIT, bus_req_valid_o && !bus_req_ready_i);
        perf(PE_BUS_RSP_WAIT, u_arb.open_q[0] && !bus_req_valid_o && !bus_rsp_valid_i);
      end
      for (int l = 0; l < 2; l++)
        if (u_core.uop[l].d.valid)
          perf_vec[u_core.uop[l].rob[slop_ooo_pkg::ROB_W-1:0]] =
              u_core.ctrl_q[l].vset ? PE_RET_VSET :
              (u_core.ctrl_q[l].mem_read || u_core.ctrl_q[l].mem_write) ? PE_RET_VLS : PE_RET_VEC;
      if (u_core.flush.valid) perf_flushed = 1'b1;
      else if (|u_core.taken_q) perf_flushed = 1'b0;
    end
  /* verilator lint_on BLKSEQ */
/* verilator coverage_on */
