# shellcheck shell=bash
# shellcheck disable=SC2034 # check() reads the globals below.
# Sourced by prove_interfaces.sh. No black boxes in either fetch unit.
src=rtl/ooo/slop_ooo_fetch.sv
top=fv_ooo_fetch_pages
count=0
blocks=()
check fp_pages 0

# Both address ports, including tag aliases and Bare addressing.
check fp_tag 0 '/assign ok_o =/s/e.tag == pc_i\[63:12+AW\]/e.tag[63:13+AW] == pc_i[63:13+AW]/'
check fp_bare 0 '/assign page_o =/s/55:12/56:13/'
check fp_look 0 '/assign look_ok_o =/s/valid_q\[look_i/valid_q[pc_i/'
check fp_split 0 '/valid_q\[va_q/s/!split_q/1/'
check fp_index 0 '/if (keep_q) ram/s/12+:AW/13+:AW/'

# Requests, redirects, pending replies and invalidation.
check fp_repeat 0 '/ask_q <= wants_i/s/!ok_o/1/'
check fp_retry 0 '/ask_q <= !fault_i/s/!pa_ok_i/pa_ok_i/'
check fp_redirect 0 '/if (moves_i) {ask_q/s/{empty_i,/{ask_q,/'
check fp_flush 0 '/if (empty_i) valid_q/d'
check fp_consume 0 '/if (moves_i || (step_i/s/(word_q || fault_q)/word_q/'
check fp_restart 0 '/if (empty_i) va_q/s/next_i/pc_i/'
check fp_align 0 '/assign va_o =/s/00/10/'
check fp_install 0 '/if (keep_q) ram/s/page: page_q/page: pa_i[55:12]/'

# A pending translation must preserve the MMU and PMP verdicts.
check fp_permission 0 '/keep_q <= pa_ok_i/s/allow_i/1/'
check fp_range 0 '/fault_q <= fault_i/s/63:56/63:57/'
check fp_fault 0 '/fault_page_q <=/s/ \&\& fault_page_i//'
check fp_word 0 '/split_q <= !page_allow_i/s/page_allow_i/allow_i/'

# Signed displacement and the early prediction check.
check fp_negative 0 '/assign offset =/s/hop_i\[20\]/hop_i[19]/'
check fp_target 0 '/assign to_o =/s/+ offset/- offset/'
check fp_carry 0 '/assign carry =/s/~said_i/said_i/'
