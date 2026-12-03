# 합성 시험 두 가지 (out-of-context)
#   cd hardware/sim/buffer_exp/build
#   vivado -mode batch -nojournal -nolog -source ../scripts/synth_trials.tcl
# 결과: hardware/sim/buffer_exp/results/synth/
#   1. mac 파이프라인: tim_/util_mac_trial_orig.txt, tim_/util_mac_trial_pipe3.txt
#   2. 버퍼 입출력 지연 2 ns: tim_io_abuf.txt, tim_io_wbuf_ring.txt

set exp  [file normalize [file join [file dirname [info script]] ..]]
set hw   [file normalize [file join $exp .. ..]]
set out  [file join $exp results synth]
file mkdir $out

# 1. mac.v와 레지스터 3단을 추가한 것
foreach top {mac_trial_orig mac_trial_pipe3} {
    read_verilog [list $hw/src/mac.v $hw/src/mul.v $exp/rtl/mac_pipe_trial.v]
    synth_design -top $top -part xc7a200tfbg484-2 -mode out_of_context
    create_clock -period 10.000 -name clk [get_ports i_clk]
    report_utilization    -file [file join $out util_$top.txt]
    report_timing_summary -file [file join $out tim_$top.txt]
    close_project
}

# 2. 버퍼에 입출력 지연 2 ns를 준 타이밍
foreach top {abuf wbuf_ring} {
    read_verilog [list $hw/src/abuf.v $hw/src/bias_table.v $hw/src/wbuf_ring.v]
    synth_design -top $top -part xc7a200tfbg484-2 -mode out_of_context
    create_clock -period 10.000 -name clk [get_ports i_clk]
    set_input_delay  -clock clk 2.0 [get_ports -filter {DIRECTION == IN && NAME != i_clk}]
    set_output_delay -clock clk 2.0 [all_outputs]
    report_timing_summary -file [file join $out tim_io_$top.txt]
    close_project
}
