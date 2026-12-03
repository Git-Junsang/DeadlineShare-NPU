## ALINX AX7203B (XC7A200T-2FBG484I). 핀: documents/manual/AX7A200_User_Manual.pdf
## DDR3와 200 MHz 클록(R4/T4) 핀은 MIG가 정한다 (mig_ax7203b.prj)

## USB-UART CP2102 (매뉴얼 3.8). UART_rxd가 FPGA 입력
set_property -dict {PACKAGE_PIN L14 IOSTANDARD LVCMOS33} [get_ports UART_rxd]
set_property -dict {PACKAGE_PIN L15 IOSTANDARD LVCMOS33} [get_ports UART_txd]

## RESET 버튼, active low (매뉴얼 3.13)
set_property -dict {PACKAGE_PIN F15 IOSTANDARD LVCMOS33} [get_ports rst_n]

## led_calib: 코어 보드 LED1 (bank 34 1.5 V, high = 켜짐), MIG calibration 완료
## led_busy_n: 캐리어 보드 LED1 (low = 켜짐), batch 실행 중
set_property -dict {PACKAGE_PIN W5  IOSTANDARD LVCMOS15} [get_ports led_calib]
set_property -dict {PACKAGE_PIN L13 IOSTANDARD LVCMOS33} [get_ports led_busy_n]

set_false_path -to [get_ports {led_calib led_busy_n UART_txd}]
set_false_path -from [get_ports {rst_n UART_rxd}]

## 비트스트림 설정
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
