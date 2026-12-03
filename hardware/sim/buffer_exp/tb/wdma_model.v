`timescale 1ns / 1ps

// wdma_model - 가중치 DMA 모델 (시뮬레이션 전용)
// batch(pass)마다 FC1 -> FC2 -> FC3 행을 차례로 읽는다
// 행마다 wbuf_ring slot을 잡고 같은 사이클에 DDR 읽기를 요청한다
// pass p는 p < i_pass_allow일 때 시작한다. i_xpf=1이면 slot이 비는 대로 시작한다
module wdma_model #(
    parameter AW = 17
) (
    input                         i_clk,
    input                         i_rstn,
    input      [31:0]             i_npass,
    input      [31:0]             i_pass_allow,
    input                         i_xpf,
    input      [5:0]              i_shift0, i_shift1, i_shift2,

    // wbuf_ring 할당
    input                         i_can_alloc,
    output                        o_alloc,
    output     [1:0]              o_alloc_layer,
    output     [10:0]             o_alloc_out,
    output     [5:0]              o_alloc_shift,
    output     [6:0]              o_alloc_beats,
    output     [11:0]             o_alloc_bias_idx,

    // DDR 모델
    output                        o_req_valid,
    output     [AW-1:0]           o_req_addr,
    output     [7:0]              o_req_len,
    input                         i_req_ready,

    // 읽을 행이 있는데 빈 slot이 없는 사이클 수
    output reg [63:0]             o_blocked_cycles
);
    // M_big 배치: 행 수, 행 간격(32 B beat), 시작 beat, bias table 시작 번호
    function [31:0] n_rows;  input [1:0] l; n_rows  = (l == 0) ? 2048 : (l == 1) ? 512   : 10;    endfunction
    function [31:0] stride;  input [1:0] l; stride  = (l == 0) ? 25   : (l == 1) ? 64    : 16;    endfunction
    function [31:0] base;    input [1:0] l; base    = (l == 0) ? 0    : (l == 1) ? 51200 : 83968; endfunction
    function [31:0] bbase;   input [1:0] l; bbase   = (l == 0) ? 0    : (l == 1) ? 2048  : 2560;  endfunction

    reg [31:0] pass;
    reg [1:0]  layer;
    reg [10:0] row;
    wire have_next = (pass < i_npass) && (i_xpf ? 1'b1 : (pass < i_pass_allow));
    wire go        = have_next && i_can_alloc && i_req_ready;

    assign o_alloc          = go;
    assign o_alloc_layer    = layer;
    assign o_alloc_out      = row;
    assign o_alloc_shift    = (layer == 0) ? i_shift0 : (layer == 1) ? i_shift1 : i_shift2;
    assign o_alloc_beats    = stride(layer);
    assign o_alloc_bias_idx = bbase(layer) + row;
    assign o_req_valid      = go;
    assign o_req_addr       = base(layer) + row * stride(layer);
    assign o_req_len        = stride(layer);

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            pass <= 0; layer <= 0; row <= 0;
            o_blocked_cycles <= 0;
        end else begin
            if (have_next && !i_can_alloc)
                o_blocked_cycles <= o_blocked_cycles + 1;
            if (go) begin
                if (row == n_rows(layer) - 1) begin
                    row <= 0;
                    if (layer == 2) begin
                        layer <= 0;
                        pass  <= pass + 1;
                    end else begin
                        layer <= layer + 1;
                    end
                end else begin
                    row <= row + 1;
                end
            end
        end
    end
endmodule
