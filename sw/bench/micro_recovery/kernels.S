/* Branch recovery on the connected core (#189).
 * a0 = trips, a1 = mask within bits 1..31, a2 = xorshift seed,
 * a3 = alternating bits. Return cycles and instret in a0 and a1. */
#include "micro_asm.h"

        .option norvc
MICRO_FUNC(k_recovery)
        rdinstret t3
        rdcycle   t4
1:
        /* Same register-only work for every mask. */
        slli      t0, a2, 13
        xor       a2, a2, t0
        srli      t0, a2, 7
        xor       a2, a2, t0
        slli      t0, a2, 17
        xor       a2, a2, t0

        /* Flip bits in pairs 31 apart. In the alternating word those
         * bits are opposites, so exactly 31 branches are taken. */
        and       t1, a2, a1
        slli      t0, t1, 31
        or        t1, t1, t0
        xor       t1, t1, a3

        /* One shift/branch per fetch word. Both outcomes lead to PC+4.
         * slop_ooo_branch compares directions even when the PCs agree. */
        .rept 62
        slli      t1, t1, 1
        bltz      t1, 2f
2:
        .endr
        addi      a0, a0, -1
        bnez      a0, 1b
        rdcycle   t5
        rdinstret t6
        sub       a0, t5, t4
        sub       a1, t6, t3
        ret
MICRO_ENDF(k_recovery)
