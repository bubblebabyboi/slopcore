// A failing SC close behind an instruction of the FPU. On the out-of-order core the SC
// is over in one cycle, because it does not go to the cache, and the result of the FPU may
// still wait for the load pipe then. Each must keep its own result. Multiplies between
// or before them take places in the load pipe at various times.
// t0 = number of the block of code; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ EXIT, 0x10000000

.macro BLOCK want, muls, gap1, gap2, get, op:vararg
    addi t0, t0, 1
    .rept 12                    // everything is ready long before
    nop
    .endr
    \op
    .rept \gap1
    nop
    .endr
    .rept \muls
    mul a3, a1, a2
    .endr
    .rept \gap2
    nop
    .endr
    sc.d a5, a4, (s2)
    \get
    bne a6, \want, fail
    bne a5, s1, fail
.endm

_start:
    li t1, 1 << 13              // FS
    csrs mstatus, t1
    la s2, word
    li s1, 1
    li a1, 3
    li a2, 5
    li a4, 7
    fcvt.d.l ft0, a1
    fcvt.d.l ft1, a2
    li s3, 0x4020000000000000   // 3 + 5
    li s4, 0x4032000000000000   // 3 * 5 + 3
    li s5, 0x402E000000000000   // 3 * 5
    li s6, 3
    sc.d a5, a4, (s2)           // there is no reservation, now and later
    li s0, 4                    // from the second time on all of it is in the I$
1:  li t0, 0
    .irp muls, 0, 1, 2, 3, 4, 5, 6, 7
    .irp gap1, 0, 1, 2, 3
    .irp gap2, 0, 1
    BLOCK s3, \muls, \gap1, \gap2, "fmv.x.d a6, ft2", fadd.d ft2, ft0, ft1
    BLOCK s4, \muls, \gap1, \gap2, "fmv.x.d a6, ft2", fmadd.d ft2, ft0, ft1, ft0
    BLOCK s5, \muls, \gap1, \gap2, "fmv.x.d a6, ft2", fmul.d ft2, ft0, ft1
    BLOCK s6, \muls, \gap1, \gap2, "mv a6, a7", fcvt.l.d a7, ft0
    .endr
    .endr
    .endr
    addi s0, s0, -1
    beqz s0, 2f
    la t1, 1b
    jr t1
2:  ld a6, 0(s2)
    bne a6, s1, fail            // no SC has written
    li t0, 0
fail:
    li t1, EXIT
    sd t0, 0(t1)
3:  j 3b

    .data
    .align 6
word:
    .dword 1
