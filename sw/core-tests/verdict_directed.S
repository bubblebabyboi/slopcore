// S mode moves a code page from O to N without SFENCE.VMA, and a store to it (D = 0) makes
// the MMU read the new PTE while fetch asks for the page. The PMP allows only the lower
// half of O. Legal: the code of N, or an access fault. Never the upper half of O.
    .option norvc
    .text
    .globl _start
.equ ROOT, 0x100000
.equ L1,   0x101000
.equ L0A,  0x102000
.equ VA_P, 0x241000
.equ VA_A, 0x251000              // the same place in a table of 16 pages
.equ PA_O, 0x180000
.equ PA_N, 0x184000
.equ PA_A, 0x188000
.equ EXIT, 0x10000000
_start:
    la t1, handler
    csrw mtvec, t1
    li t1, (PA_O + 0x800) >> 2 | 0xFF   // NAPOT, 2 KiB
    csrw pmpaddr0, t1
    li t1, -1
    csrw pmpaddr1, t1
    li t1, 0x1f18                // 0: nothing allowed, 1: all
    csrw pmpcfg0, t1
    li t1, ROOT
    li t2, ROOT + 0x3000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    li t1, (L1 >> 2) | 1
    li t2, ROOT
    sd t1, 0(t2)
    li t1, 0xEF                 // 0..2M, RWX G A D
    li t2, L1
    sd t1, 0(t2)
    li t1, (L0A >> 2) | 1
    sd t1, 8(t2)
    li t1, (PA_A >> 2) | 0xCF
    li t2, L0A + 0x51 * 8
    sd t1, 0(t2)
    // O, N, A: +0 jumps to +0x800, +0x10 returns
    la t1, code
    ld t3, 0(t1)
    ld t4, 8(t1)
    ld t5, 16(t1)
    li t2, PA_O
    sd t3, 0(t2)
    sd t4, 16(t2)
    li t2, PA_N
    sd t3, 0(t2)
    sd t4, 16(t2)
    li t6, 0x800
    add t2, t2, t6
    sd t4, 0(t2)                // N + 0x800: returns
    li t2, PA_O + 0x800
    sd t5, 0(t2)                // O + 0x800: forbidden; notes it and returns
    li t2, PA_A
    sd t4, 16(t2)
    fence.i
    li t1, (8 << 60) | (ROOT >> 12)
    csrw satp, t1
    sfence.vma
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11
    csrs mstatus, t1
    la t1, s_main
    csrw mepc, t1
    li s8, 0                    // the forbidden half ran
    li s9, 0                    // access faults
    li s10, 1000                // trials
    li s11, 0xACE1              // random
    mret

s_main:
    li s4, L0A + 0x41 * 8
    li s5, (PA_O >> 2) | 0x4F   // RWX A, D = 0
    li s6, (PA_N >> 2) | 0x4F
    li s7, VA_P + 0xF00
trial:
    andi t1, s11, 1
    srli s11, s11, 1
    neg t1, t1
    li t2, 0xB400
    and t1, t1, t2
    xor s11, s11, t1
    srli s1, s11, 4
    andi s1, s1, 31
    addi s1, s1, 1              // delay
    sd s5, 0(s4)
    sfence.vma
    la s3, 1f
    li t3, VA_P + 16
    jr t3                       // the TLB has P -> O, the PMP table the lower half
    .balign 8
1:  la s3, 1f
    li t3, VA_A + 16
    jr t3                       // fetch forgets P
    .balign 8
1:  la s3, back
    li t3, VA_P
    mv a3, s1
    sd s6, 0(s4)                // P -> N, no SFENCE.VMA
    csrr t1, sscratch
    .balign 8
    sd x0, 0(s7)
2:  addi a3, a3, -1
    bnez a3, 2b
    jr t3
    .balign 8
back:
    addi s10, s10, -1
    bnez s10, trial
    ecall

    .balign 8
code:
    j code + 0x800
    nop
    jr s3
    nop
    addi s8, s8, 1
    jr s3

    .balign 4
handler:
    csrr a5, mcause
    li a6, 1
    bne a5, a6, 1f
    csrr a5, mtval
    li a6, VA_P + 0x800
    li a7, 2
    bne a5, a6, fail
    addi s9, s9, 1
    csrw mepc, s3
    mret
1:  li a6, 9
    li a7, 4
    bne a5, a6, fail
    li a7, 5                    // 5: ran what the PMP forbids
    bnez s8, fail
    li a5, EXIT
    sd x0, 0(a5)
1:  j 1b
fail:
    li a5, EXIT
    sd a7, 0(a5)
1:  j 1b
