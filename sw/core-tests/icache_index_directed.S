// The instruction cache finds a line by its physical address (slop_icache). A way
// is 8 KiB, larger than a page, so bit 12 of that address comes out of the page table.
// PA_EVEN and PA_ODD differ in this bit only and hold other code at the same place.
//   1 two pages whose virtual addresses agree in bit 12, but not their physical ones
//   2 one page at two virtual addresses that differ in bit 12
//   3 new code written through one address, FENCE.I: both run it
//   4 the same virtual address leads to the other page, SFENCE.VMA
//   5 the same with a write to satp: another table, another ASID, no SFENCE.VMA
// S-mode body; ecall to M reports (a7 = 0 pass, else t0 fails).
    .option norvc
    .text
    .globl _start

.equ PGROOT,  0x100000
.equ PGL1,    0x101000
.equ PGL0,    0x102000
.equ PGROOT2, 0x103000
.equ PGL1_2,  0x104000
.equ PGL0_2,  0x105000
.equ PA_EVEN, 0x180000
.equ PA_ODD,  0x181000
.equ VA_1,    0x200000          // to PA_EVEN
.equ VA_2,    0x202000          // to PA_ODD
.equ VA_3,    0x201000          // to PA_EVEN
.equ LEAF,    0xCF              // V R W X A D, for S-mode

.macro PTEW tbl, idx, pa, flags
    li t1, ((\pa) >> 2) | \flags
    li t2, \tbl + \idx * 8
    sd t1, 0(t2)
.endm
// In each of four lines of the page at \at: addi a0, x0, \v + line; ret
.macro CODE at, v
    li t1, \at
    li t2, 0x00000513 | (\v << 20)
    li t3, 0x00008067
    li t4, 1 << 20
    li t5, 4
9:  sw t2, 0(t1)
    sw t3, 4(t1)
    add t2, t2, t4
    addi t1, t1, 0x140
    addi t5, t5, -1
    bnez t5, 9b
.endm
// All four lines at \at say \v + line.
.macro RUNS at, v
    li s2, \at
    li s3, \v
    call run_lines
.endm

_start:
    la t1, handler_m
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li t1, PGROOT
    li t2, PGL0_2 + 0x1000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    PTEW PGROOT, 0, PGL1, 0x01
    PTEW PGL1, 0, 0, LEAF             // 2 MiB, identity
    PTEW PGL1, 1, PGL0, 0x01
    PTEW PGL0, 0, PA_EVEN, LEAF
    PTEW PGL0, 1, PA_EVEN, LEAF
    PTEW PGL0, 2, PA_ODD, LEAF
    PTEW PGROOT2, 0, PGL1_2, 0x01
    PTEW PGL1_2, 0, 0, LEAF
    PTEW PGL1_2, 1, PGL0_2, 0x01
    PTEW PGL0_2, 0, PA_ODD, LEAF
    PTEW PGL0_2, 1, PA_ODD, LEAF
    PTEW PGL0_2, 2, PA_EVEN, LEAF
    CODE PA_EVEN, 0x100
    CODE PA_ODD, 0x200
    fence.i
    li s0, (8 << 60) | (1 << 44) | (PGROOT >> 12)
    li s1, (8 << 60) | (2 << 44) | (PGROOT2 >> 12)
    csrw satp, s0
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

s_main:
    li t0, 1
    RUNS VA_1, 0x100
    RUNS VA_2, 0x200
    RUNS VA_1, 0x100

    li t0, 2
    RUNS VA_3, 0x100
    RUNS VA_2, 0x200

    li t0, 3
    CODE VA_3, 0x300
    fence.i
    RUNS VA_1, 0x300
    RUNS VA_3, 0x300
    RUNS VA_2, 0x200
    CODE PA_EVEN, 0x400               // and at a third address
    fence.i
    RUNS VA_3, 0x400
    RUNS VA_1, 0x400
    RUNS PA_EVEN, 0x400

    li t0, 4
    PTEW PGL0, 0, PA_ODD, LEAF
    sfence.vma
    RUNS VA_1, 0x200
    PTEW PGL0, 0, PA_EVEN, LEAF
    li t1, VA_1
    sfence.vma t1
    RUNS VA_1, 0x400

    li t0, 5
    csrw satp, s1
    RUNS VA_1, 0x200
    RUNS VA_2, 0x400
    RUNS VA_3, 0x200
    csrw satp, s0
    RUNS VA_1, 0x400
    RUNS VA_2, 0x200
    RUNS VA_3, 0x400

    li a7, 0
    ecall
fail_s:
    li a7, 1
    ecall

run_lines:
    mv s5, ra
    li s4, 4
1:  jalr ra, 0(s2)
    bne a0, s3, fail_s
    addi s2, s2, 0x140
    addi s3, s3, 1
    addi s4, s4, -1
    bnez s4, 1b
    jr s5

handler_m:
    csrr t1, mcause
    li t2, 9                          // ecall from S
    bne t1, t2, fail
    bnez a7, fail
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b
