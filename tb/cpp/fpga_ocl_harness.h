// slop_fpga_ocl as a host sees it: OCL registers through the AXI4-Lite
// port, and the AXI4 DDR model behind the bridge. For fpga_ocl_tb.cpp and
// slop_host_tb.cpp.
#ifndef SLOP_FPGA_OCL_HARNESS_H_
#define SLOP_FPGA_OCL_HARNESS_H_
#include "Vslop_fpga_ocl.h"
#include "verilated.h"
#include "axi4_slave_model.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

constexpr int kDw = 64;  // 512-bit AXI, as in the CL

enum : uint32_t {
  R_ID = 0x000, R_VERSION = 0x004, R_CTRL = 0x008, R_STATUS = 0x00C,
  R_BOOT_PC_LO = 0x010, R_BOOT_PC_HI = 0x014, R_CYCLE_LO = 0x018,
  R_CYCLE_HI = 0x01C, R_TRAP_COUNT = 0x020, R_CLK_KHZ = 0x024,
  R_HOST_FLAGS = 0x038, R_SCRATCH = 0x03C, R_TX_DATA = 0x040, R_TX_STATUS = 0x044,
  R_RX_DATA = 0x048, R_RX_STATUS = 0x04C, R_TX_DATA3 = 0x050,
  R_RAM_SIZE_MB = 0x054, R_CAPS = 0x058, R_ERR_ADDR_LO = 0x060,
  R_ERR_ADDR_HI = 0x064, R_ERR_INFO = 0x068, R_ERR_COUNT = 0x06C,
  R_FIN_STATUS = 0x070, R_FIN_VALUE = 0x074, R_RTC_LO = 0x080, R_RTC_HI = 0x084,
  R_RTC_INC = 0x088, R_MEM_CTRL = 0x0A0, R_MEM_BASE_LO = 0x0A4,
  R_MEM_BASE_HI = 0x0A8, R_MEM_SIZE_LO = 0x0AC, R_MEM_SIZE_HI = 0x0B0,
  R_MEM_SEED_LO = 0x0B4, R_MEM_SEED_HI = 0x0B8, R_MEM_MISM = 0x0BC,
  R_MEM_FADDR_LO = 0x0C0, R_MEM_FADDR_HI = 0x0C4, R_MEM_CYC_LO = 0x0C8,
  R_MEM_RERR = 0x0D0, R_L2_HITS_LO = 0x0D8, R_L2_WBACK_LO = 0x0E8,
  R_L2_PREF_LO = 0x0F0, R_L2_USED_LO = 0x0F8, R_L2_LATE_LO = 0x100,
};

inline std::vector<uint8_t> ReadFile(const char* path, bool* ok) {
  std::vector<uint8_t> d;
  FILE* f = std::fopen(path, "rb");
  *ok = f != nullptr;
  if (!*ok) return d;
  uint8_t buf[65536];
  size_t n;
  while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) d.insert(d.end(), buf, buf + n);
  std::fclose(f);
  return d;
}

struct Harness {
  VerilatedContext ctx;
  std::unique_ptr<Vslop_fpga_ocl> dut;
  Axi4SlaveModel* axi;
  uint64_t cycle = 0, max_cycles;
  int fails = 0;

  Harness(Axi4SlaveModel* a, uint64_t maxc) : dut(new Vslop_fpga_ocl{&ctx}), axi(a), max_cycles(maxc) {
    dut->clk_i = 0;
    dut->rst_ni = 0;
    dut->ddr_ready_i = 1;
    dut->hbm_ready_i = 0;
    dut->s_axil_awvalid = 0;
    dut->s_axil_wvalid = 0;
    dut->s_axil_bready = 1;
    dut->s_axil_arvalid = 0;
    dut->s_axil_rready = 1;
    AxiDrive(AxiS{}, dut.get(), kDw);
    for (int i = 0; i < 4; ++i) { dut->clk_i = i & 1; dut->eval(); }
    dut->rst_ni = 1;
  }
  void Tick() {
    if (++cycle > max_cycles) {
      std::fprintf(stderr, "\nFPGA OCL TB TIMEOUT after %llu cycles\n", (unsigned long long)cycle);
      std::exit(2);
    }
    AxiDrive(axi->Outputs(), dut.get(), kDw);
    dut->clk_i = 0;
    dut->eval();
    const AxiM m = AxiSample(dut.get(), kDw);
    dut->clk_i = 1;
    dut->eval();
    axi->Edge(m);
  }
  // AXI4-Lite master: one transaction, blocking (VALIDs held until READY).
  uint32_t Rd(uint32_t a) {
    dut->s_axil_araddr = a;
    dut->s_axil_arvalid = 1;
    for (;;) {
      dut->clk_i = 0;
      dut->eval();
      const bool fire = dut->s_axil_arready;
      Tick();
      if (fire) break;
    }
    dut->s_axil_arvalid = 0;
    for (;;) {
      dut->clk_i = 0;
      dut->eval();
      if (dut->s_axil_rvalid) {
        const uint32_t d = dut->s_axil_rdata;
        Tick();
        return d;
      }
      Tick();
    }
  }
  void Wr(uint32_t a, uint32_t d) {
    dut->s_axil_awaddr = a;
    dut->s_axil_wdata = d;
    dut->s_axil_awvalid = 1;
    dut->s_axil_wvalid = 1;
    while (dut->s_axil_awvalid || dut->s_axil_wvalid) {
      dut->clk_i = 0;
      dut->eval();
      const bool aw = dut->s_axil_awready, w = dut->s_axil_wready;
      Tick();
      if (aw) dut->s_axil_awvalid = 0;
      if (w) dut->s_axil_wvalid = 0;
    }
    for (;;) {
      dut->clk_i = 0;
      dut->eval();
      const bool b = dut->s_axil_bvalid;
      Tick();
      if (b) return;
    }
  }
  uint64_t Cycles() {
    const uint32_t lo = Rd(R_CYCLE_LO);
    return (uint64_t(Rd(R_CYCLE_HI)) << 32) | lo;
  }
  void Check(const char* what, uint32_t got, uint32_t exp) {
    if (got != exp) {
      std::fprintf(stderr, "FPGA OCL TB FAIL: %s = 0x%08x, expected 0x%08x\n", what, got, exp);
      fails++;
    }
  }
};
#endif
