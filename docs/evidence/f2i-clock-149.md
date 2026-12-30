# Float-to-integer alignment on the FPGA (#149)

The shift in `f2i_s1` keeps the integer and guard bit. A mask checks the
discarded bits in parallel. For each input bit `i`, the shift discards it
exactly when `i + 12 < sh`. At exponent −1 this leaves the hidden bit as
the guard and tests the other 52 bits for an exact tie.

In the isolated `slop_fpu`, the path from `ua_q` to `f2i_q` fell from nine
logic levels to eight in both configurations. Other paths still take nine.
The conversion still takes three cycles. These counts are from Yosys
mapping for UltraScale+ before placement and routing. They do not
establish a clock frequency.

| STREAM | Conversion levels | FPU LUTs | FPU registers | DSPs |
|---|---|---|---|---|
| 0 | 9 → 8 | 10,526 → 9,775 | 1,859 unchanged | 12 unchanged |
| 1 | 9 → 8 | 10,646 → 10,556 | 2,200 unchanged | 12 unchanged |

## Reproduce

Run both blocks in Bash at the repository root with the full Git history.
The first block reads the original `slop_fpu_ops.svh` by Git blob ID.
The tools used were sv2v 0.0.13 and Yosys 0.69+post (`143eb14f`).

All three SAT checks passed. They compare all 77 bits entering `f2i_q`
for all rounding modes and integer destinations. The first
two cover every 64-bit operand interpreted as boxed binary32 (including
bad boxes) and binary64. The third bypasses unpacking and checks every
139-bit stage operand. Moving the sticky mask down one bit caused the
binary32 proof to fail as expected.

```sh
set -euo pipefail
d=build/f2i
mkdir -p "$d/ref"
cp rtl/core/slop_fpu{.sv,_pkg.sv} "$d/ref/"
git cat-file blob 462bdbe89e1ca196c8198b543fd2afcb9324605d > "$d/ref/slop_fpu_ops.svh"
{
  cat <<'SV'
module check import slop_fpu_pkg::*; (
    input wire [63:0] a, input wire fmt_d, direct,
    input wire unpacked_t state, input wire [2:0] rm,
    input wire [1:0] aux, output wire ok);
SV
  sed -n '/function automatic fp_f2i_t f2i_s1(/,/endfunction/p' "$d/ref/slop_fpu_ops.svh" |
    sed 's/f2i_s1(/f2i_ref(/'
  cat <<'SV'
  unpacked_t u;
  assign u = direct ? state : unpack(a, fmt_d);
  assign ok = f2i_ref(u, rm, aux) == f2i_s1(u, rm, aux);
endmodule
SV
} > "$d/check.sv"
sv2v -DSYNTHESIS -Irtl/core rtl/core/slop_fpu_pkg.sv "$d/check.sv" > "$d/check.v"
yosys -Q -p "read_verilog $d/check.v; prep -top check -flatten; opt
  sat -verify -prove ok 1 -set direct 0 -set fmt_d 0
  sat -verify -prove ok 1 -set direct 0 -set fmt_d 1
  sat -verify -prove ok 1 -set direct 1"
```

Compare both versions using the same FPU wrapper and package.

```sh
make build/tools/ooo_levels
for stream in 0 1; do
  for src in build/f2i/ref rtl/core; do
    echo "$src"
    build/tools/ooo_levels slop_fpu STREAM="$stream" -I"$src" --list=6 --depth \
      "$src/slop_fpu_pkg.sv" "$src/slop_fpu.sv" |
      grep -E '^slop_fpu |ua_q > f2i_q'
  done
done
```

## Whole core with the MMU enabled

Flattening the two-lane scalar CPU changes how ABC maps the circuit.
The conversion still takes 10 logic levels in this map. The longest
path moved from the fetch table to operand selection and remained at
11 levels. The number of endpoints at that depth rose from 8 to 25.
This run shows a smaller design, with no demonstrated clock gain.

| Measure | Before | After |
|---|---:|---:|
| Logic LUTs | 88,317 | 84,906 |
| LUTs as RAM | 6,408 | 6,408 |
| Registers | 26,580 | 26,580 |
| 18 Kbit block RAMs | 126 | 126 |
| DSPs | 24 | 24 |
| Register group pairs at 10 levels or more | 293 | 158 |

To compare, run the following on `b88575c6` and on this branch with GNU
Make. Both builds include the MMU and second-level TLB. The mapper
uses a flat netlist so it can optimize across module boundaries.

```sh
make build/tools/ooo_levels
cat > build/depth.mk <<'MAKE'
flat-depth:
	@$(ROOT)/build/tools/ooo_levels slop_cpu $(LEVEL_VECTOR) -I$(RTL) -DSLOP_FPGA_TIMING -DSLOP_VRF_OREG --list=10 --depth $(CPU_RTL)
MAKE
make -s -C sim -f Makefile -f ../build/depth.mk VECTOR=0 flat-depth > build/depth.log
head -2 build/depth.log
grep 'ua_q > .*f2i_q' build/depth.log
```

Two short scalar SoC CoreMark simulations using GCC 16.2.0 matched the
baseline byte for byte in the performance traces. Each run took 3,501,077
timed cycles for 20 iterations, retired 5,246,401 instructions and returned
CRC `0x4983`. The score stays at 5.71 CoreMark/MHz.
