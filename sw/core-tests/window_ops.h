// Random loads, stores, atomics and what makes them late, for the tests of what they do
// close to each other (amo_window_directed.S, csr_window_directed.S). What is done where
// is random, but the assembler decides it, so each run is the same.
// a0 to a7 = values; s2 to s11 = addresses, the first 7 of them multiples of 8; t1 = a
// line that nobody has touched yet: a load or store there misses, and what is younger
// has much time to go wrong. COLD = 2 MiB of memory for that.
// t3 and t4 are changed. No compressed instructions: `.option norvc`.
.equ COLD, 0x00400000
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
.macro cold_load
    value _r
    put_load 3, _r, 6, 0
    addi t1, t1, 64
.endm
.macro cold_store
    value _r
    put_store 3, _r, 6, 8
    addi t1, t1, 64
.endm
.macro any_op
    rnd _w, 23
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
    .elseif _w == 19
        cold_load
    .elseif _w < 22
        cold_store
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
