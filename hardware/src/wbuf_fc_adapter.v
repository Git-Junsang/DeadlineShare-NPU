`timescale 1ns / 1ps

// wbuf_fc_adapter.v - wbuf_ring을 fc_engine_stream의 행 버퍼 port 2개에 맞춘다
// head 행은 port head_parity, next 행은 다른 port에 보인다. release로 next가 head가 되어도
// port는 그대로라 엔진이 쓰는 descriptor는 움직이지 않는다
// tile 요청 하나가 ring 읽기 하나가 된다. 다음 사이클부터 유효, 다음 요청까지 유지
// handoff: 엔진은 release 한 사이클 전에 next 행의 tile 0을 요청한다. 요청 port가 head의
// port가 아니면 next 행을 읽는다. release 사이클의 요청도 head가 아직 그대로라 같은 규칙이 맞다
// descriptor는 parity와 함께 레지스터를 거쳐 한 사이클 늦게 보인다 (100 MHz 타이밍: slot mux ->
// 엔진 행 비교 -> abuf 주소). 늦어도 handoff나 WAIT_ROW가 한 사이클 밀릴 뿐이다
// release 다음 사이클의 head port에는 반납된 행이 남으므로 그 사이클만 ready를 0으로 한다
// 조건: release 간격 2사이클 이상 (행당 요청 2개 이상, FC는 최소 8개)
module wbuf_fc_adapter #(
    parameter P          = 64,
    parameter DATA_W     = 8,
    parameter SLOT_WORDS = 32,
    parameter LAYER_W    = 2,
    parameter OUT_IDX_W  = 11,
    parameter TILE_IDX_W = 8,
    parameter ACC_W      = 32,
    parameter SHIFT_W    = 6
) (
    input                         i_clk,
    input                         i_rstn,

    // wbuf_ring 쪽
    input                         i_head_ready,
    input      [LAYER_W-1:0]      i_head_layer,
    input      [OUT_IDX_W-1:0]    i_head_out,
    input signed [ACC_W-1:0]      i_head_bias,
    input      [SHIFT_W-1:0]      i_head_shift,
    input                         i_head_parity,
    input                         i_next_ready,
    input      [LAYER_W-1:0]      i_next_layer,
    input      [OUT_IDX_W-1:0]    i_next_out,
    input signed [ACC_W-1:0]      i_next_bias,
    input      [SHIFT_W-1:0]      i_next_shift,
    input      [P*DATA_W-1:0]     i_rd_data,
    output                        o_rd_en,
    output                        o_rd_next,
    output     [$clog2(SLOT_WORDS)-1:0] o_rd_word,
    output                        o_release,

    // 엔진 -> 어댑터
    input      [1:0]              i_wbuf_release,
    input                         i_wbuf_tile_advance,
    input                         i_wbuf_tile_target_buf,
    input      [TILE_IDX_W-1:0]   i_wbuf_tile_idx,

    // 어댑터 -> 엔진, port 0/1
    output reg                    o_row_ready0,
    output reg [LAYER_W-1:0]      o_layer0,
    output reg [OUT_IDX_W-1:0]    o_out0,
    output reg signed [ACC_W-1:0] o_bias0,
    output reg [SHIFT_W-1:0]      o_shift0,
    output reg                    o_row_ready1,
    output reg [LAYER_W-1:0]      o_layer1,
    output reg [OUT_IDX_W-1:0]    o_out1,
    output reg signed [ACC_W-1:0] o_bias1,
    output reg [SHIFT_W-1:0]      o_shift1,
    output                        o_tile_valid0,
    output                        o_tile_valid1,
    output     [LAYER_W-1:0]      o_tile_layer,
    output     [OUT_IDX_W-1:0]    o_tile_out,
    output     [TILE_IDX_W-1:0]   o_tile_idx,
    output     [P*DATA_W-1:0]     o_tile_data
);

    // 한 사이클 늦춘 head/next descriptor와 parity
    reg                    hp_q;
    reg                    hq_ready, nq_ready;
    reg [LAYER_W-1:0]      hq_layer, nq_layer;
    reg [OUT_IDX_W-1:0]    hq_out, nq_out;
    reg signed [ACC_W-1:0] hq_bias, nq_bias;
    reg [SHIFT_W-1:0]      hq_shift, nq_shift;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            hp_q <= 1'b0;
            hq_ready <= 1'b0; hq_layer <= 'd0; hq_out <= 'd0; hq_bias <= 'sd0; hq_shift <= 'd0;
            nq_ready <= 1'b0; nq_layer <= 'd0; nq_out <= 'd0; nq_bias <= 'sd0; nq_shift <= 'd0;
        end else begin
            hp_q     <= i_head_parity;
            hq_ready <= i_head_ready && !o_release;   // 반납 중인 행 제외
            hq_layer <= i_head_layer;
            hq_out   <= i_head_out;
            hq_bias  <= i_head_bias;
            hq_shift <= i_head_shift;
            nq_ready <= i_next_ready;
            nq_layer <= i_next_layer;
            nq_out   <= i_next_out;
            nq_bias  <= i_next_bias;
            nq_shift <= i_next_shift;
        end
    end

    always @* begin
        if (hp_q == 1'b0) begin
            {o_row_ready0, o_layer0, o_out0, o_bias0, o_shift0} =
                {hq_ready, hq_layer, hq_out, hq_bias, hq_shift};
            {o_row_ready1, o_layer1, o_out1, o_bias1, o_shift1} =
                {nq_ready, nq_layer, nq_out, nq_bias, nq_shift};
        end else begin
            {o_row_ready1, o_layer1, o_out1, o_bias1, o_shift1} =
                {hq_ready, hq_layer, hq_out, hq_bias, hq_shift};
            {o_row_ready0, o_layer0, o_out0, o_bias0, o_shift0} =
                {nq_ready, nq_layer, nq_out, nq_bias, nq_shift};
        end
    end

    // 요청 port가 head의 port가 아니면 next 행
    wire sel_next = (i_wbuf_tile_target_buf != i_head_parity);

    assign o_rd_en   = i_wbuf_tile_advance;
    assign o_rd_next = sel_next;
    assign o_rd_word = i_wbuf_tile_idx[$clog2(SLOT_WORDS)-1:0];
    assign o_release = |i_wbuf_release;

    // 요청 다음 사이클부터 유효, 다음 요청까지 유지
    reg                  tile_valid;
    reg                  tile_port;
    reg [LAYER_W-1:0]    tile_layer;
    reg [OUT_IDX_W-1:0]  tile_out;
    reg [TILE_IDX_W-1:0] tile_idx;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            tile_valid <= 1'b0;
            tile_port  <= 1'b0;
            tile_layer <= 'd0;
            tile_out   <= 'd0;
            tile_idx   <= 'd0;
        end else if (i_wbuf_tile_advance) begin
            tile_valid <= sel_next ? i_next_ready : i_head_ready;
            tile_port  <= i_wbuf_tile_target_buf;
            tile_layer <= sel_next ? i_next_layer : i_head_layer;
            tile_out   <= sel_next ? i_next_out   : i_head_out;
            tile_idx   <= i_wbuf_tile_idx;
        end else if (o_release) begin
            tile_valid <= 1'b0;
        end
    end

    assign o_tile_valid0 = tile_valid && (tile_port == 1'b0);
    assign o_tile_valid1 = tile_valid && (tile_port == 1'b1);
    assign o_tile_layer  = tile_layer;
    assign o_tile_out    = tile_out;
    assign o_tile_idx    = tile_idx;
    assign o_tile_data   = i_rd_data;

endmodule
