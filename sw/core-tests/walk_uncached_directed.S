// All page tables lie in uncached memory (#345). Fetch may then not walk on a guess:
// the walk waits until nothing older is left. The program must get through all the same,
// and find the A and D bits in the tables that it has to find. In S-mode (Sv39):
//  1: 40 pages of code, more than the TLB has entries, whose A bit the walker has to set.
//     Three times, with SFENCE.VMA in between, and the last time from PTEs without A.
//  2: 64 times a branch that waits for divisions goes to one of two pages, both not in the
//     TLB. Half of the guesses are wrong. Loads and stores need walks at the same time.
//  3: an instruction of 32 bits lies in two pages: the walk for its second half waits
//     while its first half is there.
//  4: loads and stores in 40 pages without A and D. A page that was only read has no D.
//  5: a page of code and one of data that are not there: the handler maps them.
//  6: the last table lies where the PMP allows nothing: access faults.
// Exit store: 0 = pass, else the number of the part, + 0x100 for a wrong trap.
    .option norvc
    .text
    .globl _start
.equ EXIT,   0x10000000
.equ PT,     0x30000000          // uncached, and no device
.equ PT_L1,  PT + 0x1000
.equ PT_C,   PT + 0x2000         // pages of code
.equ PT_D,   PT + 0x3000         // pages of data
.equ PT_NO,  PT + 0x4000         // denied by the PMP
.equ VA_C,   0x400000
.equ VA_D,   0x600000
.equ VA_NO,  0x800000
.equ DATA,   0x100000            // the pages of data, cached
.equ PAGES,  40
.equ CROSS,  44                  // pages of code: an instruction in this one and the next,
.equ LATER,  46                  // and one that is mapped late

.equ PTE_X,  0x0B                // V R X
.equ PTE_RW, 0x07                // V R W
.equ PTE_A,  0x40
.equ PTE_D,  0x80

.macro SLOW rd                   // 0, late
    li \rd, -1
    .rept 3
    divu \rd, \rd, s1
    .endr
    and \rd, \rd, x0
.endm
.macro FAIL_IF_NOT_EQUAL a, b
    bne \a, \b, fail
.endm
// The flags \flags of all code pages 0 to PAGES - 1. Uses t0 to t4.
.macro MAP_CODE flags
    li t0, 0
    li t1, PT_C
    li t2, PAGES
    lla t3, code0
8:  andi t4, t0, 3               // four pages, again and again
    slli t4, t4, 12
    add t4, t4, t3
    srli t4, t4, 2
    ori t4, t4, \flags
    sd t4, 0(t1)
    addi t1, t1, 8
    addi t0, t0, 1
    bne t0, t2, 8b
.endm

_start:
    lla t1, m_handler
    csrw mtvec, t1
    lla t1, s_handler
    csrw stvec, t1
    li t1, (PT_NO >> 2) | 0x1ff  // 4 KiB NAPOT, no rights
    csrw pmpaddr0, t1
    li t1, 0x18
    csrw pmpcfg0, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1

    li t1, PT
    li t2, (PT_L1 >> 2) | 1
    sd t2, 0(t1)
    li t1, PT_L1
    li t2, 0xEF                  // VA 0..2M: this program, RWX G A D
    sd t2, 0(t1)
    li t2, (PT_C >> 2) | 1
    sd t2, 16(t1)
    li t2, (PT_D >> 2) | 1
    sd t2, 24(t1)
    li t2, (PT_NO >> 2) | 1
    sd t2, 32(t1)
    li t2, (EXIT >> 2) | 0xE7
    sd t2, 8 * 128(t1)
    li t2, (PT >> 2) | 0xE7      // the tables as data
    li t1, PT_L1 + 8 * 384
    sd t2, 0(t1)
    MAP_CODE PTE_X
    li t1, PT_C
    lla t2, cross
    srli t2, t2, 2
    ori t2, t2, PTE_X
    sd t2, 8 * CROSS(t1)
    addi t2, t2, 0x400           // the next page
    sd t2, 8 * (CROSS + 1)(t1)
    li t0, PAGES
    li t1, PT_D
    li t2, (DATA >> 2) | PTE_RW
1:  sd t2, 0(t1)
    addi t1, t1, 8
    addi t2, t2, 0x400
    addi t0, t0, -1
    bnez t0, 1b

    li t1, (1 << 12) | (1 << 13)  // access faults go to M mode
    csrw medeleg, t1
    li t1, (8 << 60) | (PT >> 12)
    csrw satp, t1
    sfence.vma
    lla t1, s_main
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

s_main:
    li s1, 3
    li s11, 0                    // no trap is expected

// 1: page i of the code adds (i mod 4) + 1 to a1
    li s10, 1
    li s2, 3
round1:
    li a1, 0
    li s3, VA_C
    li s4, PAGES
1:  jalr s3
    li t0, 0x1000
    add s3, s3, t0
    addi s4, s4, -1
    bnez s4, 1b
    li t0, PAGES / 4 * 10
    FAIL_IF_NOT_EQUAL a1, t0
    li t0, PAGES                 // all of them were used: A
    li t1, PT_C
1:  ld t2, 0(t1)
    andi t2, t2, 0xFF
    li t3, PTE_X | PTE_A
    FAIL_IF_NOT_EQUAL t2, t3
    addi t1, t1, 8
    addi t0, t0, -1
    bnez t0, 1b
    addi s2, s2, -1
    beqz s2, part2
    li t0, 1
    bne s2, t0, 1f
    MAP_CODE PTE_X
1:  sfence.vma
    j round1

part2:
    li s10, 2
    li s2, 64
    li s5, 0x1234567             // a random number
    li a1, 0
    li s6, 0                     // what a1 should be
    li s7, VA_D
round2:
    sfence.vma
    slli t0, s5, 13              // xorshift64
    xor s5, s5, t0
    srli t0, s5, 7
    xor s5, s5, t0
    slli t0, s5, 17
    xor s5, s5, t0
    srli t1, s5, 8               // pages 0 to 31 and 4 to 35
    andi t1, t1, 31
    addi t2, t1, 4
    andi t3, s5, 1               // which one?
    andi t4, t1, 3
    addi t4, t4, 1
    add s6, s6, t4
    slli t1, t1, 12
    slli t2, t2, 12
    li t5, VA_C
    add s3, t5, t1
    add s4, t5, t2
    andi t6, s2, 31              // a load and a store in other pages
    slli t6, t6, 12
    add t6, t6, s7
    lla ra, 3f
    SLOW t0
    add t3, t3, t0
    bnez t3, 2f
    sd s2, 16(t6)
    jr s3
2:  ld t5, 16(t6)
    jr s4
3:  addi s2, s2, -1
    bnez s2, round2
    FAIL_IF_NOT_EQUAL a1, s6

    li s10, 3
    li s2, 8
    li a1, 0
    li s3, VA_C + (CROSS << 12) + 4096 - 16
1:  sfence.vma
    jalr s3
    addi s2, s2, -1
    bnez s2, 1b
    li t0, 8 * 16
    FAIL_IF_NOT_EQUAL a1, t0

// 4: the pages have been used in part 2. Without A and D again
    li s10, 4
    li t0, PAGES
    li t1, PT_D
    li t2, (DATA >> 2) | PTE_RW
1:  sd t2, 0(t1)
    addi t1, t1, 8
    addi t2, t2, 0x400
    addi t0, t0, -1
    bnez t0, 1b
    sfence.vma
    li t0, 0
    li t1, VA_D
    li t3, 0x1000
    li t4, PAGES
1:  andi t2, t0, 1               // a store in every other one,
    beqz t2, 2f
    sd t1, 0(t1)
2:  add t1, t1, t3
    addi t0, t0, 1
    bne t0, t4, 1b
    li t0, 0
    li t1, VA_D
1:  ld t5, 0(t1)                 // and a load in all of them
    andi t2, t0, 1
    beqz t2, 2f
    FAIL_IF_NOT_EQUAL t5, t1
2:  add t1, t1, t3
    addi t0, t0, 1
    bne t0, t4, 1b
    li t0, 0
    li t1, PT_D
1:  ld t2, 0(t1)
    andi t2, t2, 0xFF
    andi t5, t0, 1
    slli t5, t5, 7               // D
    ori t5, t5, PTE_RW | PTE_A
    FAIL_IF_NOT_EQUAL t2, t5
    addi t1, t1, 8
    addi t0, t0, 1
    bne t0, t4, 1b

    li s10, 5
    li a1, 0
    li s11, 12                   // a page fault of a fetch
    li s8, PT_C + 8 * LATER
    lla s9, code2
    srli s9, s9, 2
    ori s9, s9, PTE_X
    li s3, VA_C + (LATER << 12)
    jalr s3
    li t0, 3
    FAIL_IF_NOT_EQUAL a1, t0
    li s11, 13                   // and of a load
    li s8, PT_D + 8 * PAGES
    li s9, ((DATA + 0x1000) >> 2) | PTE_RW
    li t1, VA_D + (PAGES << 12)
    ld t2, 0(t1)
    li t3, VA_D + 0x1000         // the same page
    FAIL_IF_NOT_EQUAL t2, t3

    li s10, 6
    li s11, 1                    // an access fault of a fetch
    lla s9, 1f
    li s3, VA_NO
    jr s3
1:  FAIL_IF_NOT_EQUAL s11, x0
    li s11, 5                    // and of a load
    lla s9, 1f
    ld t1, 8(s3)
    j fail
1:  FAIL_IF_NOT_EQUAL s11, x0
    li s10, 0
fail:
    li t1, EXIT
    sd s10, 0(t1)
1:  j 1b

// s11: the cause that is expected. After a page fault the PTE at s8 becomes s9, after an
// access fault the program goes on at s9.
    .balign 4
s_handler:
    csrr t5, scause
    bne t5, s11, wrong_trap
    li s11, 0
    sd s9, 0(s8)
    sfence.vma
    sret
    .balign 4
m_handler:
    csrr t5, mcause
    bne t5, s11, wrong_trap
    li s11, 0
    csrw mepc, s9
    mret
wrong_trap:
    addi s10, s10, 0x100
    j fail

    .balign 4096
code0:
    addi a1, a1, 1
    ret
    .balign 4096
code1:
    addi a1, a1, 2
    ret
    .balign 4096
code2:
    addi a1, a1, 3
    ret
    .balign 4096
code3:
    addi a1, a1, 4
    ret

    .balign 4096
cross:
    .org cross + 4096 - 16
    nop
    nop
    nop
    .option push
    .option rvc
    c.nop
    .option norvc
    addi a1, a1, 16              // half in this page, half in the next one
    .option pop
    jr ra
