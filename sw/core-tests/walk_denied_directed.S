// A walk that the PMP forbids next to AMOs. An S-mode page ends with eight AMOs. The
// page behind it has its last table where the PMP lets S mode read nothing, and fetch
// walks there ahead of time. The answer to this walk must not disturb the AMOs: each
// of them has to happen once. 64 pages move the two against each other, and the first
// of three rounds writes the PMP table before every page, so that its verdicts are new.
// Exit store: 0 = pass, 0x1ff = an AMO is missing or happened twice, else the wrong trap.
    .option norvc
    .text
    .globl _start
.equ PT_ROOT, 0x100000
.equ PT_L1,   0x101000
.equ PT_L1B,  0x102000
.equ PT_L0A,  0x103000
.equ PT_L0B,  0x200000       // denied
.equ VA_B,    0x40000000
.equ VA_D,    0x80000000
.equ NVAR,    64
.macro PTE rd, tmp, addr, flags
    li \rd, \addr
    srli \rd, \rd, 2
    ori \rd, \rd, \flags
.endm
_start:
    la t1, m_handler
    csrw mtvec, t1
    li t1, (0x200000 >> 2) | 0x1ff    // 4 KiB NAPOT, no rights
    csrw pmpaddr0, t1
    li t1, 0x18
    csrw pmpcfg0, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t2, PT_ROOT
    PTE t1, t3, PT_L1, 1
    sd t1, 0(t2)
    PTE t1, t3, PT_L1B, 1
    sd t1, 8(t2)
    li t1, (0x0 >> 2) | 0xC7          // VA_D: 1 GiB page at 0, RW A D
    sd t1, 16(t2)
    li t2, PT_L1 + 511*8
    PTE t1, t3, PT_L0A, 1
    sd t1, 0(t2)
    li t2, PT_L1B
    PTE t1, t3, PT_L0B, 1
    sd t1, 0(t2)
    fence.i
    li t1, 8
    slli t1, t1, 60
    li t2, PT_ROOT >> 12
    or t1, t1, t2
    csrw satp, t1
    li s6, 0
    li s7, 0
    li s5, 0
    j enter
m_handler:
    csrr t1, mcause
    li t2, 1
    bne t1, t2, m_fail
    csrr t1, mepc
    li t2, VA_B
    bne t1, t2, m_fail
    ld t1, 0(s4)                      // the counter: M mode, bare
    addi s5, s5, 8
    bne t1, s5, m_bad
    addi s6, s6, 1
    li t2, NVAR
    bltu s6, t2, enter
    li s6, 0
    addi s7, s7, 1
    li t2, 3
    bltu s7, t2, enter
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
m_bad:
    li t1, 0xFF
m_fail:
    ori t0, t1, 0x100
    slli t2, s6, 12
    or t0, t0, t2
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b
enter:
    la t1, code_pages
    slli t2, s6, 12
    add t1, t1, t2
    srli t1, t1, 2
    ori t1, t1, 0xCB
    li t2, PT_L0A + 511*8
    sd t1, 0(t2)
    sfence.vma
    la s4, counter
    li s3, VA_D
    add s3, s3, s4
    li s2, 1
    li t1, VA_B - 4*40
    csrw mepc, t1
    li t2, (3 << 11)
    csrc mstatus, t2
    li t2, (1 << 11)
    csrs mstatus, t2
    bnez s7, 1f
    csrw pmpaddr1, x0                 // the PMP table forgets
1:  mret
    .balign 4096
.altmacro
.macro VARIANT k
    .skip 0x1000 - 4*40
    .rept 24 - \k % 16
    nop
    .endr
    .rept \k / 16
    ld t0, 0(s3)
    .endr
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    amoadd.d t3, s2, (s3)
    .rept 3 - \k / 16
    ld t0, 8(s3)
    .endr
    .rept 5 + \k % 16
    nop
    .endr
.endm
code_pages:
.set i, 0
.rept NVAR
    VARIANT %i
    .set i, i + 1
.endr
    .balign 4096
counter:
    .dword 0
    .dword 0
    .skip 4096 - 16
