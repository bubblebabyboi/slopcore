// Atomics close to other loads and stores: of the same bytes, of others in the
// same 8 bytes, and at the same offset of another page; with data and addresses that
// come late, on wrong paths, on lines that are not in the cache, and in uncached memory.
// What is done where is random, but the assembler decides it, so each run is the same.
// Meant for the "same" list (sim/ooo_tests.txt): every value is compared with the
// in-order core. Here only the sums at the end are looked at.
// t0 = test number; exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ NC_BASE, 0x20008000     // uncached RAM in core_tb's map
.set seed, 12345

.macro rnd to, n             // to = 0 .. n - 1
    .set seed, (seed * 1103515245 + 12345) & 0x7FFFFFFF
    .set \to, (seed >> 13) % (\n)
.endm

// Registers by number: values a0 to a7 = x10 to x17; addresses in x18 to x27 (s2 to
// s11), the first 7 are multiples of 8.
.macro value to
    rnd \to, 8
    .set \to, \to + 10
.endm
.macro wide to
    rnd \to, 7
    .set \to, \to + 18
.endm
.macro narrow to
    rnd \to, 10
    .set \to, \to + 18
.endm
// The fields of an instruction. The registers are numbers, so .word.
.macro put_load f3, rd, rs1, imm
    .word (((\imm) & 0xFFF) << 20) | (\rs1 << 15) | (\f3 << 12) | (\rd << 7) | 0x03
.endm
.macro put_store f3, rs2, rs1, imm
    .word ((((\imm) >> 5) & 0x7F) << 25) | (\rs2 << 20) | (\rs1 << 15) | (\f3 << 12) | (((\imm) & 31) << 7) | 0x23
.endm
.macro put_amo f5, aqrl, f3, rd, rs1, rs2
    .word (\f5 << 27) | (\aqrl << 25) | (\rs2 << 20) | (\rs1 << 15) | (\f3 << 12) | (\rd << 7) | 0x2F
.endm
.macro put_reg f7, f3, rd, rs1, rs2
    .word (\f7 << 25) | (\rs2 << 20) | (\rs1 << 15) | (\f3 << 12) | (\rd << 7) | 0x33
.endm

.macro any_load
    value _r
    rnd _k, 5
    .if _k < 2
        wide _b
        put_load 3, _r, _b, 0
    .else
        narrow _b
        .if _k == 2
            put_load 6, _r, _b, 0
        .elseif _k == 3
            rnd _o, 4
            put_load 4, _r, _b, _o
        .else
            rnd _o, 2
            put_load 1, _r, _b, (2 * _o)
        .endif
    .endif
.endm
.macro any_store
    value _r
    rnd _k, 5
    .if _k < 2
        wide _b
        put_store 3, _r, _b, 0
    .else
        narrow _b
        .if _k == 2
            put_store 2, _r, _b, 0
        .elseif _k == 3
            rnd _o, 4
            put_store 0, _r, _b, _o
        .else
            rnd _o, 2
            put_store 1, _r, _b, (2 * _o)
        .endif
    .endif
.endm
.macro any_amo
    value _r
    value _s
    rnd _a, 4
    rnd _k, 6
    .if _k < 3
        wide _b
    .else
        narrow _b
    .endif
    .if _k == 0
        put_amo 0, _a, 3, _r, _b, _s         // amoadd.d
    .elseif _k == 1
        put_amo 1, _a, 3, _r, _b, _s         // amoswap.d
    .elseif _k == 2
        put_amo 0x14, _a, 3, 0, _b, _s       // amomax.d, nobody wants the old value
    .elseif _k == 3
        put_amo 0, _a, 2, _r, _b, _s         // amoadd.w
    .elseif _k == 4
        put_amo 4, _a, 2, _r, _b, _s         // amoxor.w
    .else
        put_amo 0x18, _a, 2, _r, _b, _s      // amominu.w
    .endif
.endm
// LR and SC with up to two accesses between them, sometimes to the reserved bytes.
.macro any_pair
    value _r
    value _s
    value _t
    rnd _k, 3
    .if _k == 0
        narrow _p
        put_amo 2, 1, 2, _r, _p, 0
    .else
        wide _p
        put_amo 2, 0, 3, _r, _p, 0
    .endif
    .set _size, _k
    rnd _n, 3
    .rept _n
        rnd _k, 3
        .if _k == 0
            any_store
        .elseif _k == 1
            any_load
        .else
            put_reg 0, 0, _s, _s, _r
        .endif
    .endr
    .if _size == 0
        put_amo 3, 2, 2, _t, _p, _s
    .else
        put_amo 3, 0, 3, _t, _p, _s
    .endif
.endm
.macro any_op
    rnd _w, 20
    .if _w < 6
        any_store
    .elseif _w < 11
        any_load
    .elseif _w < 15
        any_amo
    .elseif _w < 17
        any_pair
    .elseif _w == 17
        value _r                             // a value that comes late
        value _s
        put_reg 1, 6, _r, _r, _s             // rem
    .elseif _w == 18
        // An address that comes late: x28 = the address + (value rem 1).
        value _r
        value _s
        wide _b
        li t4, 1
        put_reg 1, 6, 28, _r, 29             // rem t3, value, 1 = 0
        put_reg 0, 0, 28, 28, _b
        rnd _k, 3
        .if _k == 0
            put_amo 0, 0, 3, _r, 28, _s
        .elseif _k == 1
            put_store 3, _s, 28, 0
        .else
            put_load 3, _r, 28, 0
        .endif
    .else
        value _r                             // a branch that nobody can guess
        .word (7 << 20) | (_r << 15) | (7 << 12) | (28 << 7) | 0x13   // andi t3, value, 7
        slti t3, t3, 4
        beqz t3, over_\@
        any_amo
        any_load
        any_store
over_\@:
    .endif
.endm
.macro addresses first, second
    la s2, \first
    la s3, \first + 8
    la s4, \second
    la s5, \second + 8
    la s6, \first + 0x48
    la s7, \second + 0x48
    la s8, \first + 0x100
    la s9, \first + 4
    la s10, \second + 12
    la s11, \first + 0x4C
.endm

_start:
    li s0, 6
    li a0, 1
    li a1, -2
    li a2, 0x12345678
    li a3, 0x7FFFFFFF
    li a4, 5
    li a5, -77
    li a6, 0x0123456789ABCDEF
    li a7, 9
    // 1: in the cache. Every second round begins without the lines.
    li t0, 1
1:  addresses near, far
    andi t1, s0, 1
    bnez t1, 2f
    la t1, far + 4096                        // 9 other lines of each set that counts
    li t2, 9
    li t3, 4096
3:  sd t2, 0(t1)
    sd t2, 0x40(t1)
    sd t2, 0x100(t1)
    add t1, t1, t3
    addi t2, t2, -1
    bnez t2, 3b
2:
    .rept 250
    any_op
    .endr
    addi s0, s0, -1
    beqz s0, 4f
    la t1, 1b
    jr t1
4:
    // 2: the same with an uncached page beside a cached one.
    li t0, 2
    li s0, 2
5:  la s2, near
    addi s3, s2, 8
    li s4, NC_BASE
    addi s5, s4, 8
    addi s6, s2, 0x48
    addi s7, s4, 0x48
    addi s8, s2, 0x100
    addi s9, s2, 4
    addi s10, s4, 12
    addi s11, s2, 0x4C
    sd x0, 0(s4)
    sd x0, 8(s4)
    sd x0, 0x48(s4)
    .rept 120
    any_op
    .endr
    addi s0, s0, -1
    beqz s0, 6f
    la t1, 5b
    jr t1
6:
    // 3: a counter that everybody adds to: atomics, and plain code around them.
    li t0, 3
    la s2, near
    sd x0, 0(s2)
    li s0, 200
    li a1, 1
7:  ld a2, 0(s2)
    addi a2, a2, 1
    sd a2, 0(s2)
    amoadd.d a3, a1, (s2)
    ld a4, 0(s2)
    addi a4, a4, 1
    sw a4, 0(s2)
    lr.d a5, (s2)
    addi a5, a5, 1
    sc.d a6, a5, (s2)
    bnez a6, fail
    lhu a7, 0(s2)
    sb a7, 0(s2)
    amoadd.w.aqrl a3, a1, (s2)
    addi s0, s0, -1
    bnez s0, 7b
    ld a2, 0(s2)
    li a3, 1000
    // The byte store writes back what it read, so nothing is lost.
    bne a2, a3, fail
    // 4: an SC does not survive an older store of its bytes, also one that is not in
    //    the cache yet, but it survives one beside them.
    li t0, 4
    li s0, 50
8:  lr.d a2, (s2)
    sd s0, 16(s2)
    sc.d a3, a2, (s2)
    bnez a3, fail
    lr.d a2, (s2)
    sb s0, 7(s2)
    sc.d a3, a2, (s2)
    beqz a3, fail
    lr.w a2, (s2)
    sw s0, 4(s2)
    sc.w a3, a2, (s2)
    bnez a3, fail
    addi s0, s0, -1
    bnez s0, 8b

    li t0, 0
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
9:  j 9b

    .data
    .align 12
near:   .space 4096
far:    .space 4096 * 11
