// An interrupt that is gone again before the core takes it. The program raises
// the pin with a store and lowers it with the next one, 0 to 15 additions
// later. In between the core may take the interrupt or not. But when the pin
// is low there is no interrupt any more, also if the core has already begun
// to make room for one.
//   1: a trap that is not the software interrupt
//   2: more than one interrupt from raising the pin once
//   3: an interrupt long after the pin went low
// t0 = test number, exit store 0 = pass.
.equ EXIT, 0x10000000
.equ IRQ_CTL, 0x10000008             // bit 3: machine software interrupt
.equ ROUNDS, 4

.macro WINDOW additions
    li   s2, 0                       // interrupts
    li   s3, 0                       // 1: the pin is low for long
    sd   s8, 0(s7)
    .rept \additions
    addi s4, s4, 1
    .endr
    sd   x0, 0(s7)
    .rept 12
    addi s5, s5, 1
    .endr
    ld   t1, 0(s7)                   // the device has seen both stores
    li   s3, 1
    .rept 12
    addi s5, s5, 1
    .endr
    li   t0, 2
    li   t1, 1
    bgtu s2, t1, fail
.endm

    .text
    .globl _start
_start:
    la   t1, handler
    csrw mtvec, t1
    li   t1, -1
    csrw pmpaddr0, t1
    li   t1, 0x1f
    csrw pmpcfg0, t1
    li   s6, (1 << 63) | 3
    li   s7, IRQ_CTL
    li   s8, 8
    csrw mie, s8
    csrsi mstatus, 8
    li   s1, ROUNDS
1:
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    WINDOW \n
    .endr
    addi s1, s1, -1
    beqz s1, 2f
    j    1b
2:  li   t0, 0
fail:
    li   t1, EXIT
    sd   t0, 0(t1)
1:  j    1b

    .balign 4
handler:
    li   t0, 1
    csrr t1, mcause
    bne  t1, s6, fail
    li   t0, 3
    bnez s3, fail
    addi s2, s2, 1
    sd   x0, 0(s7)                   // lower it, and wait until that is seen
1:  csrr t1, mip
    bnez t1, 1b
    mret
