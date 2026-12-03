`timescale 1ns / 1ps
// board_led.v - AX7203B LED. core LED는 high, carrier LED는 low에서 켜진다
module board_led (
    input  i_calib_done,
    input  i_npu_busy,
    output o_led_calib,
    output o_led_busy_n
);
    assign o_led_calib  = i_calib_done;
    assign o_led_busy_n = ~i_npu_busy;
endmodule
