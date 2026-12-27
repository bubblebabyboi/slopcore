// Second level of the TLB (#177), seen by a program. Machine mode reads and
// writes through the page tables with mstatus.MPRV; mhpmcounter3 counts the
// misses of the 32 entries that the second level had (event 25).
//   1:  128 pages: the second round finds all in the second level
//   2:  SFENCE.VMA with an address: this page is new, most others stay
//   3:  SFENCE.VMA without: every page is new, nothing stays
//   4:  two address spaces do not see each other's pages, and keep them
//   5:  a global page counts in both
//   6:  a page read first and written later gets its D bit in memory
//   7:  pages of 2 MiB and 64 KiB
// Convention: t0 = test number, exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ ROOT1, 0x100000            // address space 1
.equ L1_1,  0x101000
.equ L0_1,  0x102000
.equ ROOT2, 0x103000            // address space 2
.equ L1_2,  0x104000
.equ L0_2,  0x105000
.equ L0_N,  0x106000            // 64 KiB pages, in space 1
.equ OLD,   0x180000            // two frames
.equ NEW,   0x190000
.equ VA,    0x200000            // the 128 pages
.equ VA_G,  0x280000            // the global one
.equ VA_N,  0x400000            // 64 KiB pages
.equ VA_BIG, 0x8000000          // 2 MiB pages, all of them the first 2 MiB
.equ PAGES, 128
.equ RW,    0xC7                // V R W A D
.equ MPRV,  (1 << 17)

.macro POINT tbl, idx, to
    li t1, ((\to) >> 2) | 1
    li t2, (\tbl) + (\idx) * 8
    sd t1, 0(t2)
.endm
// count PTEs from idx on: pa, pa + step, ... with these flags
.macro FILL tbl, idx, count, pa, step, flags
    li t1, ((\pa) >> 2) | \flags
    li t2, (\tbl) + (\idx) * 8
    li t3, \count
    li t4, (\step) >> 2
1:  sd t1, 0(t2)
    add t1, t1, t4
    addi t2, t2, 8
    addi t3, t3, -1
    bnez t3, 1b
.endm
.macro SPACE asid, root
    li t1, (8 << 60) | (\asid << 44) | (\root >> 12)
    csrw satp, t1
.endm
// Reads count pages from va on, step apart. Every one must give the value.
// a7 = pages that the second level had.
.macro READ va, count, step, value
    li a0, \va
    li a1, \count
    li a2, \step
    li a3, \value
    jal ra, read_pages
.endm
// SFENCE.VMA without an address, and time to clear all sets: until then
// nothing comes in.
.macro FENCE_ALL
    sfence.vma
    li t1, 1000
1:  addi t1, t1, -1
    bnez t1, 1b
.endm
// The out-of-order core has a small TLB in front of the second level, and pages that are
// still in it are not asked for there. Before a round that counts pages of the last one
// again, this empties it. Not behind an SFENCE.VMA: that has to do it.
.macro EMPTY_SMALL
    csrr t1, satp
    csrw satp, t1
.endm
.macro HITS from, to
    li t1, \from
    bltu a7, t1, fail
    li t1, \to
    bgtu a7, t1, fail
.endm

_start:
    la t1, fail
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li t1, 3 << 11
    csrc mstatus, t1
    li t1, 1 << 11              // MPP = S
    csrs mstatus, t1
    li t1, 25
    csrw mhpmevent3, t1
    li t1, ROOT1
    li t2, ROOT1 + 0x7000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    POINT ROOT1, 0, L1_1
    POINT L1_1, 1, L0_1
    POINT L1_1, 2, L0_N
    POINT ROOT2, 0, L1_2
    POINT L1_2, 1, L0_2
    FILL L0_1, 0, PAGES, OLD, 0, RW
    FILL L0_2, 0, PAGES, NEW, 0, RW
    li t1, OLD
    li t2, 0xA0
    sd t2, 0(t1)
    li t1, NEW
    li t2, 0xB0
    sd t2, 0(t1)
    SPACE 1, ROOT1
    FENCE_ALL

    // 1
    li t0, 1
    READ VA, PAGES, 0x1000, 0xA0
    HITS 0, 0
    EMPTY_SMALL
    READ VA, PAGES, 0x1000, 0xA0
    HITS PAGES, PAGES

    // 2: page 77 moves. Its address also stands for one set of each larger
    // page size, and so two other pages may go.
    li t0, 2
    FILL L0_1, 77, 1, NEW, 0, RW
    li a0, VA + 77 * 0x1000 + 0x123
    sfence.vma a0
    READ VA + 77 * 0x1000, 1, 0x1000, 0xB0
    HITS 0, 0
    READ VA, 77, 0x1000, 0xA0
    HITS 75, 77
    READ VA + 78 * 0x1000, PAGES - 78, 0x1000, 0xA0
    HITS PAGES - 80, PAGES - 78
    // Every page moves, one after another, with an address space, too.
    li s2, 0
2:  slli a0, s2, 12
    li t1, VA
    add a0, a0, t1
    slli t2, s2, 3
    li t1, L0_1
    add t2, t2, t1
    li t1, (NEW >> 2) | RW
    sd t1, 0(t2)
    li t1, 1
    sfence.vma a0, t1
    li a1, 1
    li a2, 0x1000
    li a3, 0xB0
    jal ra, read_pages
    bnez a7, fail
    addi s2, s2, 1
    li t1, PAGES
    bltu s2, t1, 2b

    // 3
    li t0, 3
    READ VA, PAGES, 0x1000, 0xB0
    FILL L0_1, 0, PAGES, OLD, 0, RW
    sfence.vma
    READ VA, PAGES, 0x1000, 0xA0
    HITS 0, 0
    EMPTY_SMALL                 // the pages that did not come in while it was cleared
    READ VA, PAGES, 0x1000, 0xA0
    EMPTY_SMALL
    READ VA, PAGES, 0x1000, 0xA0
    HITS PAGES, PAGES
    FILL L0_1, 0, PAGES, NEW, 0, RW
    li t1, 1
    sfence.vma x0, t1
    READ VA, PAGES, 0x1000, 0xB0
    HITS 0, 0
    FILL L0_1, 0, PAGES, OLD, 0, RW
    FENCE_ALL

    // 4
    li t0, 4
    READ VA, PAGES, 0x1000, 0xA0
    SPACE 2, ROOT2
    READ VA, PAGES, 0x1000, 0xB0
    HITS 0, 0
    SPACE 1, ROOT1
    READ VA, PAGES, 0x1000, 0xA0
    HITS PAGES, PAGES
    SPACE 2, ROOT2
    READ VA, PAGES, 0x1000, 0xB0
    HITS PAGES, PAGES

    // 5: the PTE of space 2 says something else, but only until SFENCE.VMA
    // may the global one still count.
    li t0, 5
    FILL L0_1, 128, 1, OLD, 0, (RW | 0x20)
    FILL L0_2, 128, 1, OLD, 0, (RW | 0x20)
    SPACE 1, ROOT1
    READ VA_G, 1, 0x1000, 0xA0
    READ VA, PAGES, 0x1000, 0xA0
    SPACE 2, ROOT2
    READ VA_G, 1, 0x1000, 0xA0
    HITS 1, 1
    FILL L0_1, 128, 1, NEW, 0, (RW | 0x20)
    FILL L0_2, 128, 1, NEW, 0, (RW | 0x20)
    li a0, VA_G
    sfence.vma a0
    READ VA_G, 1, 0x1000, 0xB0
    HITS 0, 0
    SPACE 1, ROOT1
    READ VA_G, 1, 0x1000, 0xB0

    // 6: D is clear. Reads bring the pages in without it.
    li t0, 6
    FILL L0_1, 0, PAGES, OLD, 0, 0x47
    FENCE_ALL
    READ VA, PAGES, 0x1000, 0xA0
    EMPTY_SMALL
    READ VA, PAGES, 0x1000, 0xA0
    HITS PAGES, PAGES
    li s2, 0
3:  slli a0, s2, 12
    li t1, VA
    add a0, a0, t1
    slli s3, s2, 3
    li t1, L0_1
    add s3, s3, t1
    ld t1, 0(s3)
    andi t1, t1, 0x80
    bnez t1, fail
    li t2, 0xA0
    li t3, MPRV
    csrs mstatus, t3
    sd t2, 0(a0)
    csrc mstatus, t3
    ld t1, 0(s3)
    andi t1, t1, 0x80
    beqz t1, fail
    addi s2, s2, 1
    li t1, PAGES
    bltu s2, t1, 3b
    // Now all have it, so a store no longer needs the page tables.
    EMPTY_SMALL
    csrw mhpmcounter3, zero
    li s2, 0
4:  slli a0, s2, 12
    li t1, VA
    add a0, a0, t1
    li t2, 0xA0
    li t3, MPRV
    csrs mstatus, t3
    sd t2, 0(a0)
    csrc mstatus, t3
    addi s2, s2, 1
    li t1, PAGES
    bltu s2, t1, 4b
    jal ra, settle
    HITS PAGES, PAGES

    // 7
    li t0, 7
    FILL L1_1, 64, 64, 0, 0, RW
    READ VA_BIG + OLD, 64, 0x200000, 0xA0
    EMPTY_SMALL
    READ VA_BIG + OLD, 64, 0x200000, 0xA0
    HITS 64, 64
    FILL L0_N, 0, 256, OLD + 0x8000, 0, RW
    FILL L0_N, 256, 256, NEW + 0x8000, 0, RW
    // Bit 63 of each PTE: Svnapot
    li t1, L0_N
    li t2, L0_N + 0x1000
    li t3, 1 << 63
1:  ld t4, 0(t1)
    or t4, t4, t3
    sd t4, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    READ VA_N, 16, 0x10000, 0xA0
    HITS 0, 0
    READ VA_N + 0x100000, 16, 0x10000, 0xB0
    READ VA, PAGES, 0x1000, 0xA0
    EMPTY_SMALL
    READ VA_N, 16, 0x10000, 0xA0
    HITS 16, 16
    READ VA_N + 0x100000, 16, 0x10000, 0xB0
    HITS 16, 16
    // An address inside a large page drops it.
    FILL L1_1, 70, 1, 0, 0, 0
    li a0, VA_BIG + 6 * 0x200000 + 0x155555
    sfence.vma a0
    la t1, pass
    csrw mtvec, t1
    READ VA_BIG + OLD + 6 * 0x200000, 1, 0x200000, 0xA0
fail:
    li t1, MPRV
    csrc mstatus, t1
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b
    .balign 4
pass:
    li t1, MPRV
    csrc mstatus, t1
    li t1, 13                   // load page fault
    csrr t2, mcause
    bne t1, t2, fail
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b

read_pages:
    li t3, MPRV
    csrw mhpmcounter3, zero
1:  csrs mstatus, t3
    ld a4, 0(a0)
    csrc mstatus, t3
    bne a4, a3, fail
    add a0, a0, a2
    addi a1, a1, -1
    bnez a1, 1b
settle:
    .rept 12
    nop
    .endr
    csrr a7, mhpmcounter3
    ret
