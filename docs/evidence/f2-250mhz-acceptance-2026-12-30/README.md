# Reboot, disk persistence and OpenSSL on the 250 MHz F2

On 2026-12-30 UTC we loaded the [public image](https://github.com/bubblebabyboi/slopcore/releases/tag/slop-linux-f2-250-2026-12-30) `agfi-0137d4febc74b170c` onto a physical AWS F2 again. The design is unchanged from [the release run](../f2-250mhz-release-2026-12-30/README.md). Two lanes, scalar, Sv39 enabled. The host measured 250,000,152.1 Hz over 120 seconds. The [clock log](clock.txt) includes the measurement uncertainty and each boot interval.

## Debian reboot and persistence

We downloaded the kernel, OpenSBI firmware, scalar device tree and Debian disk from the release and checked them against its SHA-256 manifest. The decompressed 8 GiB disk had SHA-256 `dbbca94fc37ffcdde8f3483f5e4cdfa77c30fd8cabc2b6a41a7679afcff6c2f7`. The [console checker](../../../tools/linux-check/) drove the real `slop_host` with `--cmd`. All boots used `--verify --keep-timebase` and a 250,000,000 Hz timebase.

1. **[24/24 checks passed](reboot.txt)** on the original disk. Debian built and ran the examples, checked both memory nodes, wrote a marker to the writable root filesystem and rebooted. The host counted exactly one reboot with `--on-reboot rerun`. Debian found the marker and powered off cleanly.
2. The host saved all 8 GiB from address `0xC80000000` after power-off. The saved disk had SHA-256 `6767379d7d3424455c4f8f33505d6345dc1440c6ccfa962343b865ca348f4775`. A new host process loaded that file at the same address. **[2/2 checks passed](reload.txt)** including the marker check with `--persist-check` and a clean power-off.

The host save and reload provide persistence across runs. The test does not assume the FPGA memory retains its contents when powered down. Times in the console logs include host loading and verification.

## OpenSSL on a separate copy of the disk

The release disk has the Debian OpenSSL libraries. We added the matching command-line executable and a test script to a disposable copy of the pristine disk. The original release files and the persistence run above are unchanged.

We extracted the riscv64 CLI from Debian security package `openssl_3.5.7-1~deb13u3_riscv64.deb` after verifying the signed snapshot index (2026-10-20 00:00 UTC) and package digest `8a0272ed7ef0daa3b8087524162dfc29772012d33c4e3d176c4a3b38ab6e49ca`. The executable SHA-256 was `238fc01126b85d37d057656dbb0a09a91a358095bf649a5640877c2112417987`. We checked the executable, libcrypto and libssl in the guest.

```sh
unset OPENSSL_riscvcap
/opt/openssl info -cpusettings
/opt/openssl speed -elapsed -seconds 3 -evp aes-128-gcm
OPENSSL_riscvcap=rv64gc /opt/openssl info -cpusettings
OPENSSL_riscvcap=rv64gc /opt/openssl speed -elapsed -seconds 3 -evp aes-128-gcm
```

| Bytes per message | Automatic MB/s | RV64GC MB/s | Ratio |
|---:|---:|---:|---:|
| 16 | 2.162 | 0.975 | 2.216× |
| 64 | 7.213 | 2.340 | 3.082× |
| 256 | 17.534 | 3.615 | 4.851× |
| 1,024 | 27.289 | 4.180 | 6.529× |
| 8,192 | 34.027 | 4.376 | 7.775× |
| 16,384 | 34.811 | 4.375 | 7.958× |

One pass per configuration, automatic first, using decimal MB/s. [The guest output](openssl.txt) records operation counts, elapsed time, capabilities and rates. The [console checks](library.txt) passed. OpenSSL detected scalar AES and carry-less multiplication among other extensions. The RV64GC override disabled all optional extensions, so these ratios measure their combined benefit for this workload. They cannot isolate AES instructions alone.

## What the released checkpoint contains

We downloaded the [Developer CL archive](https://github.com/bubblebabyboi/slopcore/releases/download/slop-linux-f2-250-2026-12-30/slop_f2_250_690a525e.Developer_CL.tar) from GitHub and checked both hashes against the [release record](../f2-250mhz-release-2026-12-30/README.md#full-f2-timing). Vivado 2025.2 build 6299465 reopened `2026_12_30-115828.SH_CL_routed.dcp` (SHA-256 `32e2b714444362312a7a408567db71e5a0254ce9dffe4b945fee9d39d42830e8`). The route was complete with no routing errors. The connected core clock period was 4.000 ns. The core passed both setup and hold checks.

The four [AES RAM blocks](aes.txt) are RAMB18E2 primitives at X2Y252 through X2Y255. Each has **DOA_REG = 1 and DOB_REG = 1**. To repeat this check, open the extracted checkpoint in Vivado and run

```tcl
foreach c [get_cells -hierarchical -filter {NAME =~ *u_aes* && REF_NAME =~ RAMB*}] {
    puts [list $c [get_property REF_NAME $c] [get_property LOC $c] [get_property DOA_REG $c] [get_property DOB_REG $c]]
}
```

### Where the 250 MHz margin goes

These are the three slowest paths between registers on the core clock. Names omit the common CPU hierarchy. Routing accounts for 73–82% of the data delay in these three paths. The first is the index of the retiring instruction feeding CSR read data. The second crosses address translation, and the third goes from load translation to the issue queue.

| Source → destination | Slack | Logic levels | Logic delay | Routing delay |
|---|---:|---:|---:|---:|
| `u_head/take_q_reg[1]` → `csr_rdata_reg[56]` | +0.019 ns | 12 | 1.026 ns | 2.815 ns |
| `u_csr/satp_q_reg[63]` → `u_fetch/u_pages/ask_q_reg` | +0.021 ns | 9 | 0.880 ns | 2.785 ns |
| `u_mem/m2_q_reg[page][17]` → `u_iq/won_q_reg[1][0]` | +0.021 ns | 11 | 0.702 ns | 3.152 ns |

The [100 slowest core endpoints](core-paths.tsv) had 19–58 ps setup slack. These figures come from the routed system at 250 MHz. Recheck them after the integration build in #485. A different placement can change their order.

## Separate 3.333 ns arithmetic unit test

The [arithmetic test wrapper](../../../rtl/ooo/slop_ooo_slow_top.sv) includes AES, carry-less multiplication, the integer multiplier and divider. From the [same source](https://github.com/bubblebabyboi/slopcore/tree/690a525eb5625c6b1488d08124267525d718f7cb) run

```sh
vivado -mode batch -source fpga/scripts/ooo_clock.tcl -tclargs build/ooo-clock 3.333 slow_fpga
```

Vivado placed and routed this block alone for `xcvu47p-fsvh2892-2-e`, with `FPGA_TIMING=1`. The worst register-to-register setup slack was **+0.655 ns** with 13 logic levels. The slowest path ran inside the divider, from `x_q_reg[63]` to `w0_q_reg[45]`. The wrapper used 4,709 LUTs, 1,842 registers and four RAMB18E2 blocks. See [the unit report excerpt](unit.txt).

The isolated test has no shell or core interconnect. Vivado warns about the missing clock source location (`HD.CLK_SRC`), unconstrained partition pins and limited out-of-context DRC coverage. Clock skew and upstream routing are therefore incomplete. Only the integrated 250 MHz system has a hardware result here.
