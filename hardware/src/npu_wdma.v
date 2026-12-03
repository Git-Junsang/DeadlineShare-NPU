`timescale 1ns / 1ps

// npu_wdma.v - weight DMA. FC1 -> FC2 -> FC3 행을 차례로 읽는다
// slot을 잡은 사이클에 DDR 읽기를 요청하므로 읽은 데이터는 할당 순서대로 온다
//   행 주소   = 레이어 시작 주소 + 행 x (beat x 32 B)
//   bias 번호 = 레이어 bias 시작 번호 + 행
// 레이어 사이에 쉬지 않고 다음 레이어 행을 미리 읽는다. n_out은 개수(1..2048)
module npu_wdma #(
    parameter AW         = 32,
    parameter LAYER_W    = 2,
    parameter OUT_IDX_W  = 11,
    parameter SHIFT_W    = 6,
    parameter BEAT_CNT_W = 7,
    parameter BIAS_AW    = 12,
    parameter NLAYER     = 3
) (
    input                               i_clk,
    input                               i_rstn,
    input                               i_start,
    output reg                          o_busy,

    input      [NLAYER*AW-1:0]          i_waddr,
    input      [NLAYER*(OUT_IDX_W+1)-1:0] i_nout,
    input      [NLAYER*BEAT_CNT_W-1:0]  i_beats,
    input      [NLAYER*SHIFT_W-1:0]     i_shift,
    input      [NLAYER*BIAS_AW-1:0]     i_bias_idx,

    // wbuf_ring 할당
    input                               i_can_alloc,
    output                              o_alloc,
    output     [LAYER_W-1:0]            o_alloc_layer,
    output     [OUT_IDX_W-1:0]          o_alloc_out,
    output     [SHIFT_W-1:0]            o_alloc_shift,
    output     [BEAT_CNT_W-1:0]         o_alloc_beats,
    output     [BIAS_AW-1:0]            o_alloc_bias_idx,

    // npu_axi_rd 요청
    output                              o_req_valid,
    input                               i_req_ready,
    output     [AW-1:0]                 o_req_addr,
    output     [6:0]                    o_req_beats
);

    reg [LAYER_W-1:0]   layer;
    reg [OUT_IDX_W-1:0] row;
    reg [AW-1:0]        addr;

    wire [OUT_IDX_W:0]    nout_l  = i_nout[layer*(OUT_IDX_W+1) +: (OUT_IDX_W+1)];
    wire [BEAT_CNT_W-1:0] beats_l = i_beats[layer*BEAT_CNT_W +: BEAT_CNT_W];

    assign o_req_valid      = o_busy && i_can_alloc;
    assign o_alloc          = o_req_valid && i_req_ready;
    assign o_req_addr       = addr;
    assign o_req_beats      = beats_l;
    assign o_alloc_layer    = layer;
    assign o_alloc_out      = row;
    assign o_alloc_shift    = i_shift[layer*SHIFT_W +: SHIFT_W];
    assign o_alloc_beats    = beats_l;
    assign o_alloc_bias_idx = i_bias_idx[layer*BIAS_AW +: BIAS_AW] + row;

    wire last_row = ({1'b0, row} == nout_l - 1'b1);

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_busy <= 1'b0;
            layer  <= 'd0;
            row    <= 'd0;
            addr   <= 'd0;
        end else if (i_start && !o_busy) begin
            o_busy <= 1'b1;
            layer  <= 'd0;
            row    <= 'd0;
            addr   <= i_waddr[0 +: AW];
        end else if (o_alloc) begin
            if (last_row) begin
                row <= 'd0;
                if (layer == NLAYER - 1) begin
                    o_busy <= 1'b0;
                end else begin
                    layer <= layer + 1'b1;
                    addr  <= i_waddr[(layer + 1) * AW +: AW];
                end
            end else begin
                row  <= row + 1'b1;
                addr <= addr + ({{(AW-BEAT_CNT_W){1'b0}}, beats_l} << 5);
            end
        end
    end

endmodule
