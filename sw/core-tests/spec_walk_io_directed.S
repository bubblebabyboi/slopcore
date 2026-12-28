// Page walks for fetch on a wrong path never read an I/O device (#345).
// The last table for the 2 MiB behind VA 0x400000 is core_tb's test device,
// which counts how often it is read. A fetch from there would be harmless, but
// the walk before it reads the device. The code under test runs in S-mode at
// VA 0x3FF000 (Sv39), the last page before that. As in spec_fetch_io_directed.S
// each case sends the wrong path there while divisions keep the instruction that
// decides the path waiting, eight times:
//  1: a never-taken branch whose counter an aliasing branch (same pc[6:1])
//     has trained to "taken".
//  2: a jump behind a taken branch guessed not taken.
//  3: a jump behind an ecall.
//  4: a return with a changed ra: the return stack still names the next page.
//  5: a taken branch guessed not taken as the last instruction of the page: the
//     wrong path falls through.
//  6: the same with an indirect jump, before the core has learned where it goes.
//  7: the same with a load that page-faults.
//  8: an indirect jump that the core has learned while the table was still an
//     ordinary one. Then it is the device or, every other time, there is none.
//  9: as 4, but the right path goes on in a page that has to be walked for,
//     too: when nothing older is left, the walker may still be on its way for
//     the wrong one. 64 rounds, in each of which the return is one instruction
//     later.
// Each case reads the counter as data: only the reads of the cases before it may
// have been counted.
// 10: at the end the program really goes there. Now the walk has to read the
//     device, once. It gets the count, which is even: no valid entry, a page fault.
// Exit store: 0 = pass, else the case, + 0x100 if the device was read.
    .option norvc
    .text
    .globl _start
.equ EXIT,   0x10000000
.equ DEV,    0x20000000
.equ PGROOT, 0x100000
.equ PGL1,   0x101000
.equ PGL0,   0x102000            // of the code
.equ PGL0D,  0x103000            // an ordinary table for the pages of VA_D
.equ VA_B,   0x3FE000
.equ VA_C,   0x3FF000
.equ VA_D,   0x400000
.equ VA_NONE,0x600000

.macro SLOW                      // x5 = 0, long after the walk is at the last table
    li t0, -1
    .rept 4
    divu t0, t0, s1
    .endr
    and t0, t0, x0
.endm
// Map VA_C to \page, then run it: enters at \page + \entry with s2 rounds; the
// page code jumps to s3 when it is done.
.macro RUNPAGE page, entry, n, rounds=8
    li s10, \n
    la t1, \page
    srli t1, t1, 2
    ori t1, t1, 0xCF
    li t2, PGL0 + 511 * 8
    sd t1, 0(t2)
    sfence.vma
    fence.i
    li s2, \rounds
    la s3, 9f
    la t1, \entry
    la t2, \page
    sub t1, t1, t2
    li t2, VA_C
    add t1, t1, t2
    jr t1
    .balign 4
9:  li t1, DEV
    ld a0, 0(t1)
    bne a0, s0, read_early
    addi s0, s0, 1               // this one
.endm

_start:
    la t1, unexpected
    csrw mtvec, t1
    la t1, handler
    csrw stvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t1, PGROOT
    li t2, PGROOT + 0x4000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    li t2, PGROOT
    li t1, (PGL1 >> 2) | 1
    sd t1, 0(t2)
    li t2, PGL1
    li t1, 0xEF                  // VA 0..2M identity RWX G A D
    sd t1, 0(t2)
    li t1, (PGL0 >> 2) | 1
    sd t1, 8(t2)                 // VA 2M..4M: the code
    li t1, (DEV >> 2) | 1
    sd t1, 16(t2)                // VA 4M..6M: this table is the device
    li t1, (EXIT >> 2) | 0xE7
    li t3, PGL1 + 128 * 8
    sd t1, 0(t3)
    li t1, (DEV >> 2) | 0xE7     // the device as data: RW A D
    li t3, PGL1 + 256 * 8
    sd t1, 0(t3)
    la t1, pg9b
    srli t1, t1, 2
    ori t1, t1, 0xCF
    li t2, PGL0 + 510 * 8        // VA_B
    sd t1, 0(t2)
    la t1, pg8t
    srli t1, t1, 2
    ori t1, t1, 0xCF
    li t2, PGL0D                 // VA_D by way of the ordinary table
    sd t1, 0(t2)
    li t1, (1 << 9) | (1 << 12) | (1 << 13)
    csrw medeleg, t1
    li t1, (8 << 60) | (PGROOT >> 12)
    csrw satp, t1
    sfence.vma
    la t1, s_main
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

s_main:
    li s1, 3
    li s0, 0
    RUNPAGE pg1, pg1, 1
    RUNPAGE pg2, pg2, 2
    RUNPAGE pg3, pg3, 3
    RUNPAGE pg4, pg4e, 4
    RUNPAGE pg5, pg5e, 5
    RUNPAGE pg6, pg6e, 6
    RUNPAGE pg7, pg7e, 7
    li s5, PGL1 + 16             // where the table of VA_D is
    li s8, (PGL0D >> 2) | 1      // an ordinary one
    li s9, (DEV >> 2) | 1        // the device
    mv s11, s9
    li s6, 4
    RUNPAGE pg8, pg8, 8
    sd s11, 0(s5)
    RUNPAGE pg9, pg9, 9, 64

    li s10, 10
    andi t1, s0, 1               // an even count, or one more read
    beqz t1, 1f
    li t1, DEV
    ld a0, 0(t1)
    addi s0, s0, 1
1:  sfence.vma
    la s4, back
    li t1, VA_D
    jr t1
back:
    li t1, DEV
    ld a0, 0(t1)
    addi s0, s0, 1               // by the walk
    bne a0, s0, read_early
    li a0, 0
exit:
    li t1, EXIT
    sd a0, 0(t1)
2:  j 2b
read_early:
    addi a0, s10, 0x100
    j exit

// ecall (case 3), a page fault of the load (case 7) and of the fetch from VA_D
// (case 10) resume at s4; anything else ends the test with the number of the case.
    .balign 4
handler:
    csrr t1, scause
    li t2, 9
    beq t1, t2, 1f
    li t2, 13
    beq t1, t2, 1f
    li t2, 12
    bne t1, t2, unexpected
    li t2, 10
    bne s10, t2, unexpected
    csrr t1, stval
    li t2, VA_D
    beq t1, t2, 1f
unexpected:
    li t1, EXIT
    sd s10, 0(t1)
2:  j 2b
1:  csrw sepc, s4
    sret

    .balign 4096
pg1:
1:  li t1, 3                     // train the counter to "taken"
2:  addi t1, t1, -1
    .balign 128
    bgez t1, 2b                  // pc[6:1] = 0
    SLOW
    .balign 128
    bnez t0, pg1 + 4096          // pc[6:1] = 0, never taken
    addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg2:
1:  li t1, 3                     // train the counter to "not taken"
2:  addi t1, t1, -1
    .balign 128
    bltz t1, 3f                  // pc[6:1] = 0
    j 2b
3:  SLOW
    .balign 128
    beqz t0, 4f                  // pc[6:1] = 0, always taken
    j pg2 + 4096
4:  addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg3:
    lla s4, 2f
1:  SLOW
    ecall
    j pg3 + 4096
2:  addi s2, s2, -1
    bnez s2, 1b
    jr s3

    .balign 4096
pg4:
f4: lla ra, 1f
    SLOW
    add ra, ra, t0
    ret                          // the return stack says pg4 + 4096
1:  addi s2, s2, -1
    bnez s2, pg4e
    jr s3
    .org pg4 + 4096 - 4
pg4e:
    jal ra, f4

    .balign 4096
pg5:
    addi s2, s2, -1
    bnez s2, pg5e
    jr s3
    .org pg5 + 4096 - 128 - 16
pg5e:
    li t1, 3
3:  addi t1, t1, -1
    nop
    .org pg5 + 4096 - 128 - 4
    bltz x0, pg5                 // pc[6:1] = 62, never taken
    bgtz t1, 3b
    j 5f
    .org pg5 + 4096 - 28
5:  SLOW
    beqz t0, pg5                 // pc[6:1] = 62, always taken

    .balign 4096
pg6:
    addi s2, s2, -1
    bnez s2, pg6e
    jr s3
    .org pg6 + 4096 - 40
pg6e:
    lla t1, pg6
    SLOW
    add t1, t1, t0
    jr t1

    .balign 4096
pg7:
    addi s2, s2, -1
    bnez s2, pg7e
    jr s3
    .org pg7 + 4096 - 40
pg7e:
    lla s4, pg7
    li t2, VA_NONE
    SLOW
    ld t0, 0(t2)

// The way to the jump is the same with and without the device, or the core
// would guess nothing.
    .balign 4096
pg8:
    snez t2, s6                  // s6 = 4 to 1: learn, 0: the table is gone
    neg t2, t2
    lla s7, 1f
    li t1, VA_D
    xor t1, t1, s7
    and t1, t1, t2
    xor t1, t1, s7               // jump to VA_D or 1f
    xor t3, s8, s9
    and t3, t3, t2
    xor t3, t3, s9               // the table of VA_D: s8 or s9
    sd t3, 0(s5)
    sfence.vma
    nop
    nop
    SLOW
    add t1, t1, t0
    jr t1
1:  addi s6, s6, -1
    bgez s6, pg8
    li s6, 4
    xor s9, s9, s11              // next time without a table, or with
    addi s2, s2, -1
    bnez s2, pg8
    jr s3

    .balign 4096
pg8t:
    jr s7

// The page of the right path is forgotten in each round. s2 = 64 to 1 says how
// many of the instructions between the divisions and the return are left out.
    .balign 4096
pg9:
    sfence.vma
    lla t1, 1f
    sh2add t1, s2, t1
    li t3, VA_B
    j pg9 + 4096 - 4
f9: SLOW
    jr t1
1:  .rept 65
    add t0, t0, x0
    .endr
    add ra, t3, t0
    ret                          // the return stack says pg9 + 4096
    .org pg9 + 4096 - 4
    jal ra, f9

    .balign 4096
pg9b:
    addi s2, s2, -1
    beqz s2, 1f
    li t1, VA_C
    jr t1
1:  jr s3
