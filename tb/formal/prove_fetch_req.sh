# Sourced by prove_interfaces.sh. Predictors and fetch subunits are opaque.
src=rtl/ooo/slop_ooo_fetch.sv
top=fv_ooo_fetch_req
blocks=()
for unit in bpred jpred ooo_fetch_{pages,look,target,queue}; do
  blocks+=(--blackboxed-module "slop_$unit")
done
count=6
# Predictor table contents cannot establish whether a cache request was
# legal. Let each bank return arbitrary data. Keep the request RAM intact.
abstract_ram='select -set tables t:$mem_v2 n:dut.g_near* n:dut.g_far* %u %i
select -assert-count 12 @tables
delete @tables
setundef -undriven -anyseq'
check fr_request 0
check fr_block 0 '/assign ireq_valid_o/s/!block_i/1/'
check fr_steer 0 '/assign steer =/s/flush_i.steer/!flush_i.steer/'
check fr_bad 0 '/assign ireq_valid_o/s/bad_q/!bad_q/'
check fr_page 0 '/assign pa =/s/look_page/page/'
check fr_pc 0 '/assign pa =/s/11:2/12:3/'
check fr_first 0 '/assign ireq_first_o/s/!clear/1/'
check fr_oldest 0 '/assign page_first_o/s/queue_idle/1/'
check fr_ready 0 '/assign sent/s/ireq_ready_i/1/'
check fr_drop 0 '/got_q <= step_no_t/s/!out_old_q/1/'
check fr_pending 0 '/out_q <= sent/s/!irsp_valid_i/irsp_valid_i/'
check fr_cancel 0 '/out_old_q <= out_q/s/clear || //'
check fr_bypass 0 '/bypass_q <=/s/irsp_valid_i/wr_valid_q/'
check fr_pending_bytes 0 '/return (wr_valid_q/s/wr_valid_q/0/'
check fr_width 0 '/wr_bytes_q <=/s/irsp_wide_i/!irsp_wide_i/'
unset abstract_ram
