#!/usr/bin/env bash
# shellcheck disable=SC2034 # check() in the caller reads these variables.
# Sourced by prove_interfaces.sh. Cut the two instruction decoders at
# their outputs. Their routing has its own unit proof (fv_ooo_decode).
src=rtl/ooo/slop_ooo_decode.sv
top=fv_ooo_dec_extra
count=2
abstract_ram=
blocks=(--blackboxed-module slop_ooo_decode_one)
check dec_scalar 0
check dec_vector 1

# Queue, fetch cancellation, fault handoff and the group shown to rename.
check dec_room 0 '/assign room_o/s/ || moves//'
check dec_stall 0 "s/if (room_o) begin/if (1'b1) begin/"
check dec_back 0 "/assign in_v =/s/!take_back_i/1'b1/"
check dec_fault 0 '/if (fault_i) in_q/s/fault_addr_i/instr_i[0].ptgt/'
check dec_branch 0 '/in_q\[l\] <=/s/branch_i\[l\]/branch_i[0]/'
check dec_redirect 0 '/assign drop/s/resolve_i.redirect/!resolve_i.redirect/'
check dec_steer 0 '/assign drop/s/flush_i.steer/flush_i.valid/'
check dec_drop 0 '/if (drop) in_v_q/s/if (drop)/if (1==0)/'
check dec_fill 0 '/assign fill =/s/ \&\& in_v\[0\]//'
check dec_move 0 '/if (moves) v\[fill_q\]/s/= in_v;/= in_v_q;/'
check dec_row 0 '/row_q\[r\] <= fresh/s/fresh/{fresh[0], fresh[1]}/'
check dec_partial 0 '/after\[n\].at\[0\]/s/!v\[old\]\[0\]/0/'
check dec_pair 0 '/after\[n\].at\[1\]/s/!old/old/'
check dec_take 0 '/rows_q <= take_i/s/after\[2\]/after[1]/'
check dec_behind 0 '/assign waits/s/ || behind_q//'
check dec_alone 1 '/dec_o\[1\].valid =/s/ \&\& !oldest\[1\].alone//'
check dec_ctrl 1 '/ctrl_o\[l\] =/s/oldest\[l\]/oldest[0]/'
check dec_payload 0 '/dec_o\[l\] =/s/oldest\[l\]/oldest[0]/'
check dec_empty 0 '/assign empty_o/s/ \&\& !in_v\[0\]//'

# Operation encoding. Mutate the wiring and the encoder itself.
check dec_copy 0 '/\.copy_i(oldest/s/, 5.b11011//'
check dec_sub 0 '/ALU_SUB:/s/OP_SUBW/OP_SUB/'
check dec_shift 0 '/ALU_ROR:/s/OP_RORW/OP_ROLW/'
check dec_scale 0 '/BOP_SH2ADDUW:/s/OP_SH2ADD_UW/OP_SH2ADD/'
check dec_min 0 '/BOP_MINU:/s/OP_MINU/OP_MIN/'
check dec_slow 0 "/U_SLOW:  op_o/s/ctrl_i.word_op/1'b0/"
check dec_bit 0 "/U_SLOW:  op_o/s/ctrl_i.bext_op\[5:0\]/{1'b0, ctrl_i.bext_op[4:0]}/"
check dec_stop 0 '/U_STOP:  op_o/s/stop_i/STOP_INSN/'
check dec_funct 0 '/default: op_o/s/ctrl_i.funct3/ctrl_i.funct3[1:0]/'
