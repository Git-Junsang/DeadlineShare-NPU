`timescale 1ns / 1ps

// abuf.v - activation 버퍼. P-lane 워드, byte 단위 쓰기
//   buf 0 : 입력 이미지, IN0/IN1 두 벌. i_in_sel은 batch 동안 고정
//   buf 1 : FC1 출력 H1
//   buf 2 : FC2 출력 H2, 입력 자리에 겹쳐 쓴다
//   buf 3 : FC3 logit, 같은 입력 자리의 H2 뒤
// 입력은 FC1만 읽으므로 겹쳐 써도 된다. 조건: W_H2 + W_LG <= W_IN
// 깊이 = MAX_BATCH * (2*W_IN + W_H1) = 928 워드(P=64) -> RAMB36 16개
// 레이어 L은 buf L을 읽는다.  addr = base(buf, in_sel) + batch * stride + tile
// 읽기: 다음 사이클부터 유효, 다음 요청까지 유지
// 쓰기: 엔진 결과(1 B, 우선, 역압 없음) 또는 입력 워드. 결과를 쓰는 사이클은 o_ld_ready = 0
module abuf #(
    parameter P           = 64,
    parameter DATA_W      = 8,
    parameter MAX_BATCH   = 16,
    parameter BATCH_IDX_W = 4,
    parameter LAYER_W     = 2,
    parameter OUT_IDX_W   = 11,
    parameter TILE_IDX_W  = 8,
    parameter W_IN        = (784  + P - 1) / P,   // 이미지당 워드 수
    parameter W_H1        = (2048 + P - 1) / P,
    parameter W_H2        = (512  + P - 1) / P,
    parameter W_LG        = (10   + P - 1) / P,
    parameter AW          = $clog2(MAX_BATCH * (2 * W_IN + W_H1))
) (
    input                         i_clk,
    input                         i_rstn,
    input                         i_in_sel,

    // 엔진 읽기
    input                         i_rd_en,
    input      [LAYER_W-1:0]      i_rd_layer,
    input      [BATCH_IDX_W-1:0]  i_rd_batch,
    input      [TILE_IDX_W-1:0]   i_rd_tile,
    output reg                    o_rd_valid,
    output reg [LAYER_W-1:0]      o_rd_layer,
    output reg [BATCH_IDX_W-1:0]  o_rd_batch,
    output reg [TILE_IDX_W-1:0]   o_rd_tile,
    output reg [P*DATA_W-1:0]     o_rd_data,

    // 엔진 결과 쓰기 (1 B). i_res_buf = layer + 1
    input                         i_res_valid,
    input      [LAYER_W-1:0]      i_res_buf,
    input      [BATCH_IDX_W-1:0]  i_res_batch,
    input      [OUT_IDX_W-1:0]    i_res_out,
    input      [DATA_W-1:0]       i_res_data,

    // 입력 이미지 쓰기 (워드). o_ld_ready=0이면 값을 유지하고 기다린다
    input                         i_ld_valid,
    input                         i_ld_sel,   // IN0/IN1
    input      [BATCH_IDX_W-1:0]  i_ld_batch,
    input      [TILE_IDX_W-1:0]   i_ld_tile,
    input      [P*DATA_W-1:0]     i_ld_data,
    output                        o_ld_ready
);

    localparam WORD_W   = P * DATA_W;
    localparam LANE_W   = $clog2(P);
    localparam BASE_IN0 = 0;
    localparam BASE_IN1 = BASE_IN0 + MAX_BATCH * W_IN;
    localparam BASE_H1  = BASE_IN1 + MAX_BATCH * W_IN;
    localparam DEPTH    = BASE_H1  + MAX_BATCH * W_H1;

    // tile 0의 주소를 상수 표로 만들어 곱셈 없이 표 읽기 + 덧셈 한 번으로 구한다
    // 같은 사이클에 BRAM 주소로 들어가기 때문이다
    // initial 배열을 함수 안에서 읽으면 Vivado 2026.1이 두 번째 호출(결과 쓰기 주소)의 구동을
    // 빠뜨린다. xsim에서는 드러나지 않으므로 generate로 만든다
    localparam BASE_N = (1 << LAYER_W) * 2 * (1 << BATCH_IDX_W);
    wire [AW-1:0] base_tab [0:BASE_N-1];
    genvar gk;
    generate
        for (gk = 0; gk < BASE_N; gk = gk + 1) begin : g_base
            localparam integer BI = gk / (2 * (1 << BATCH_IDX_W));
            localparam integer BS = (gk / (1 << BATCH_IDX_W)) % 2;
            localparam integer BB = gk % (1 << BATCH_IDX_W);
            localparam integer BV = (BI == 1) ? BASE_H1 + BB * W_H1 :
                                    (BS ? BASE_IN1 : BASE_IN0) + BB * W_IN + ((BI == 3) ? W_H2 : 0);
            assign base_tab[gk] = BV;
        end
    endgenerate

    reg [WORD_W-1:0] mem [0:DEPTH-1];

    // 쓰기 port. 주소 하나, 데이터 하나, lane별 enable이어야 byte-write BRAM으로 합성된다
    wire [LAYER_W+BATCH_IDX_W:0] res_key = {i_res_buf, i_in_sel, i_res_batch};
    wire [AW-1:0]     res_addr = base_tab[res_key] + i_res_out[OUT_IDX_W-1:LANE_W];
    wire [LANE_W-1:0] res_lane = i_res_out[LANE_W-1:0];
    wire [LAYER_W+BATCH_IDX_W:0] ld_key = {{LAYER_W{1'b0}}, i_ld_sel, i_ld_batch};
    wire [AW-1:0]     ld_addr  = base_tab[ld_key] + i_ld_tile;
    assign o_ld_ready = !i_res_valid;

    wire [AW-1:0]     wr_addr = i_res_valid ? res_addr : ld_addr;
    wire [WORD_W-1:0] wr_data = i_res_valid ? {P{i_res_data}} : i_ld_data;
    wire [P-1:0]      wr_be   = i_res_valid ? ({{(P-1){1'b0}}, 1'b1} << res_lane) :
                                i_ld_valid  ? {P{1'b1}} : {P{1'b0}};

    integer i;
    always @(posedge i_clk)
        for (i = 0; i < P; i = i + 1)
            if (wr_be[i])
                mem[wr_addr][i*DATA_W +: DATA_W] <= wr_data[i*DATA_W +: DATA_W];

    // 읽기 port
    wire [LAYER_W+BATCH_IDX_W:0] rd_key = {i_rd_layer, i_in_sel, i_rd_batch};
    wire [AW-1:0] rd_addr = base_tab[rd_key] + i_rd_tile;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_rd_valid <= 1'b0;
            o_rd_layer <= 'd0;
            o_rd_batch <= 'd0;
            o_rd_tile  <= 'd0;
        end else if (i_rd_en) begin
            o_rd_valid <= 1'b1;
            o_rd_layer <= i_rd_layer;
            o_rd_batch <= i_rd_batch;
            o_rd_tile  <= i_rd_tile;
        end
    end

    always @(posedge i_clk)
        if (i_rd_en)
            o_rd_data <= mem[rd_addr];

endmodule
