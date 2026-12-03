# 보드 빌드: 블록 디자인, 합성, 구현, 비트스트림
#   vivado -mode batch -nojournal -source hardware/vivado/build.tcl -tclargs \
#          [-dir <project dir>] [-elf <firmware ELF>] [-jobs N] [-stop bd|synth|impl] [-baud 115200]
# -dir에 공백이나 한글이 있으면 MIG와 IP 생성이 실패한다 (기본 /tmp/dsnpu_vivado)
# 결과: hardware/vivado/out/ (system.bit, system.mmi, system.xsa, fw.elf)
#       hardware/syn&imp/ (system_*.rpt: 자원, 타이밍, 전력)
# 펌웨어를 먼저 빌드한다: make -C software/firmware_develop mb
set root [file normalize [file join [file dirname [info script]] .. ..]]
set opt(-dir)  /tmp/dsnpu_vivado
set opt(-elf)  [file join $root software firmware_develop build fw.elf]
set opt(-jobs) 4
set opt(-stop) bit
set opt(-baud) 115200
foreach {k v} $argv { set opt($k) $v }
if {[regexp {[ \u0080-￿]} $opt(-dir)]} { error "project dir has spaces or non-ASCII: $opt(-dir)" }

set src [file join $root hardware src]
set rtl [list mul.v mac.v qaunt.v argmax10.v mac_fsm.v bias_table.v wbuf_ring.v wbuf_fc_adapter.v \
              abuf.v npu_axi_rd.v npu_wdma.v npu_idma.v npu_core.v npu_top.v board_led.v]

# 이 스크립트가 만든 폴더일 때만 지우고 다시 쓴다
if {[file exists $opt(-dir)] && [llength [glob -nocomplain -directory $opt(-dir) *]]} {
    if {![file exists [file join $opt(-dir) proj dsnpu.xpr]]} { error "$opt(-dir) is not a dsnpu build dir" }
    file delete -force [file join $opt(-dir) proj] [file join $opt(-dir) in]
}
file mkdir $opt(-dir)/in
foreach f $rtl { file copy [file join $src $f] $opt(-dir)/in/$f }
file copy [file join $root hardware constraints ax7203b.xdc] $opt(-dir)/in/ax7203b.xdc
file copy [file join $root hardware constraints mig_ax7203b.prj] $opt(-dir)/in/mig_ax7203b.prj

create_project dsnpu $opt(-dir)/proj -part xc7a200tfbg484-2
set_property target_language Verilog [current_project]
add_files [lmap f $rtl {file join $opt(-dir) in $f}]
add_files -fileset constrs_1 $opt(-dir)/in/ax7203b.xdc
update_compile_order -fileset sources_1

source [file join $root hardware vivado bd_system.tcl]
create_system $opt(-dir)/in/mig_ax7203b.prj $opt(-baud)
set bd [get_files system.bd]
generate_target all $bd
make_wrapper -files $bd -top
add_files -norecurse [file join $opt(-dir) proj dsnpu.gen sources_1 bd system hdl system_wrapper.v]
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

set out [file join $root hardware vivado out]
file mkdir $out
if {[file exists $opt(-elf)]} {
    file copy -force $opt(-elf) $opt(-dir)/in/fw.elf
    add_files -norecurse $opt(-dir)/in/fw.elf
    set_property SCOPED_TO_REF system [get_files fw.elf]
    set_property SCOPED_TO_CELLS {microblaze_0} [get_files fw.elf]
    file copy -force $opt(-elf) $out/fw.elf
    puts "INFO: firmware $opt(-elf) goes into the LMB BRAM"
} else {
    puts "WARNING: no firmware ELF ($opt(-elf)); the bitstream will have an empty LMB"
}
if {$opt(-stop) eq "bd"} { return }

launch_runs synth_1 -jobs $opt(-jobs)
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { error "synthesis failed" }
if {$opt(-stop) eq "synth"} {
    open_run synth_1
    report_utilization -file [file join $root hardware syn&imp system_utilization_synth.rpt]
    return
}

launch_runs impl_1 -to_step write_bitstream -jobs $opt(-jobs)
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { error "implementation failed" }
open_run impl_1
set rep [file join $root hardware syn&imp]
report_utilization    -file [file join $rep system_utilization_placed.rpt]
report_utilization -hierarchical -hierarchical_depth 3 -file [file join $rep system_utilization_hier.rpt]
report_timing_summary -max_paths 10 -file [file join $rep system_timing_summary_routed.rpt]
report_power          -file [file join $rep system_power_routed.rpt]
set impl_dir [get_property DIRECTORY [get_runs impl_1]]
file copy -force [file join $impl_dir system_wrapper.bit] $out/system.bit
foreach m [glob -nocomplain [file join $impl_dir *.mmi]] { file copy -force $m $out/system.mmi }
write_hw_platform -fixed -include_bit -force -file $out/system.xsa
puts "INFO: bitstream $out/system.bit"
