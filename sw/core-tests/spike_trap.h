// For spike-directed only. The ordinary --expect-trap tests stop at the
// exception. Give the same test body an M-mode trap handler and HTIF exit.
    .option norvc
    .text
    .globl _start
_start:
    la t1, trap_handler
    csrw mtvec, t1
    j trap_case

    .balign 4
trap_handler:
    csrr t1, mcause
    li t2, SPIKE_CAUSE
    xor t1, t1, t2
    snez t1, t1
    slli t1, t1, 1
    ori t1, t1, 1           // 1 = pass, 3 = fail
    la t2, tohost
    sd t1, 0(t2)
1:  j 1b

    .pushsection .data
    .balign 64
    .globl tohost
tohost: .dword 0
    .balign 64
    .globl fromhost
fromhost: .dword 0
    .popsection

// This header is passed with -include, before the original .S file.
#define _start trap_case
