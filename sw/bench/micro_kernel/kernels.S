/* micro_kernel kernels: what an operating system uses much (main.c).
 * They run in S mode with Sv39 on. a0 = loop trips, a1..a4 = four words of
 * data in four pages, a5 = a lock word in a fifth page, a6 = a device. Only
 * caller-saved registers.
 *
 * KERNEL name, op makes three of them:
 *   name_0   16 times op, nothing else
 *   name_1   8 times op and 16 ordinary instructions, data in one page
 *   name_4   the same, data in four pages */
#include "micro_asm.h"
	.option norvc

/* 16 ordinary instructions: 6 loads, 4 stores, a branch, 5 ALU. */
	.macro ORD p, q, r, s
	ld	t1, 0(\p)
	ld	t2, 8(\q)
	addi	t3, t1, 1
	add	t4, t3, t2
	sd	t4, 16(\r)
	lw	t5, 24(\s)
	andi	t6, t5, 255
	bnez	t6, 9f
	sd	t3, 32(\p)
	ld	t1, 40(\q)
	addi	t2, t1, 8
	slli	t3, t2, 3
	xor	t4, t3, t2
	ld	t5, 48(\r)
	add	t6, t5, t4
	sd	t6, 56(\s)
9:
	.endm

	.macro KERNEL name, op:vararg
MICRO_FUNC(\name\()_0)
	li	t0, 2
1:
	.rept 16
	\op
	.endr
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
MICRO_FUNC(\name\()_1)
	li	t0, 2
1:
	.rept 8
	\op
	ORD	a1, a1, a1, a1
	.endr
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
MICRO_FUNC(\name\()_4)
	li	t0, 2
1:
	.rept 8
	\op
	ORD	a1, a2, a3, a4
	.endr
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
	.endm

	.macro CMPXCHG			// as the kernel's cmpxchg()
8:	lr.d	a7, (a5)
	bne	a7, t0, 7f
	sc.d.rl	a7, t0, (a5)
	bnez	a7, 8b
	fence	rw, rw
7:
	.endm
	.macro LRSC
8:	lr.d	a7, (a5)
	addi	a7, a7, 1
	sc.d	a7, a7, (a5)
	bnez	a7, 8b
	.endm
	.macro IRQ_SAVE_RESTORE
	csrrci	a7, sstatus, 2
	andi	a7, a7, 2
	csrs	sstatus, a7
	.endm
	.macro USER_ACCESS		// SUM on and off
	li	a7, 1 << 18
	csrs	sstatus, a7
	csrc	sstatus, a7
	.endm

KERNEL	k_base, nop
KERNEL	k_csrr_scratch, csrr a7, sscratch
KERNEL	k_csrr_sstatus, csrr a7, sstatus
KERNEL	k_csrr_time, csrr a7, time
KERNEL	k_csrw_scratch, csrw sscratch, t0
KERNEL	k_csrw_sepc, csrw sepc, a1
KERNEL	k_csrw_sie, csrw sie, zero
KERNEL	k_irq_off, csrrci a7, sstatus, 2
KERNEL	k_irq_save_restore, IRQ_SAVE_RESTORE
KERNEL	k_user_access, USER_ACCESS
KERNEL	k_amoadd, amoadd.d a7, t0, (a5)
KERNEL	k_amoadd_aqrl, amoadd.w.aqrl a7, t0, (a5)
KERNEL	k_lrsc, LRSC
KERNEL	k_cmpxchg, CMPXCHG
KERNEL	k_fence_rw_rw, fence rw, rw
KERNEL	k_fence_w_w, fence w, w
KERNEL	k_fence_r_rw, fence r, rw
KERNEL	k_fence_i, fence.i
KERNEL	k_sfence_one, sfence.vma a5, zero
KERNEL	k_sfence_all, sfence.vma
KERNEL	k_ecall_m, ecall
KERNEL	k_ebreak_s, ebreak
KERNEL	k_io_load, lbu a7, 5(a6)
KERNEL	k_io_store, sb zero, 7(a6)

/* A store, then a load of the same bytes. */
	.macro PAIR st, ld, off
	\st	t0, 0(a5)
	\ld	a7, \off(a5)
	add	t0, a7, zero
	.endm
KERNEL	k_sd_ld, PAIR sd, ld, 0
KERNEL	k_sd_lw, PAIR sd, lw, 4
KERNEL	k_sb_ld, PAIR sb, ld, 0
	.macro HALVES
	sw	t0, 0(a5)
	sw	t0, 4(a5)
	ld	a7, 0(a5)
	add	t0, a7, zero
	.endm
KERNEL	k_sw_sw_ld, HALVES

/* a0 trips; a1 = first word, a2 = distance, a3 = number of loads per trip. */
MICRO_FUNC(k_stride)
1:	mv	t0, a1
	mv	t1, a3
2:	ld	t2, 0(t0)
	add	t0, t0, a2
	addi	t1, t1, -1
	bnez	t1, 2b
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
/* The same, but each load needs the one before. The data are 0. */
MICRO_FUNC(k_chase)
1:	mv	t0, a1
	mv	t1, a3
2:	ld	t2, 0(t0)
	add	t0, t0, a2
	add	t0, t0, t2
	addi	t1, t1, -1
	bnez	t1, 2b
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
/* a0 trips; a1 = first word, a2 = bytes: writes or reads all of it. */
MICRO_FUNC(k_fill)
1:	mv	t0, a1
	add	t1, a1, a2
2:	sd	zero, 0(t0)
	sd	zero, 8(t0)
	sd	zero, 16(t0)
	sd	zero, 24(t0)
	addi	t0, t0, 32
	bltu	t0, t1, 2b
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
/* a0 trips; from a1 to a2, a3 bytes. */
MICRO_FUNC(k_copy)
1:	mv	t0, a1
	mv	t6, a2
	add	t1, a1, a3
2:	ld	t2, 0(t0)
	ld	t3, 8(t0)
	ld	t4, 16(t0)
	ld	t5, 24(t0)
	sd	t2, 0(t6)
	sd	t3, 8(t6)
	sd	t4, 16(t6)
	sd	t5, 24(t6)
	addi	t0, t0, 32
	addi	t6, t6, 32
	bltu	t0, t1, 2b
	addi	a0, a0, -1
	bnez	a0, 1b
	ret
/* a0 trips, a1 = depth of the calls, sp = a stack. One operation is a call. */
MICRO_FUNC(k_calls)
	addi	sp, sp, -32
	sd	ra, 0(sp)
	sd	s0, 8(sp)
	sd	s1, 16(sp)
	mv	s0, a0
	mv	s1, a1
1:	mv	a0, s1
	call	deeper
	addi	s0, s0, -1
	bnez	s0, 1b
	ld	ra, 0(sp)
	ld	s0, 8(sp)
	ld	s1, 16(sp)
	addi	sp, sp, 32
	ret
MICRO_FUNC(deeper)
	addi	a0, a0, -1
	beqz	a0, 1f
	addi	sp, sp, -16
	sd	ra, 8(sp)
	call	deeper
	ld	ra, 8(sp)
	addi	sp, sp, 16
1:	addi	a0, a0, 1
	ret
/* a0 trips, a1 = number of targets, a power of two: one jump takes them in turn. */
MICRO_FUNC(k_indirect)
	la	t0, 3f
	li	t1, 0
	addi	a1, a1, -1
1:	and	t2, t1, a1
	slli	t2, t2, 3
	add	t2, t2, t0
	jr	t2
	.balign 8
3:	.rept 16
	addi	t1, t1, 1
	j	2f
	.endr
2:	addi	a0, a0, -1
	bnez	a0, 1b
	ret
MICRO_FUNC(k_nothing)
	ret

/* uint64_t in_s_mode(fn, a, b, c, d, sp): runs fn(a..d) in S mode and returns
 * its cycles. a4, a5, a6 of fn: the next pages and the device. */
MICRO_FUNC(in_s_mode)
	addi	sp, sp, -32
	sd	ra, 0(sp)
	la	t1, m_entry
	csrrw	t1, mtvec, t1
	sd	t1, 8(sp)
	csrw	mscratch, sp
	mv	t2, a0
	mv	a0, a1
	mv	a1, a2
	mv	a2, a3
	mv	a3, a4
	mv	t3, a5
	li	a4, 4096 + 64
	add	a4, a4, a3
	li	a5, 4096 + 64
	add	a5, a5, a4
	li	a6, 0x10000000
	mv	sp, t3
	li	t0, (3 << 11) | (3 << 13) | (3 << 9)	// FS and VS off, as in the kernel
	csrc	mstatus, t0
	li	t0, (1 << 11) | (1 << 1)	// S mode, with interrupts on (sie = 0)
	csrs	mstatus, t0
	la	t0, 1f
	csrw	mepc, t0
	mret
1:	la	t0, s_entry
	csrw	stvec, t0
	csrsi	sstatus, 2
	rdcycle	t5
	sd	t5, -8(sp)
	sd	ra, -16(sp)
	addi	sp, sp, -16
	jalr	t2
	addi	sp, sp, 16
	rdcycle	a0
	ld	t5, -8(sp)
	sub	a0, a0, t5
	li	a7, 99
	li	t0, 77
	ecall
	.balign 4
s_entry:				// ebreak of S mode, in S mode
	csrr	a7, sepc
	addi	a7, a7, 4
	csrw	sepc, a7
	sret
	.balign 4
m_entry:				// ecall of S mode
	csrr	a7, mepc
	addi	a7, a7, 4
	csrw	mepc, a7
	addi	a7, t0, -77
	beqz	a7, 1f
	mret
1:	csrr	sp, mscratch
	li	t1, (3 << 13) | (3 << 9)
	csrs	mstatus, t1
	ld	t1, 8(sp)
	csrw	mtvec, t1
	ld	ra, 0(sp)
	addi	sp, sp, 32
	ret
