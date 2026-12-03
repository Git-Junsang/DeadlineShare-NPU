`timescale 1ns / 1ps

// fc_engine_pipe - 파이프라인 FC 엔진 시안 (실험 02, 03)
// 출력 행 -> tile -> batch 순서로 매 사이클 MAC 1회. 버퍼 읽기 지연은 1사이클
//   c   : 가중치(head 행, tile)와 activation(batch, tile) 읽기 요청
//   c+1 : MAC
//   c+2 : mac 결과 (마지막 tile만)
//   c+3 : quant 결과 -> o_result_*
// 행의 마지막 읽기를 요청한 사이클에 release하고, 다음 사이클에 다음 행이 head가 된다
// 다음 행이 버퍼에 있으면 쉬지 않고, 없을 때만 멈춘다 (o_stall)
module fc_engine_pipe #(
    parameter DATA_W      = 8,
    parameter P           = 64,
    parameter ACC_W       = 32,
    parameter OUT_W       = 8,
    parameter MAX_BATCH   = 16,
    parameter BATCH_IDX_W = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH),
    parameter BATCH_CNT_W = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH + 1),
    parameter LAYER_W     = 2,
    parameter [LAYER_W-1:0] LAST_LAYER_ID = 2,
    parameter integer NUM_CLASSES = 10,
    parameter CLASS_IDX_W = (NUM_CLASSES <= 1) ? 1 : $clog2(NUM_CLASSES),
    parameter OUT_IDX_W   = 11,
    parameter OUT_CNT_W   = OUT_IDX_W + 1,
    parameter TILE_IDX_W  = 8,
    parameter LANE_CNT_W  = (P <= 1) ? 1 : $clog2(P + 1),
    parameter SHIFT_W     = 6
) (
    input                         i_clk,
    input                         i_rstn,

    // 레이어 명령
    input                         i_start,
    input      [LAYER_W-1:0]      i_layer_id,
    input      [OUT_CNT_W-1:0]    i_n_out,
    input      [TILE_IDX_W-1:0]   i_num_tiles,
    input      [LANE_CNT_W-1:0]   i_last_valid_lanes,
    input      [BATCH_CNT_W-1:0]  i_batch_count,
    input                         i_relu_enable,

    // wbuf_ring head 행
    input                         i_row_ready,
    input      [LAYER_W-1:0]      i_row_layer,
    input      [OUT_IDX_W-1:0]    i_row_out,
    input signed [ACC_W-1:0]      i_row_bias,
    input      [SHIFT_W-1:0]      i_row_shift,
    output                        o_wrd_en,
    output     [TILE_IDX_W-1:0]   o_wrd_tile,
    input      [P*DATA_W-1:0]     i_wrd_data,
    output                        o_release,

    // abuf 읽기
    output                        o_ard_en,
    output     [LAYER_W-1:0]      o_ard_layer,
    output     [BATCH_IDX_W-1:0]  o_ard_batch,
    output     [TILE_IDX_W-1:0]   o_ard_tile,
    input      [P*DATA_W-1:0]     i_ard_data,

    // 결과 (역압 없음)
    output                        o_result_valid,
    output     [LAYER_W-1:0]      o_result_layer_id,
    output     [LAYER_W-1:0]      o_result_dst_act_buf_id,
    output     [BATCH_IDX_W-1:0]  o_result_batch_idx,
    output     [OUT_IDX_W-1:0]    o_result_out_idx,
    output signed [OUT_W-1:0]     o_result_data,

    output                        o_class_valid,
    output     [BATCH_IDX_W-1:0]  o_class_batch_idx,
    output     [CLASS_IDX_W-1:0]  o_class_idx,
    output signed [OUT_W-1:0]     o_class_max_logit,

    output                        o_busy,
    output reg                    o_done,
    output                        o_mac_fire,
    output                        o_stall
);

    localparam S_IDLE  = 2'd0;
    localparam S_RUN   = 2'd1;
    localparam S_DRAIN = 2'd2;

    reg [1:0] state;

    reg [LAYER_W-1:0]     cfg_layer_id;
    reg [OUT_CNT_W-1:0]   cfg_n_out;
    reg [TILE_IDX_W-1:0]  cfg_num_tiles;
    reg [LANE_CNT_W-1:0]  cfg_last_valid_lanes;
    reg [BATCH_CNT_W-1:0] cfg_batch_count;
    reg                   cfg_relu_enable;

    reg [OUT_IDX_W-1:0]   out_idx;
    reg [TILE_IDX_W-1:0]  tile_idx;
    reg [BATCH_IDX_W-1:0] batch_idx;

    wire row_match = i_row_ready && (i_row_layer == cfg_layer_id) &&
                     (i_row_out == out_idx);
    wire issue      = (state == S_RUN) && row_match;
    wire last_tile  = (tile_idx  == cfg_num_tiles - 1'b1);
    wire first_tile = (tile_idx  == 'd0);
    wire last_batch = (batch_idx == cfg_batch_count - 1'b1);
    wire last_out   = (out_idx   == cfg_n_out - 1'b1);
    wire row_end    = issue && last_tile && last_batch;

    assign o_stall    = (state == S_RUN) && !row_match;
    assign o_wrd_en   = issue;
    assign o_wrd_tile = tile_idx;
    assign o_release  = row_end;
    assign o_ard_en    = issue;
    assign o_ard_layer = cfg_layer_id;
    assign o_ard_batch = batch_idx;
    assign o_ard_tile  = tile_idx;
    assign o_busy      = (state != S_IDLE);

    // 1단: 이번 사이클에 계산하는 MAC의 정보
    reg                    s1_valid;
    reg                    s1_first, s1_last;
    reg [BATCH_IDX_W-1:0]  s1_batch;
    reg [OUT_IDX_W-1:0]    s1_out;
    reg signed [ACC_W-1:0] s1_bias;
    reg [SHIFT_W-1:0]      s1_shift;
    // 2단: mac 결과와 같은 사이클에 맞춘 정보
    reg [OUT_IDX_W-1:0]    s2_out;
    reg signed [ACC_W-1:0] s2_bias;
    reg [SHIFT_W-1:0]      s2_shift;

    // 마지막 tile의 빈 lane은 0으로 채운다
    wire [P*DATA_W-1:0] mac_w, mac_a;
    genvar lane;
    generate
        for (lane = 0; lane < P; lane = lane + 1) begin : g_mask
            wire v = !s1_last || (lane < cfg_last_valid_lanes);
            assign mac_w[lane*DATA_W +: DATA_W] = v ? i_wrd_data[lane*DATA_W +: DATA_W] : {DATA_W{1'b0}};
            assign mac_a[lane*DATA_W +: DATA_W] = v ? i_ard_data[lane*DATA_W +: DATA_W] : {DATA_W{1'b0}};
        end
    endgenerate

    wire signed [ACC_W-1:0] mac_result;
    wire [BATCH_IDX_W-1:0]  mac_result_batch;
    wire                    mac_result_valid;
    assign o_mac_fire = s1_valid;

    mac #(.DATA_W(DATA_W), .P(P), .ACC_W(ACC_W), .MAX_BATCH(MAX_BATCH),
          .BATCH_IDX_W(BATCH_IDX_W)) u_mac (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_weight_valid(s1_valid), .i_weight(mac_w),
        .i_act_valid(s1_valid), .i_batch_idx(s1_batch),
        .i_first_tile(s1_first), .i_last_tile(s1_last), .i_activation(mac_a),
        .o_result(mac_result), .o_result_batch_idx(mac_result_batch),
        .o_result_valid(mac_result_valid), .o_tile_sum()
    );

    wire                    q_valid;
    wire [BATCH_IDX_W-1:0]  q_batch;
    wire [OUT_IDX_W-1:0]    q_out;
    wire signed [OUT_W-1:0] q_data;

    quant #(.ACC_W(ACC_W), .OUT_W(OUT_W), .SHIFT_W(SHIFT_W),
            .BATCH_IDX_W(BATCH_IDX_W), .OUT_IDX_W(OUT_IDX_W)) u_quant (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_valid(mac_result_valid), .i_batch_idx(mac_result_batch),
        .i_out_idx(s2_out), .i_accum(mac_result), .i_bias(s2_bias),
        .i_shift(s2_shift), .i_relu_enable(cfg_relu_enable),
        .o_valid(q_valid), .o_batch_idx(q_batch), .o_out_idx(q_out), .o_data(q_data)
    );

    assign o_result_valid          = q_valid;
    assign o_result_layer_id       = cfg_layer_id;
    assign o_result_dst_act_buf_id = cfg_layer_id + 1'b1;
    assign o_result_batch_idx      = q_batch;
    assign o_result_out_idx        = q_out;
    assign o_result_data           = q_data;

    argmax10 #(.LOGIT_W(OUT_W), .MAX_BATCH(MAX_BATCH), .BATCH_IDX_W(BATCH_IDX_W),
               .LAYER_W(LAYER_W), .OUT_IDX_W(OUT_IDX_W), .NUM_CLASSES(NUM_CLASSES),
               .CLASS_IDX_W(CLASS_IDX_W), .LAST_LAYER_ID(LAST_LAYER_ID)) u_argmax10 (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_valid(q_valid), .i_layer_id(cfg_layer_id), .i_batch_idx(q_batch),
        .i_out_idx(q_out), .i_logit(q_data),
        .o_valid(o_class_valid), .o_batch_idx(o_class_batch_idx),
        .o_class_idx(o_class_idx), .o_max_logit(o_class_max_logit)
    );

    // 아직 안 나온 결과 수: 마지막 tile을 요청하면 +1, quant가 내보내면 -1
    reg [BATCH_CNT_W+1:0] pending;
    wire inc = issue && last_tile;
    wire [BATCH_CNT_W+1:0] pending_next = pending + inc - q_valid;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            state <= S_IDLE;
            cfg_layer_id <= 'd0; cfg_n_out <= 'd0; cfg_num_tiles <= 'd0;
            cfg_last_valid_lanes <= 'd0; cfg_batch_count <= 'd0; cfg_relu_enable <= 1'b0;
            out_idx <= 'd0; tile_idx <= 'd0; batch_idx <= 'd0;
            s1_valid <= 1'b0; s1_first <= 1'b0; s1_last <= 1'b0; s1_batch <= 'd0;
            s1_out <= 'd0; s1_bias <= 'sd0; s1_shift <= 'd0;
            s2_out <= 'd0; s2_bias <= 'sd0; s2_shift <= 'd0;
            pending <= 'd0;
            o_done <= 1'b0;
        end else begin
            o_done  <= 1'b0;
            pending <= pending_next;

            s1_valid <= issue;
            if (issue) begin
                s1_first <= first_tile;
                s1_last  <= last_tile;
                s1_batch <= batch_idx;
                s1_out   <= out_idx;
                s1_bias  <= i_row_bias;
                s1_shift <= i_row_shift;
            end
            if (s1_valid && s1_last) begin
                s2_out   <= s1_out;
                s2_bias  <= s1_bias;
                s2_shift <= s1_shift;
            end

            case (state)
                S_IDLE: if (i_start) begin
                    cfg_layer_id         <= i_layer_id;
                    cfg_n_out            <= i_n_out;
                    cfg_num_tiles        <= i_num_tiles;
                    cfg_last_valid_lanes <= i_last_valid_lanes;
                    cfg_batch_count      <= i_batch_count;
                    cfg_relu_enable      <= i_relu_enable;
                    out_idx   <= 'd0;
                    tile_idx  <= 'd0;
                    batch_idx <= 'd0;
                    state     <= S_RUN;
                end
                S_RUN: if (issue) begin
                    if (!last_batch) begin
                        batch_idx <= batch_idx + 1'b1;
                    end else begin
                        batch_idx <= 'd0;
                        if (!last_tile) begin
                            tile_idx <= tile_idx + 1'b1;
                        end else begin
                            tile_idx <= 'd0;
                            if (last_out) state <= S_DRAIN;
                            else          out_idx <= out_idx + 1'b1;
                        end
                    end
                end
                S_DRAIN: if (pending_next == 0 && !s1_valid && !mac_result_valid) begin
                    state  <= S_IDLE;
                    o_done <= 1'b1;
                end
                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
