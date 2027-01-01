// Sv39 data-cache indexing (#557). Four physical pages differ only in
// PA[13:12]. Map each one at all four values of VA[13:12]. All test words
// use the same offset, so dropping either translated bit breaks isolation.
// This must also pass on the smaller cache and with caches disabled.
    .option norvc
    .text
    .globl _start

.equ ROOT, 0x100000
.equ L1,   0x101000
.equ L0,   0x102000
.equ PA,   0x180000
.equ VA,   0x200000
.equ OFF,  0x178               // last word in a line
.equ RW,   0xc7                // V R W A D

_start:
    li t0, 1
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1

    li t1, ROOT
    li t2, L0 + 4096
1:  sd zero, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    li t1, ROOT
    li t2, (L1 >> 2) | 1
    sd t2, 0(t1)
    li t1, L1
    li t2, RW | 8              // identity-map low 2 MiB, including code and PTEs
    sd t2, 0(t1)
    li t2, (L0 >> 2) | 1
    sd t2, 8(t1)

    li s8, 4096
    li s9, 16384
    li s10, PA + OFF + 16384
    li s11, 0x1122334455667700
    li s0, PA + OFF
    li t1, L0
    li t2, (PA >> 2) | RW
    mv s4, s11
1:  sd t2, 0(t1)
    sd t2, 8(t1)
    sd t2, 16(t1)
    sd t2, 24(t1)
    sd s4, 0(s0)
    not t3, s4
    sd t3, -56(s0)             // guard word in the same cache line
    addi s4, s4, 1
    addi t1, t1, 32
    addi t2, t2, 1024
    add s0, s0, s8
    bltu s0, s10, 1b

    li t1, (8 << 60) | (ROOT >> 12)
    csrw satp, t1
    sfence.vma
    la t1, supervisor
    csrw mepc, t1
    li t1, 1 << 11
    csrs mstatus, t1
    mret

supervisor:
    li s0, PA + OFF
    li s1, VA + OFF
    mv s4, s11
next_page:
    // Warm all four aliases. Also form the address from the previous
    // virtual page so a carry from the load offset changes its page.
    li t0, 2
    mv t1, s1
    li t2, 4
1:  addi t3, t1, -1024
    ld t4, 1024(t3)
    bne t4, s4, fail
    add t1, t1, s8
    addi t2, t2, -1
    bnez t2, 1b

    li t0, 3
    add s2, s1, s8
    add s3, s2, s8
    add s5, s3, s8
    addi t1, s4, 4
    sd t1, 0(s1)
    ld t2, 0(s2)
    bne t2, t1, fail
    li t3, 2
    amoadd.d.aqrl t2, t3, (s3)
    bne t2, t1, fail
    addi t1, t1, 2
    lr.d t2, (s5)
    addi t3, t2, 2
    sc.d t4, t3, (s5)
    bnez t4, fail
    bne t2, t1, fail
    ld t5, 0(s0)
    bne t5, t3, fail
    addi s4, s4, 1
    add s1, s1, s9
    add s0, s0, s8
    bltu s0, s10, next_page

    // Remap one hot alias from physical page 0 to 3. Leave the other
    // aliases intact. An atomic through the remap must only affect page 3.
    li t0, 4
    li s1, VA + OFF
    li s2, VA + OFF + 3 * 4096
    li s3, L0 + 24
    ld t1, 0(s2)
    addi t2, s11, 8
    bne t1, t2, fail
    li t3, ((PA + 3 * 4096) >> 2) | RW
    sd t3, 0(s3)
    sfence.vma s2, zero
    ld t1, 0(s2)
    addi t3, t2, 3
    bne t1, t3, fail
    li t4, 16
    amoadd.d.aqrl t1, t4, (s2)
    bne t1, t3, fail
    ld t1, 0(s1)
    bne t1, t2, fail
    li t3, (PA >> 2) | RW
    sd t3, 0(s3)
    sfence.vma s2, zero
    ld t1, 0(s2)
    bne t1, t2, fail

    // 24 competitors per bank, 16 KiB apart. A write-back must include
    // both physical bank bits. Check the conflict lines themselves too.
    li t0, 5
    li t1, PA + OFF + 25 * 16384
    mv t2, s10
1:  sd t2, 0(t2)
    add t2, t2, s8
    bltu t2, t1, 1b
    fence rw, rw
    mv t2, s10
2:  ld t3, 0(t2)
    bne t3, t2, fail
    add t2, t2, s8
    bltu t2, t1, 2b

    li t0, 6
    li s1, VA + OFF
    mv s4, s11
    li t1, 4
1:  addi t2, s4, 8
    addi t1, t1, -1
    bnez t1, 2f
    addi t2, t2, 16            // remapped atomic on page 3
2:  not t3, s4
    li t4, 4
3:  ld t5, 0(s1)
    ld t6, -56(s1)
    bne t5, t2, fail
    bne t6, t3, fail
    add s1, s1, s8
    addi t4, t4, -1
    bnez t4, 3b
    addi s4, s4, 1
    bnez t1, 1b

    li a7, 0
    ecall
fail:
    li a7, 1
    ecall

handler:
    csrr t1, mcause
    li t2, 9                   // ecall from S
    bne t1, t2, 1f
    bnez a7, 1f
    li t0, 0
1:  li t1, 0x10000000
    sd t0, 0(t1)
2:  j 2b
