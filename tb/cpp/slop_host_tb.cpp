// The host program against the simulated FPGA (#160): fpga/host/slop_host.c
// itself, linked to a stand-in for the AWS SDK whose OCL registers are those
// of slop_fpga_ocl with a second-level cache, and whose PCIS is the memory
// behind it (the F2 map). sw/fpga-tests/disk_test.c writes a disk larger
// than the cache and powers off; slop_host holds the SoC and saves the disk;
// here every byte of the file is compared. The next run boots from the file
// and the program compares it from the SoC's side.
//
// The FPGA is not reset between the runs. Each run is one slop_host command,
// in RunHost() below. Beside the disk this checks that
//   - slop_host touches the memory only while the SoC is held in reset,
//   - FENCE.I alone leaves dirty lines in the cache, and without --l2 there
//     are none,
//   - a disk file is not touched if a line that is written back meets a
//     memory error, during the run or when the SoC is held, or if the
//     write-back never ends.
//
// Usage: slop_host_tb PROGRAM DISK_KIB [--axi-lat A:B] [--axi-gap N]
//          [--axi-ready PCT] [--axi-seed S]
// Exit status: 0 pass, 1 fail, 2 timeout/usage, 4 AXI protocol error.
#include "fpga_ocl_harness.h"

#include <csetjmp>

extern "C" {
#include <fpga_clkgen.h>
#include <fpga_mgmt.h>
#include <fpga_pci.h>
int slop_host_main(int argc, char** argv);
double slop_cosim_now_s(void);
void slop_cosim_usleep(unsigned us);
void slop_cosim_exit(int code);
}

namespace {
constexpr uint64_t kDisk = 0xC80000000ULL, kRamBase = 0x80000000ULL;
constexpr uint64_t kDdrSize = 0x1000000000ULL, kHbmSize = 0x400000000ULL;
constexpr uint64_t kDiskAxi = kDisk - kRamBase;
constexpr uint64_t kL2Lines = L2_KIB * 1024 / 64;
constexpr double kHz = 62.5e6;
enum : uint32_t { CTRL_HOLD = 1, CTRL_L2_EN = 0x10 };

SparseMem ram;
Harness* h;
uint32_t disk_kib;
uint64_t mem_writes;  // lines (and single words) written over AXI

// What the test does to the FPGA during a run.
uint64_t flip_every;   // cycles between two changes of the switch, 0: never
uint64_t lose_at;      // the first line of the disk after this many mem_writes is lost, 0: none
bool fail_at_hold;     // from the hold on, the disk's memory answers with errors
bool never_ends;       // from the hold on, the clock of the SoC stands still
// What it saw.
uint32_t ctrl, final_gen;
uint64_t next_flip, flips, releases, stale;
uint32_t run_errors;  // memory errors before the hold
double skipped_s;
bool stopped;

int exit_code, fails;
jmp_buf exit_jmp;

void Check(bool ok, const char* what) {
  std::fprintf(stderr, "  %s %s\n", ok ? "ok  " : "FAIL", what);
  if (!ok) fails++;
}

// The disk of a generation, as sw/fpga-tests/disk_test.c defines it.
std::vector<uint8_t> Disk(uint32_t gen) {
  std::vector<uint8_t> d(disk_kib * 1024);
  for (size_t i = 0; i < d.size(); i += 8) {
    uint64_t v = (uint64_t(gen) << 32 | i / 4096) * 0x9E3779B97F4A7C15ULL;
    v = (v ^ v >> 29) + (i % 4096 / 8) * 0xD1B54A32D192ED03ULL;
    std::memcpy(&d[i], &v, 8);
  }
  return d;
}
uint64_t WrongLines(const std::vector<uint8_t>& want, const uint8_t* got) {
  uint64_t n = 0;
  for (size_t i = 0; i < want.size(); i += 64) n += std::memcmp(&want[i], got + i, 64) != 0;
  return n;
}
void CheckFile(const char* path, uint32_t gen) {
  bool ok;
  const std::vector<uint8_t> want = Disk(gen), got = ReadFile(path, &ok);
  if (!ok || got.size() != want.size()) return Check(false, "a disk file of the right size");
  const uint64_t bad = WrongLines(want, got.data());
  if (bad) std::fprintf(stderr, "  %llu lines of %s are wrong\n", (unsigned long long)bad, path);
  Check(bad == 0, "every byte of the disk file is right");
}

void DiskFails(bool yes) { ram.AddRegion(kDiskAxi, yes ? 0 : kDdrSize - kDiskAxi); }

void WriteCtrl(uint32_t v) {
  const bool was_held = ctrl & CTRL_HOLD, hold = v & CTRL_HOLD;
  if (was_held && !hold) {
    releases++;
    next_flip = h->cycle + flip_every;
  }
  if (hold && !was_held) {
    std::vector<uint8_t> now(disk_kib * 1024);
    for (size_t i = 0; i < now.size(); ++i) now[i] = ram.Read(kDiskAxi + i);
    stale = WrongLines(Disk(final_gen), now.data());
    run_errors = h->Rd(R_ERR_COUNT);
    if (fail_at_hold) DiskFails(true);
    stopped = never_ends;
  }
  ctrl = v;
  h->Wr(R_CTRL, v);
}

// slop_host reads or writes the memory behind the SoC's back.
bool MemoryAccess(pci_bar_handle_t bar) {
  static bool reported;
  if (!h->dut->soc_in_reset_o && !reported) {
    Check(false, "slop_host touches the memory only while the SoC is held");
    reported = true;
  }
  return bar == APP_PF_BAR4;
}

int RunHost(const char* what, std::vector<std::string> args, uint32_t gen_after) {
  std::fprintf(stderr, "%s\n", what);
  final_gen = gen_after;
  flips = releases = stale = 0;
  args.insert(args.begin(), {"slop_host", "--scrub", "never", "--no-markers", "--timeout", "4"});
  std::vector<char*> argv;
  for (std::string& a : args) argv.push_back(&a[0]);
  argv.push_back(nullptr);
  if (setjmp(exit_jmp) == 0) exit_code = slop_host_main(int(args.size()), argv.data());
  std::fflush(stdout);
  return exit_code;
}
std::string Mode(uint32_t check_gen, uint32_t write_gen, uint32_t end, uint32_t blocks = disk_kib / 4) {
  return std::to_string(uint64_t(end) << 48 | uint64_t(blocks) << 32 | write_gen << 16 | check_gen);
}
}  // namespace

// ---- the AWS SDK, and slop_host's clock --------------------------------
int fpga_mgmt_init(void) { return 0; }
int fpga_mgmt_load_local_image_sync(int, char*, uint32_t, uint32_t, fpga_mgmt_image_info*) { return 0; }
int fpga_mgmt_describe_local_image(int, fpga_mgmt_image_info* info, uint32_t) {
  std::memset(info, 0, sizeof *info);
  return 0;
}
int aws_clkgen_set_recipe(int, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t) { return 0; }
int aws_clkgen_deassert_resets(int) { return 0; }
int fpga_pci_attach(int, int, int bar_id, uint32_t, pci_bar_handle_t* handle) {
  *handle = bar_id;
  return 0;
}
int fpga_pci_detach(pci_bar_handle_t) { return 0; }
int fpga_pci_get_address(pci_bar_handle_t, uint64_t, uint64_t, void**) { return -1; }
int fpga_pci_peek(pci_bar_handle_t, uint64_t offset, uint32_t* value) {
  if (stopped) {
    skipped_s += 1e-3;
    *value = offset == R_STATUS ? 0x40 : 0;
    return 0;
  }
  if (flip_every && !(ctrl & CTRL_HOLD) && h->cycle >= next_flip) {
    h->Wr(R_CTRL, ctrl ^= CTRL_L2_EN);
    flips++;
    next_flip = h->cycle + flip_every;
  }
  *value = h->Rd(uint32_t(offset));
  return 0;
}
int fpga_pci_poke(pci_bar_handle_t, uint64_t offset, uint32_t value) {
  if (offset == R_CTRL) WriteCtrl(value);
  else h->Wr(uint32_t(offset), value);
  return 0;
}
int fpga_pci_peek64(pci_bar_handle_t bar, uint64_t offset, uint64_t* value) {
  *value = ram.Read64(offset);
  return MemoryAccess(bar) ? 0 : -1;
}
int fpga_pci_poke64(pci_bar_handle_t bar, uint64_t offset, uint64_t value) {
  ram.Write64(offset, value);
  return MemoryAccess(bar) ? 0 : -1;
}
int fpga_pci_write_burst(pci_bar_handle_t bar, uint64_t offset, uint32_t* datap, uint64_t dword_len) {
  ram.WriteBlock(offset, reinterpret_cast<uint8_t*>(datap), dword_len * 4);
  return MemoryAccess(bar) ? 0 : -1;
}
double slop_cosim_now_s(void) { return double(h->cycle) / kHz + skipped_s; }
void slop_cosim_usleep(unsigned us) {
  for (uint64_t n = uint64_t(us * 1e-6 * kHz); n; --n) h->Tick();
}
void slop_cosim_exit(int code) {
  exit_code = code;
  longjmp(exit_jmp, 1);
}

int main(int argc, char** argv) {
  AxiConfig cfg;
  std::vector<std::string> pos;
  for (int i = 1; i < argc; ++i) {
    if (const int n = cfg.Parse(argc, argv, i)) i += n - 1;
    else pos.push_back(argv[i]);
  }
  if (pos.size() != 2) {
    std::fprintf(stderr, "usage: %s PROGRAM DISK_KIB [--axi-...]\n", argv[0]);
    return 2;
  }
  disk_kib = uint32_t(std::stoul(pos[1]));
  setenv("SLOP_LOCK_DIR", "/nonexistent", 1);  // this FPGA is ours alone
  ram.AddRegion(0, kDiskAxi);
  DiskFails(false);
  ram.AddRegion(kDdrSize, kHbmSize);
  Axi4SlaveModel axi(cfg, kDw, &ram);
  axi.SetWriteObserver([](uint64_t addr, const uint8_t*, uint64_t) {
    mem_writes++;
    if (mem_writes == lose_at) DiskFails(true);
    if (lose_at && mem_writes > lose_at && addr >= kDiskAxi) {
      DiskFails(false);
      lose_at = 0;
    }
  });
  Harness harness(&axi, 1000000000);
  h = &harness;
  for (int i = 0; i < 8; ++i) h->Tick();
  ctrl = h->Rd(R_CTRL);
  h->Check("CTRL after reset (switch off)", ctrl, 0x3u);
  const uint32_t caps = h->Rd(R_CAPS);
  const bool prefetch = caps & 0x4u;
  h->Check("CAPS", caps & ~0xFF04u, L2_KIB << 16 | 0x2u);  // vlenb: fpga_ocl_tb

  const std::string bin = pos[0], load = "0xC80000000=", size = ":" + std::to_string(disk_kib) + "K";
  const char *a = "slop_host_disk_a.bin", *b = "slop_host_disk_b.bin";
  auto counters = [&] {
    std::vector<uint64_t> n;
    for (uint32_t r = R_L2_HITS_LO; r <= R_L2_LATE_LO; r += 8) {
      n.push_back(h->Rd(r));
      n.back() |= uint64_t(h->Rd(r + 4)) << 32;
    }
    return n;
  };

  mem_writes = 0;
  int rc = RunHost("1 write a disk, power off, save it",
                   {"--l2", "--bin", bin, "--mailbox", Mode(0, 1, 0), "--save", load + a + size}, 1);
  Check(rc == 0, "exit 0");
  CheckFile(a, 1);
  Check(stale >= kL2Lines / 2, "after FENCE.I and the finisher, most of the cache is still dirty");
  const std::vector<uint64_t> n1 = counters();
  Check(n1[0] != 0 && n1[1] != 0, "hits and misses counted");
  Check(n1[2] == mem_writes, "as many write-backs counted as the memory saw");

  rc = RunHost("2 boot from it, check it, write another one",
               {"--l2", "--bin", bin, "--mailbox", Mode(1, 2, 0), "--load", load + a, "--save", load + b + size}, 2);
  Check(rc == 0, "exit 0");
  CheckFile(b, 2);

  rc = RunHost("3 boot from the first one again (nothing of the second is left), write, reboot, check",
               {"--l2", "--bin", bin, "--mailbox", Mode(1, 3, 2), "--load", load + a, "--save", load + b + size}, 3);
  Check(rc == 0 && releases == 2, "exit 0 after one reboot");
  CheckFile(b, 3);

  const std::vector<uint64_t> n3 = counters();
  Check((n3[3] != 0) == prefetch && n3[5] <= n3[4] && n3[4] <= n3[3],
        "CAPS agrees with the prefetch counters and late <= used <= prefetched");
  rc = RunHost("4 with the cache switched off",
               {"--bin", bin, "--mailbox", Mode(3, 4, 0), "--load", load + b, "--save", load + a + size}, 4);
  Check(rc == 0, "exit 0");
  CheckFile(a, 4);
  Check(stale == 0 && counters() == n3, "the cache did nothing");

  flip_every = 80000 + 320 * L2_KIB;
  rc = RunHost("5 the switch changes during the run, which ends with a fail code",
               {"--l2", "--bin", bin, "--mailbox", Mode(4, 5, 1), "--load", load + a, "--save", load + b + size}, 5);
  Check(rc == 1 && flips >= 4, "exit 1 after at least four changes");
  CheckFile(b, 5);
  flip_every = 0;

  lose_at = mem_writes + 100;
  rc = RunHost("6 the memory refuses a line that is written back during the run",
               {"--l2", "--bin", bin, "--mailbox", Mode(0, 6, 0), "--save", load + b + size}, 6);
  Check(rc == 1, "exit 1");
  Check(run_errors != 0 && h->Rd(R_ERR_COUNT) == run_errors, "errors during the run, none when the SoC is held");
  CheckFile(b, 5);

  fail_at_hold = true;
  rc = RunHost("7 the memory refuses what is written back at the power-off",
               {"--l2", "--bin", bin, "--mailbox", Mode(0, 7, 0, 32), "--save", load + b + size}, 7);
  Check(rc == 1 && run_errors == 0, "exit 1, no error before the SoC is held");
  CheckFile(b, 5);
  DiskFails(false);
  rc = RunHost("8 the same at a reboot",
               {"--l2", "--bin", bin, "--mailbox", Mode(0, 8, 2, 32), "--save", load + b + size}, 8);
  Check(rc == 1 && releases == 1, "exit 1, not released again");
  CheckFile(b, 5);
  fail_at_hold = false;
  DiskFails(false);

  never_ends = true;
  rc = RunHost("9 the write-back never ends",
               {"--l2", "--bin", bin, "--mailbox", Mode(0, 9, 0, 32), "--save", load + b + size}, 9);
  Check(rc == 1, "exit 1");
  CheckFile(b, 5);

  fails += h->fails;
  std::fprintf(stderr, "%s\n", axi.Stats().c_str());
  h->dut->final();
  if (fails) std::fprintf(stderr, "SLOP HOST TB FAIL: %d checks\n", fails);
  else std::fprintf(stderr, "SLOP HOST TB PASS (%d KiB of cache, %llu cycles)\n", L2_KIB, (unsigned long long)h->cycle);
  return fails != 0;
}
