# JTAG으로 AX7203B에 system.bit(펌웨어 포함)를 올린다
#   vivado -mode batch -nojournal -source hardware/vivado/program.tcl [-tclargs <bit file>]
set root [file normalize [file join [file dirname [info script]] .. ..]]
set bit [expr {[llength $argv] ? [lindex $argv 0] : [file join $root hardware vivado out system.bit]}]
open_hw_manager
connect_hw_server
open_hw_target
set dev [lindex [get_hw_devices xc7a200t*] 0]
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
puts "INFO: programmed $bit"
close_hw_manager
