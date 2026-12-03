# 버퍼와 엔진을 하나씩 합성(out-of-context): 자원과 합성 후 타이밍
#   cd hardware/sim/buffer_exp/build
#   vivado -mode batch -nojournal -nolog -source ../scripts/synth_ooc.tcl
# 결과: hardware/sim/buffer_exp/results/synth/{util,tim}_<top>.txt
# 제약은 i_clk 100 MHz뿐이다

set exp  [file normalize [file join [file dirname [info script]] ..]]
set hw   [file normalize [file join $exp .. ..]]
set out  [file join $exp results synth]
file mkdir $out

set files [list \
    $hw/src/bias_table.v $hw/src/wbuf_ring.v $hw/src/abuf.v $hw/src/wbuf_fc_adapter.v \
    $exp/rtl/fc_engine_pipe.v \
    $hw/src/mac_fsm.v $hw/src/mac.v $hw/src/mul.v $hw/src/qaunt.v $hw/src/argmax10.v]

foreach top {wbuf_ring abuf wbuf_fc_adapter fc_engine_stream fc_engine_pipe} {
    read_verilog $files
    synth_design -top $top -part xc7a200tfbg484-2 -mode out_of_context
    create_clock -period 10.000 -name clk [get_ports i_clk]
    report_utilization     -file [file join $out util_$top.txt]
    report_timing_summary  -file [file join $out tim_$top.txt]
    close_project
}
