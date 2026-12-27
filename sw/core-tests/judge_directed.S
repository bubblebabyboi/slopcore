// The PTE of a code page is taken away without SFENCE.VMA, and the 32 entries of the
// TLB are filled up, while fetch asks for that page. Legal: the old page or a page fault.
    .option norvc
    .text
    .globl _start
.equ ROOT, 0x100000
.equ L1,   0x101000
.equ L0A,  0x102000
.equ L0B,  0x103000
.equ IDX,  64
.equ VA_P, 0x200000 + IDX * 0x1000
.equ PA_P, 0x180000
.equ DATA, 0x190000
.equ EXIT, 0x10000000
_start:
    la t1, handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li t1, ROOT
    li t2, ROOT + 0x4000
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
    li t1, (L0B >> 2) | 1
    addi t2, t2, 16
    li t3, 64
1:  sd t1, 0(t2)
    addi t2, t2, 8
    addi t3, t3, -1
    bnez t3, 1b
    li t1, (DATA >> 2) | 0xC7
    li t2, L0B + IDX * 8
    sd t1, 0(t2)
    la t1, stub
    li t2, PA_P
    ld t3, 0(t1)
    sd t3, 0(t2)
    fence.i
    li t1, (8 << 60) | (ROOT >> 12)
    csrw satp, t1
    sfence.vma
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11
    csrs mstatus, t1
    li t1, 1 << 7               // timer interrupt
    csrw mie, t1
    la t1, s_main
    csrw mepc, t1
    li s8, 0                    // the old page ran
    li s9, 0                    // page faults
    li s10, 300                 // trials
    li s11, 0xACE1              // random
    mret

s_main:
    li s4, L0A + IDX * 8
    li s5, (PA_P >> 2) | 0xCF
    li s6, 0x200000
    la s3, back
trial:
    andi t1, s11, 1
    srli s11, s11, 1
    neg t1, t1
    li t2, 0xB400
    and t1, t1, t2
    xor s11, s11, t1
    andi s0, s11, 3
    addi s0, s0, 28             // pages in front
    srli s1, s11, 4
    andi s1, s1, 31
    addi s1, s1, 1              // delay
    sd s5, 0(s4)
    sfence.vma
    li t3, 60 * 0x200000 + IDX * 0x1000   // three others in front
    ld t2, 0(t3)
    add t3, t3, s6
    ld t2, 0(t3)
    add t3, t3, s6
    ld t2, 0(t3)
    li t3, VA_P
    ld t2, 0(t3)
    sd x0, 0(s4)                // no SFENCE.VMA
    li a1, 0x400000 + IDX * 0x1000
    mv a3, s0
1:  ld a4, 0(a1)
    add a1, a1, s6
    addi a3, a3, -1
    bnez a3, 1b
    mv a3, s1
    csrr t1, sscratch
    .balign 8
    ld a4, 0(a1)
2:  addi a3, a3, -1
    bnez a3, 2b
    jr t3
    .balign 8
back:
    addi s10, s10, -1
    bnez s10, trial
    ecall

    .balign 8
stub:
    jr s3
    nop

    .balign 4
handler:
    csrr a5, mcause
    bgez a5, 3f                 // an interrupt: once
    csrw mie, x0
    mret
3:
    li a6, 12
    bne a5, a6, 1f
    csrr a5, mtval
    li a6, VA_P
    li a7, 2
    bne a5, a6, fail
    csrr a5, mepc
    li a7, 3
    bne a5, a6, fail
    addi s9, s9, 1
    csrw mepc, s3
    mret
1:  li a6, 9
    li a7, 4
    bne a5, a6, fail
    li a5, EXIT
    sd x0, 0(a5)
1:  j 1b
fail:
    li a5, EXIT
    sd a7, 0(a5)
1:  j 1b
