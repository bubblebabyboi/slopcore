# F2 implementation measurements at 3.750 ns

Each row represents an independent implementation trial. All use the same
two-lane scalar configuration with Sv39, 64 KiB L1I, 128 KiB L1D, 4 MiB L2
and Vivado 2025.2. The placement experiments share the baseline post-opt
checkpoint. Other RTL variants use fresh synthesis and implementation.
The first six trials compare changes with the original RTL. Every subsequent
trial starts from the combined MMU and D-cache change.

See the [first six configurations](https://github.com/bubblebabyboi/slopcore/blob/b5dd4851/docs/evidence/f2-266mhz-486/README.md)
and [seven follow-ups](https://github.com/bubblebabyboi/slopcore/blob/b5dd4851/docs/evidence/f2-266mhz-486/controls.md)
for component commits, flags and tests. These checkpoints are diagnostic.
A fully routed netlist can still fail its clock requirement.

## Timing at each stage

The first four columns of measurements show worst setup slack (ps) after
placement, AggressiveFanoutOpt, AggressiveExplore physical optimization and
final routing. More negative is worse. The remaining columns give final
total negative setup slack (ns), failing setup endpoints and minimum hold
slack (ps). The full Shell and core-clock reports agree on setup slack,
total negative slack and number of failures. Hold is for the full Shell.
Every route had zero hold, pulse-width and routing errors.

| Variant | Place | Fanout | Phys | Route | TNS | Failing | Hold |
|---|---:|---:|---:|---:|---:|---:|---:|
| base2 | -1954 | -1818 | -808 | -582 | -2156.166 | 10496 | 8 |
| mmu2 | -1161 | -969 | -592 | -560 | -2611.993 | 10992 | 0 |
| cache | -1337 | -944 | -527 | -544 | -1441.416 | 8681 | 5 |
| mmu-cache | -1380 | -790 | -424 | -245 | -349.698 | 4002 | 10 |
| place | -1232 | -935 | -560 | -506 | -2331.522 | 12217 | 7 |
| fanout | -1102 | -844 | -559 | -601 | -2729.162 | 13125 | 7 |
| next-head | -1008 | -824 | -426 | -301 | -521.229 | 4582 | 10 |
| next-quick | -1480 | -845 | -451 | -482 | -1493.388 | 8453 | 6 |
| next-l2 | -572 | -509 | -245 | -357 | -629.594 | 4626 | 9 |
| next-stack | -1212 | -814 | -405 | -349 | -717.907 | 5458 | 7 |
| bus-fabric | -1402 | -861 | -511 | -496 | -1585.263 | 8232 | 10 |
| bus-return | -773 | -710 | -398 | -256 | -411.687 | 4203 | 2 |
| bus-joined | -792 | -710 | -426 | -423 | -844.487 | 5960 | 10 |

## Where signals arrive late

Each failed capture pin counts once. The columns are mutually exclusive
until the last three. **Cross** means the source and destination fall
into different groups. **Wire** divides summed routing delay by summed
data path delay across the worst 250 raw-clock setup paths in that
trial. **Skew** counts negative clock skews in that same sample.
These are neither whole-design averages nor independent samples of
different logic cones.

| Variant | MMU | Front | L1 | Lower | Execute | Commit | Other | Cross | Wire | Skew |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| base2 | 1844 | 752 | 3092 | 1532 | 1376 | 1159 | 741 | 6622 | 74.7% | 193 |
| mmu2 | 1042 | 945 | 3175 | 1733 | 1783 | 1825 | 489 | 6584 | 84.3% | 192 |
| cache | 2237 | 600 | 1551 | 1258 | 939 | 1690 | 406 | 5830 | 83.0% | 142 |
| mmu-cache | 685 | 398 | 914 | 623 | 1005 | 235 | 142 | 2135 | 80.8% | 187 |
| place | 2423 | 954 | 2616 | 1275 | 1712 | 2508 | 729 | 7908 | 84.0% | 197 |
| fanout | 2998 | 1032 | 2460 | 1390 | 1533 | 3039 | 673 | 7195 | 80.8% | 230 |
| next-head | 1140 | 248 | 699 | 812 | 675 | 797 | 211 | 3434 | 80.0% | 183 |
| next-quick | 1637 | 777 | 1921 | 1302 | 1708 | 819 | 289 | 4939 | 79.8% | 192 |
| next-l2 | 616 | 698 | 580 | 890 | 823 | 720 | 299 | 3164 | 76.4% | 220 |
| next-stack | 966 | 428 | 829 | 932 | 1113 | 759 | 431 | 2730 | 78.2% | 170 |
| bus-fabric | 829 | 643 | 2354 | 1463 | 1187 | 1379 | 377 | 5525 | 83.8% | 196 |
| bus-return | 280 | 291 | 640 | 937 | 1081 | 678 | 296 | 2920 | 78.1% | 224 |
| bus-joined | 856 | 565 | 1208 | 1312 | 992 | 522 | 505 | 3557 | 81.3% | 205 |

[The classifier](paths.awk) uses top-level hierarchy under the core.
MMU includes the page interface. Front includes fetch, decode and rename.
L1 includes both first-level caches. Lower includes fabric, L2 and bridge.
Execute includes issue, memory, store queue, FP and slow units. Commit
includes head, ROB and CSR. Other includes wrapper and peripheral logic,
clock converter pins and registers directly in the top level. The subsystem
notes separately count paths by launch **or** capture block, so those
counts can overlap.

For each checkpoint use `get_timing_paths -delay_type max -nworst 1
-max_paths 60000 -slack_lesser_than 0`. Save slack in ns, source pin,
destination pin and logic levels as four tab-separated fields per path.
Export the worst 250 setup paths from and to the core clock with
`report_timing -delay_type max -max_paths 250 -nworst 1`. Check that
endpoint counts and worst slack in both the Shell and core timing
summaries match the classifier output. Its inputs are the full negative
path list and the detailed timing sample from the same design.

```sh
awk -f paths.awk route.fail.tsv route.core_paths.rpt
```

## Routed resources

Scopes are nested. **Top** includes the Shell, **CL** includes all customer
logic and **core** is the `u_core` instance, which excludes the I-cache
and L2. All trials have the same RAM and DSP counts within each scope.

| Scope | RAMB36 | RAMB18 | UltraRAM | DSP |
|---|---:|---:|---:|---:|
| top | 187 | 19 | 128 | 24 |
| CL | 187 | 19 | 128 | 24 |
| u_core | 63 | 16 | 0 | 21 |

| Variant | Top LUT | Top FF | CL LUT | CL FF | Core LUT | Core FF |
|---|---:|---:|---:|---:|---:|---:|
| base2 | 114389 | 124682 | 111457 | 114401 | 52115 | 26504 |
| mmu2 | 113948 | 126096 | 111016 | 115815 | 52081 | 27250 |
| cache | 114404 | 126134 | 111472 | 115853 | 52428 | 27518 |
| mmu-cache | 114557 | 126192 | 111625 | 115911 | 52621 | 27304 |
| place | 114578 | 126279 | 111646 | 115998 | 52285 | 27530 |
| fanout | 114903 | 126188 | 111971 | 115907 | 52602 | 27490 |
| next-stack | 114855 | 126138 | 111923 | 115857 | 52877 | 27526 |
| next-head | 114389 | 126189 | 111457 | 115908 | 52374 | 27523 |
| next-quick | 114690 | 126445 | 111758 | 116164 | 52704 | 27625 |
| next-l2 | 114371 | 126383 | 111439 | 116102 | 52664 | 27569 |
| bus-fabric | 114616 | 126069 | 111684 | 115788 | 52554 | 27347 |
| bus-return | 114286 | 126270 | 111354 | 115989 | 52412 | 27608 |
| bus-joined | 114155 | 126295 | 111223 | 116014 | 52279 | 27482 |

## Routing use

The first two percentages are the last global horizontal and vertical
use reported in the implementation log. The next four are **peak local**
directional values from the 1×1 congestion report. Level is the largest
effective congestion level reported across directions.

| Variant | H % | V % | N % | S % | E % | W % | Level |
|---|---:|---:|---:|---:|---:|---:|---:|
| base2 | 3.69 | 4.16 | 79.34 | 80.09 | 76.92 | 75.00 | 0 |
| bus-fabric | 3.77 | 4.02 | 80.28 | 77.25 | 75.96 | 76.92 | 0 |
| bus-joined | 3.81 | 3.99 | 78.87 | 78.20 | 81.73 | 80.77 | 0 |
| bus-return | 3.90 | 4.07 | 74.65 | 78.67 | 83.65 | 78.85 | 0 |
| cache | 3.78 | 4.02 | 80.75 | 80.09 | 86.54 | 80.77 | 0 |
| fanout | 3.92 | 4.13 | 82.63 | 84.36 | 86.54 | 83.65 | 0 |
| place | 3.90 | 4.13 | 85.45 | 76.78 | 85.58 | 81.73 | 0 |
| mmu-cache | 3.70 | 4.03 | 75.59 | 85.78 | 91.35 | 90.38 | 0 |
| mmu2 | 3.83 | 4.10 | 78.87 | 76.78 | 88.46 | 76.92 | 1 |
| next-head | 3.75 | 4.12 | 80.75 | 81.52 | 75.96 | 75.96 | 0 |
| next-l2 | 3.82 | 4.02 | 81.22 | 85.31 | 81.73 | 83.65 | 0 |
| next-quick | 3.84 | 4.21 | 77.46 | 82.94 | 81.73 | 80.77 | 0 |
| next-stack | 3.73 | 4.15 | 82.16 | 81.52 | 86.54 | 75.96 | 0 |

## Provenance

For each trial the first two IDs are Git trees of the RTL and FPGA
directories from the archived input. The remaining IDs are SHA-256
digests of the post-opt checkpoint, implementation Tcl, routed checkpoint,
timing summary and failed-endpoint table. The Tcl and DCP hashes identify
a run, without implying the same placement on a rerun.

### base2

```text
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     b2599af69863f939f1b1db6b5829d3647bdae4a53f693346c08bd27596185b69
timing    b2500c152c0ebf9d4368ce1ef7ef88ac4dacd308dd3fd97f3b9f3fd2030d97a6
failures  2b20acaeef95c2690e0f712d1bccc42771b1e69735b2975ad621684388fff2af
```

### mmu2

```text
rtl       ce757e0809c8ba8fc1128c97ebebb0bf5ca051b0
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  660538199d8d39479703214af439557f89845ecced622239083bd19fdff26ceb
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     6844200132933520cbc386830fd460ba1f327ef3e6025592e4cf7fba77805275
timing    34def73bdfdd9cfcc6430121f1cff0392a637de3d87567ca4436caadb187d05a
failures  c12d2080c44bab53dd81930aa06b9be6374861ca94ac904a53ef517691f8c875
```

### cache

```text
rtl       da4d9a8c9c38749d7c4df82db22caf20d5194b63
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  4411847f4851b2e9114deac153e8fa9bf6e46bd8a8e88ae1b605bf4328d7410f
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     aaad9a412fa8111dd7ced715652da30cd6e3e2208bea25f732726e4f8cc06a18
timing    021aa3414a203bd16cd0847c83b5060f0093618b4586bdf955abaf545f46fc36
failures  e8d254d205d6994cda4012ce0008d6dc880fca45aa07e97142a0e6a71f52f6d5
```

### mmu-cache

```text
rtl       797d268585dd2614963995f5ab04f1e705dbe109
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  3015c2a59f4a534cea03069f841708f5e5d8282ace0e26b69a89507055978bc6
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a
timing    54d2fc80533d9c9692d7fbed6510486e654af571d9eb53e333fca59fdadb247b
failures  5dee53d12c978d34d3958dffd5891f9e469295fa7959db3885a680601bd66184
```

### place

```text
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      e88bb599829a758af7bb51bf6d0a40436dddbdfa
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       98c86e897424a8db27b1d981c9e72b41537c5de83a6fd4fe5eff4453cdc0d954
route     914d810b72794d452eb8004f8a34fc8df8a5ed73085a6fa3fd3281166bd96c7c
timing    f1fe042f33ab23d0b0a2b4042d113dec1fac6bc32e33a7cd53226f0a413fc3d6
failures  ad095b06f8756081b9edb393cfedc84ada4bf2bee64f88cb24a0997e91839903
```

### fanout

```text
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      e88bb599829a758af7bb51bf6d0a40436dddbdfa
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       b84d1193e15516ce2febf88533a765ba52e1a263db594a286cf2371c150aeaeb
route     27be66e86d620f71644cb9d4361f1b6acb5d5b25dc7105c2c8e4b46206c65531
timing    0fc957a667686a409f71d3d1e1e9a83f580e0f896a196dffee8f3cca685dc0b8
failures  a9d2ee4e77cd4624aa59a6a4f0748e89bb2b2ca367566c0b1c2e3e53d26ba323
```

### next-head

```text
rtl       fee6dbaa96d975dbac486bc150b2fcc827057400
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  18fa772593c72640ca8a8c8ae76c64006210ce33bfc4601e94053bc8aae0f890
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     93df5b9dbd6210932173099b2526897c55ee2407ee7ab2421e45a181dec6a53f
timing    cedbf0d3cf993c620e0037d2e9c76fb8e8819726c1dbf4de96c3d0b737adb8c5
failures  1fa67418e71d840c2a100066e114fdb4ae6f3ba573f6b1d32006fd363b168b52
```

### next-quick

```text
rtl       06cae4eff2399b5a9d493d80f63753263f4a3b3f
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  d1414409118edbe48ff73490e10640b7274a9c7730c92bacc721c9a10d5bcb5b
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     bfc179950367e3a4b6fa50605bdc1b1c1f3865bb1c76d2fb0c1c657838090114
timing    52df20977050a6b3feda4645acc09ca12b90f0b9c1d11e1df75a84b686bc80c9
failures  35085bc463cda39d04026b6bcb115b79f355c4a5b03fae485ce5c1d91d488e65
```

### next-l2

```text
rtl       5d09d153fd653cb5317ba36a1b17b16763ea8301
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  60c5b09b59f68741b5c8a55b7f80501dc855e8b30e4e83a03b7d8e70d0813037
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     e5b9aa157919c312a19a09a25a6db66fd4d199776729f436711b3d1eaad58bdc
timing    9c93229422cf8d115bf3efce4ab38335833a77e646f3bd8665926d19fcc8a485
failures  00ec2d0ff382611b2809f18b6e93c7b5467d2b2f5beb5ec7708a1a5f390d3a7d
```

### next-stack

```text
rtl       261e942490ecfd14fb494418d21613a822cee8af
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  490f192cbd90535ecf581bbb7871f6a871222d43197925854ec34af69624ef35
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     ade71ba5e6e86a494d94d92d826e730991b679bb449395bf756062d66c8554a9
timing    8c36e0d88cf7f55f7f42751c965cab7b5d489fcd26c822cf5c9155392292c986
failures  8e7becbedd9836bf4a11cf6074717817c638805e236d9243f9d360c1a8d37e0e
```

### bus-fabric

```text
rtl       ba87434911a0a787c44e9bb92534e958eb79b80e
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  f26b5595aa09cf93f6caba8a65e8f790b304d42e4eaf012bf4607588a3ec0bed
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     0234216bcfa79de88aad6b1757f7231580c77e7d2897e7b455e60ce1d9cee8f5
timing    63cbf5f092243d0cd0aa7245936792959acc6770f4e8e62ff63ec5c0af6e6fd0
failures  bd910b720276a2b5deabba30cfe3f80a083e94cc5d8be3a9c6f16fca10829f53
```

### bus-return

```text
rtl       05c6b89d2ad264a9900486e77eee643d91997410
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  b1b88e5e73f47e44caf51654b2e7d41193581aa632d41659a10fb68822922158
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     53ca6f3a4fc99419091cb0f1fd600308dba04e2fa9e33a8846e53291f81c7d2d
timing    e2d59fd935b00043c2d082385b6806cf00e470dbd69d2b1b7c73b46d164ac510
failures  0eb23816be20762efe697509682e1e79302f230c9ec7e2b45253b4250fcabed3
```

### bus-joined

```text
rtl       b998f8884e912426a912cbfdbb59e7369414c503
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  3041701f83d0a891b22cdf122b2057a62714fc3a2a0f784c4a4ccef114cc9920
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     0c573fa74bf553b2aadf374a48ee2fcfd7d46920dfa632f6822837c8b3fa359d
timing    e69766ecad7d240c910904b18b180a03ee7563f837486fbb6ad17d97299bc96e
failures  8597c07af4315674f62418a2687e836d5b1165a7710c822f23935fc57351f0e5
```
