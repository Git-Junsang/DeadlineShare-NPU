# MicroBlaze 부팅 시험 (xsim): 블록 디자인(sim = 1) + 펌웨어 ELF + tb_mb_smoke
#   vivado -mode batch -nojournal -source hardware/sim/mb_smoke/run.tcl \
#          -tclargs [-dir <dir>] [-baud 230400]
# 230400은 UART Lite의 최고 속도다. 펌웨어는 baud와 상관없다
# build.tcl처럼 -dir에 공백이 없어야 한다. 로그: hardware/sim/mb_smoke/results/
set root [file normalize [file join [file dirname [info script]] .. .. ..]]
set opt(-dir)  /tmp/dsnpu_mbsim
set opt(-baud) 230400
foreach {k v} $argv { set opt($k) $v }
if {[regexp {[ \u0080-￿]} $opt(-dir)]} { error "dir has spaces or non-ASCII: $opt(-dir)" }
if {[file exists $opt(-dir)] && [llength [glob -nocomplain -directory $opt(-dir) *]]} {
    if {![file exists [file join $opt(-dir) proj mbsim.xpr]]} { error "$opt(-dir) is not an mbsim dir" }
    file delete -force [file join $opt(-dir) proj] [file join $opt(-dir) in]
}
set src [file join $root hardware src]
set rtl [list mul.v mac.v qaunt.v argmax10.v mac_fsm.v bias_table.v wbuf_ring.v wbuf_fc_adapter.v \
              abuf.v npu_axi_rd.v npu_wdma.v npu_idma.v npu_core.v npu_top.v board_led.v]
file mkdir $opt(-dir)/in
foreach f $rtl { file copy [file join $src $f] $opt(-dir)/in/$f }
file copy [file join $root hardware sim mb_smoke tb_mb_smoke.v] $opt(-dir)/in/tb_mb_smoke.v
file copy [file join $root software firmware_develop build fw.elf] $opt(-dir)/in/fw.elf

create_project mbsim $opt(-dir)/proj -part xc7a200tfbg484-2
set_property target_language Verilog [current_project]
add_files [lmap f $rtl {file join $opt(-dir) in $f}]
update_compile_order -fileset sources_1
source [file join $root hardware vivado bd_system.tcl]
create_system "" $opt(-baud) 1
set bd [get_files system.bd]
generate_target all $bd
make_wrapper -files $bd -top
add_files -norecurse [file join $opt(-dir) proj mbsim.gen sources_1 bd system hdl system_wrapper.v]
set_property top system_wrapper [current_fileset]

foreach fs {sources_1 sim_1} {
    add_files -fileset $fs -norecurse $opt(-dir)/in/fw.elf
    set e [get_files -of_objects [get_filesets $fs] fw.elf]
    set_property SCOPED_TO_REF system $e
    set_property SCOPED_TO_CELLS {microblaze_0} $e
}
add_files -fileset sim_1 -norecurse $opt(-dir)/in/tb_mb_smoke.v
set_property top tb_mb_smoke [get_filesets sim_1]
set_property generic "BAUD=$opt(-baud)" [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]
update_compile_order -fileset sim_1
launch_simulation
set log [file join $opt(-dir) proj mbsim.sim sim_1 behav xsim simulate.log]
set fh [open $log]; set txt [read $fh]; close $fh
foreach line [split $txt \n] { if {[regexp {^(ok|ERROR|SUMMARY|tb_mb_smoke)} $line]} { puts "MBSIM $line" } }
file mkdir [file join $root hardware sim mb_smoke results]
file copy -force $log [file join $root hardware sim mb_smoke results simulate.log]
