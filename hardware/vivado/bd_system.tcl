# 블록 디자인 system: MicroBlaze + MIG DDR3 + UART Lite + npu_top
#   SYS_CLK 200 MHz -> MIG -> ui_clk 100 MHz (모든 블록이 이 클록을 쓴다)
#   rst_n -> MIG sys_rst (active low)
#   MicroBlaze M_AXI_DP, npu_top m_axi -> SmartConnect -> DDR, UART Lite, npu_top CSR
# 주소 (software/firmware_develop/src/board.h와 같아야 한다)
#   LMB 0x0000_0000 128K, UART 0x4060_0000, NPU CSR 0x44A0_0000, DDR 0x8000_0000 1G
# MicroBlaze 옵션은 펌웨어 Makefile의 MBFLAGS와 같아야 한다
# sim = 1은 부팅 시험(hardware/sim/mb_smoke)용
#   MIG 대신 64 KiB AXI BRAM을 쓰고 clk, resetn, calib은 테스트벤치가 준다
proc create_system {mig_prj {baud 115200} {sim 0}} {
    create_bd_design system

    # 외부 포트
    create_bd_intf_port -mode Master -vlnv xilinx.com:interface:uart_rtl:1.0 UART
    create_bd_port -dir O led_calib
    create_bd_port -dir O led_busy_n
    set rst [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ui]
    if {$sim} {
        set clkp [create_bd_port -dir I -type clk clk]
        set_property CONFIG.FREQ_HZ 100000000 $clkp
        set rstp [create_bd_port -dir I -type rst resetn]
        set_property CONFIG.POLARITY ACTIVE_LOW $rstp
        create_bd_port -dir I calib
        set clk [get_bd_ports clk]
        set calib [get_bd_ports calib]
        connect_bd_net $clk [get_bd_pins rst_ui/slowest_sync_clk]
        connect_bd_net $rstp [get_bd_pins rst_ui/ext_reset_in]
        set ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_bram_ctrl:4.1 ddr_bram_ctrl]
        set_property -dict [list CONFIG.SINGLE_PORT_BRAM {1} CONFIG.DATA_WIDTH {32} CONFIG.PROTOCOL {AXI4}] $ddr
        set ddrm [create_bd_cell -type ip -vlnv xilinx.com:ip:blk_mem_gen:8.4 ddr_bram]
        set_property -dict [list CONFIG.Memory_Type {Single_Port_RAM} CONFIG.use_bram_block {BRAM_Controller}] $ddrm
        connect_bd_intf_net [get_bd_intf_pins ddr_bram_ctrl/BRAM_PORTA] [get_bd_intf_pins ddr_bram/BRAM_PORTA]
        set ddr_axi [get_bd_intf_pins ddr_bram_ctrl/S_AXI]
        set ddr_seg ddr_bram_ctrl/S_AXI/*
        set ddr_range 64K
    } else {
        create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddrx_rtl:1.0 DDR3
        set sysclk [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 SYS_CLK]
        set_property CONFIG.FREQ_HZ 200000000 $sysclk
        set rst_n [create_bd_port -dir I -type rst rst_n]
        set_property CONFIG.POLARITY ACTIVE_LOW $rst_n

        # MIG
        set mig [create_bd_cell -type ip -vlnv xilinx.com:ip:mig_7series:4.2 mig_0]
        set mig_dir [get_property IP_DIR [get_ips [get_property CONFIG.Component_Name $mig]]]
        file copy -force $mig_prj [file join $mig_dir mig_a.prj]
        set_property -dict [list CONFIG.BOARD_MIG_PARAM {Custom} CONFIG.RESET_BOARD_INTERFACE {Custom} \
                                 CONFIG.MIG_DONT_TOUCH_PARAM {Custom} CONFIG.XML_INPUT_FILE {mig_a.prj}] $mig
        connect_bd_intf_net [get_bd_intf_ports DDR3] [get_bd_intf_pins mig_0/DDR3]
        connect_bd_intf_net [get_bd_intf_ports SYS_CLK] [get_bd_intf_pins mig_0/SYS_CLK]
        connect_bd_net [get_bd_ports rst_n] [get_bd_pins mig_0/sys_rst]
        set clk [get_bd_pins mig_0/ui_clk]
        set calib [get_bd_pins mig_0/init_calib_complete]

        # reset
        connect_bd_net $clk [get_bd_pins rst_ui/slowest_sync_clk]
        connect_bd_net [get_bd_pins mig_0/ui_clk_sync_rst] [get_bd_pins rst_ui/ext_reset_in]
        connect_bd_net [get_bd_pins mig_0/mmcm_locked] [get_bd_pins rst_ui/dcm_locked]
        set ddr_axi [get_bd_intf_pins mig_0/S_AXI]
        set ddr_seg mig_0/memmap/*
        set ddr_range 1G
    }

    # MicroBlaze, LMB, 디버그
    set mb [create_bd_cell -type ip -vlnv xilinx.com:ip:microblaze:11.0 microblaze_0]
    set_property -dict [list CONFIG.C_USE_BARREL {1} CONFIG.C_USE_PCMP_INSTR {1} \
        CONFIG.C_USE_HW_MUL {1} CONFIG.C_USE_DIV {1} CONFIG.C_D_AXI {1} CONFIG.C_D_LMB {1} \
        CONFIG.C_I_LMB {1} CONFIG.C_DEBUG_ENABLED {1} CONFIG.C_USE_ICACHE {0} \
        CONFIG.C_USE_DCACHE {0}] $mb
    foreach n {dlmb ilmb} {
        create_bd_cell -type ip -vlnv xilinx.com:ip:lmb_v10:3.0 ${n}_v10
        create_bd_cell -type ip -vlnv xilinx.com:ip:lmb_bram_if_cntlr:4.0 ${n}_cntlr
        connect_bd_net $clk [get_bd_pins ${n}_v10/LMB_Clk] [get_bd_pins ${n}_cntlr/LMB_Clk]
        connect_bd_net [get_bd_pins rst_ui/bus_struct_reset] [get_bd_pins ${n}_v10/SYS_Rst] \
                       [get_bd_pins ${n}_cntlr/LMB_Rst]
        connect_bd_intf_net [get_bd_intf_pins ${n}_v10/LMB_Sl_0] [get_bd_intf_pins ${n}_cntlr/SLMB]
    }
    connect_bd_intf_net [get_bd_intf_pins microblaze_0/DLMB] [get_bd_intf_pins dlmb_v10/LMB_M]
    connect_bd_intf_net [get_bd_intf_pins microblaze_0/ILMB] [get_bd_intf_pins ilmb_v10/LMB_M]
    set bram [create_bd_cell -type ip -vlnv xilinx.com:ip:blk_mem_gen:8.4 lmb_bram]
    set_property -dict [list CONFIG.Memory_Type {True_Dual_Port_RAM} \
                             CONFIG.use_bram_block {BRAM_Controller}] $bram
    connect_bd_intf_net [get_bd_intf_pins dlmb_cntlr/BRAM_PORT] [get_bd_intf_pins lmb_bram/BRAM_PORTA]
    connect_bd_intf_net [get_bd_intf_pins ilmb_cntlr/BRAM_PORT] [get_bd_intf_pins lmb_bram/BRAM_PORTB]
    create_bd_cell -type ip -vlnv xilinx.com:ip:mdm:3.2 mdm_0
    connect_bd_intf_net [get_bd_intf_pins mdm_0/MBDEBUG_0] [get_bd_intf_pins microblaze_0/DEBUG]
    connect_bd_net [get_bd_pins mdm_0/Debug_SYS_Rst] [get_bd_pins rst_ui/mb_debug_sys_rst]
    connect_bd_net $clk [get_bd_pins microblaze_0/Clk]
    connect_bd_net [get_bd_pins rst_ui/mb_reset] [get_bd_pins microblaze_0/Reset]

    # 주변 장치
    set uart [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_uartlite:2.0 uart_0]
    set_property -dict [list CONFIG.C_BAUDRATE $baud CONFIG.C_DATA_BITS {8} CONFIG.C_USE_PARITY {0}] $uart
    connect_bd_intf_net [get_bd_intf_ports UART] [get_bd_intf_pins uart_0/UART]

    create_bd_cell -type module -reference npu_top npu_0
    # AXI 종류는 포트에서 정해진다
    # m_axi = AXI4 읽기 전용 256-bit(ID 없음), s_axi = AXI4-Lite 32-bit
    connect_bd_net $calib [get_bd_pins npu_0/i_calib_done]

    create_bd_cell -type module -reference board_led led_0
    connect_bd_net $calib [get_bd_pins led_0/i_calib_done]
    connect_bd_net [get_bd_pins npu_0/o_busy] [get_bd_pins led_0/i_npu_busy]
    connect_bd_net [get_bd_pins led_0/o_led_calib] [get_bd_ports led_calib]
    connect_bd_net [get_bd_pins led_0/o_led_busy_n] [get_bd_ports led_busy_n]

    set sc [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_sc]
    set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI {3}] $sc
    connect_bd_intf_net [get_bd_intf_pins microblaze_0/M_AXI_DP] [get_bd_intf_pins axi_sc/S00_AXI]
    connect_bd_intf_net [get_bd_intf_pins npu_0/m_axi] [get_bd_intf_pins axi_sc/S01_AXI]
    connect_bd_intf_net [get_bd_intf_pins axi_sc/M00_AXI] $ddr_axi
    connect_bd_intf_net [get_bd_intf_pins axi_sc/M01_AXI] [get_bd_intf_pins uart_0/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins axi_sc/M02_AXI] [get_bd_intf_pins npu_0/s_axi]

    connect_bd_net $clk [get_bd_pins axi_sc/aclk] [get_bd_pins uart_0/s_axi_aclk] [get_bd_pins npu_0/aclk]
    connect_bd_net [get_bd_pins rst_ui/peripheral_aresetn] [get_bd_pins axi_sc/aresetn] \
        [get_bd_pins uart_0/s_axi_aresetn] [get_bd_pins npu_0/aresetn]
    if {$sim} {
        connect_bd_net $clk [get_bd_pins ddr_bram_ctrl/s_axi_aclk]
        connect_bd_net [get_bd_pins rst_ui/peripheral_aresetn] [get_bd_pins ddr_bram_ctrl/s_axi_aresetn]
    } else {
        connect_bd_net [get_bd_pins rst_ui/peripheral_aresetn] [get_bd_pins mig_0/aresetn]
    }

    # 주소
    set mbd [get_bd_addr_spaces microblaze_0/Data]
    assign_bd_address -target_address_space $mbd -offset 0x00000000 -range 128K [get_bd_addr_segs dlmb_cntlr/SLMB/Mem]
    assign_bd_address -target_address_space [get_bd_addr_spaces microblaze_0/Instruction] \
        -offset 0x00000000 -range 128K [get_bd_addr_segs ilmb_cntlr/SLMB/Mem]
    assign_bd_address -target_address_space $mbd -offset 0x40600000 -range 64K [get_bd_addr_segs uart_0/S_AXI/Reg]
    assign_bd_address -target_address_space $mbd -offset 0x44A00000 -range 64K [get_bd_addr_segs npu_0/s_axi/*]
    assign_bd_address -target_address_space $mbd -offset 0x80000000 -range $ddr_range [get_bd_addr_segs $ddr_seg]
    set npm [get_bd_addr_spaces npu_0/m_axi]
    assign_bd_address -target_address_space $npm -offset 0x80000000 -range $ddr_range [get_bd_addr_segs $ddr_seg]
    # NPU는 DDR만 읽는다
    foreach seg [list [get_bd_addr_segs uart_0/S_AXI/Reg] [get_bd_addr_segs npu_0/s_axi/*]] {
        assign_bd_address -target_address_space $npm $seg
        exclude_bd_addr_seg -target_address_space $npm $seg
    }

    validate_bd_design
    save_bd_design
}
