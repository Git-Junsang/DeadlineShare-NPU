`timescale 1ns / 1ps

// bias_table.v - INT32 bias 표
// reset 뒤 DDR의 bias 영역에서 한 번 채운다
// 256비트 한 줄에 bias 8개, bias k = [32k +: 32] (ddr3_bias/*.hex와 같은 배치)
// 기본 4,096개 = 512줄 (RAMB36 4개)
// M_big: FC1 0..2047, FC2 2048..2559, FC3 2560..2569 (0..321줄)
// 읽기 지연 2사이클 (BRAM, lane 선택)
module bias_table #(
    parameter ACC_W  = 32,
    parameter LINE_W = 256,
    parameter AW     = 12,   // bias 번호 폭
    // 파생값, 덮어쓰지 않는다
    parameter LANE_W = $clog2(LINE_W / ACC_W)
) (
    input                     i_clk,
    input                     i_rstn,

    // 쓰기, 사이클당 한 줄
    input                     i_wr_valid,
    input      [AW-LANE_W-1:0] i_wr_line,
    input      [LINE_W-1:0]   i_wr_data,

    // 읽기
    input                     i_rd_en,
    input      [AW-1:0]       i_rd_idx,
    output reg                o_rd_valid,
    output reg signed [ACC_W-1:0] o_rd_bias
);

    localparam DEPTH  = 1 << (AW - LANE_W);   // 줄 수

    reg [LINE_W-1:0] mem [0:DEPTH-1];
    reg [LINE_W-1:0] line_q;
    reg [LANE_W-1:0] lane_q;
    reg              v_q;

    always @(posedge i_clk) begin
        if (i_wr_valid)
            mem[i_wr_line] <= i_wr_data;
        if (i_rd_en)
            line_q <= mem[i_rd_idx[AW-1:LANE_W]];
    end

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            lane_q     <= 'd0;
            v_q        <= 1'b0;
            o_rd_valid <= 1'b0;
            o_rd_bias  <= 'sd0;
        end else begin
            v_q        <= i_rd_en;
            if (i_rd_en)
                lane_q <= i_rd_idx[LANE_W-1:0];
            o_rd_valid <= v_q;
            if (v_q)
                o_rd_bias <= line_q[lane_q*ACC_W +: ACC_W];
        end
    end

endmodule
