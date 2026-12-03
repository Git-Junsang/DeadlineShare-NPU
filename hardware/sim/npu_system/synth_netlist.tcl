# npu_top만 합성해 tb_npu_system용 넷리스트를 만든다
# run_netlist.sh가 프로젝트 루트에서 부른다
set root [pwd]
set rtl [list mul.v mac.v qaunt.v argmax10.v mac_fsm.v bias_table.v wbuf_ring.v wbuf_fc_adapter.v \
              abuf.v npu_axi_rd.v npu_wdma.v npu_idma.v npu_core.v npu_top.v]
read_verilog [lmap f $rtl {file join $root hardware src $f}]
synth_design -top npu_top -part xc7a200tfbg484-2 -mode out_of_context
write_verilog -force -mode funcsim hardware/sim/npu_system/build/npu_top_funcsim.v
report_utilization -file hardware/sim/npu_system/build/npu_top_util_synth.rpt
set w [get_msg_config -count -severity {CRITICAL WARNING}]
puts "NETLIST written, critical warnings: $w"
