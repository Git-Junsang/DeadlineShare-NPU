`timescale 1ns / 1ps

// mac_fsm.v - 스트리밍 FC 엔진 (모듈 이름 fc_engine_stream)
// 버퍼 규약
//   - o_*_tile_advance 요청의 응답은 바로 다음 사이클에 유효하고, 엔진은 그 사이클 끝에서 잡는다
//     weight와 activation 모두 매 사이클 요청을 받는다. ready/역압 없음, 순서 유지
//   - weight tile은 batch 0에서만 읽고 엔진 안에 저장해 나머지 batch가 재사용한다
//   - 행 descriptor는 o_wbuf_release까지 유지. 결과는 o_result_valid마다 바로 쓴다
//   - handoff: 다음 행이 ready면 앞 행의 마지막 응답을 잡는 사이클에 첫 요청을 겹쳐 보낸다
//     이 사이클만 o_wbuf_use = 2'b11, 요청 대상 port는 o_wbuf_tile_target_buf
module fc_engine_stream #(
    parameter DATA_W      = 8,
    parameter P           = 64,   // lane 수
    parameter ACC_W       = 32,
    parameter OUT_W       = 8,
    parameter MAX_BATCH   = 16,
    parameter BATCH_IDX_W = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH),
    parameter BATCH_CNT_W = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH + 1),   // 개수(MAX_BATCH 포함)
    parameter LAYER_W     = 2,
    parameter [LAYER_W-1:0] LAST_LAYER_ID = 2,   // FC3
    parameter integer NUM_CLASSES = 10,
    parameter CLASS_IDX_W = (NUM_CLASSES <= 1) ? 1 : $clog2(NUM_CLASSES),
    parameter OUT_IDX_W   = 11,
    parameter OUT_CNT_W   = OUT_IDX_W + 1,   // 개수(2048 포함)
    parameter TILE_IDX_W  = 8,
    parameter LANE_CNT_W  = (P <= 1) ? 1 : $clog2(P + 1),   // 개수(P 포함)
    parameter SHIFT_W     = 6,
    parameter TILE_SUM_DEBUG = 0   // 1이면 o_mac_tile_sum 출력 (검증용)
) (
    input                         i_clk,
    input                         i_rstn,

    // 레이어 명령. S_IDLE에서 i_start일 때 잡는다
    // n_out, num_tiles, batch_count는 개수. 나눗셈을 피하려고 tile 수와 마지막 lane 수를 받는다
    // P=64: FC1 13 tile/마지막 16 lane, FC2 32/64, FC3 8/64
    input                         i_start,
    input      [LAYER_W-1:0]      i_layer_id,
    input      [OUT_CNT_W-1:0]    i_n_out,
    input      [TILE_IDX_W-1:0]   i_num_tiles,
    input      [LANE_CNT_W-1:0]   i_last_valid_lanes,
    input      [BATCH_CNT_W-1:0]  i_batch_count,
    input                         i_relu_enable,

    // 행 descriptor. 한 행이 다 찬 뒤 ready
    // bias는 누산기 스케일 INT32, shift는 bias를 더한 뒤의 requantize shift
    input                         i_wbuf0_row_ready,
    input      [LAYER_W-1:0]      i_wbuf0_layer_id,
    input      [OUT_IDX_W-1:0]    i_wbuf0_out_idx,
    input signed [ACC_W-1:0]      i_wbuf0_bias,
    input      [SHIFT_W-1:0]      i_wbuf0_shift,

    input                         i_wbuf1_row_ready,
    input      [LAYER_W-1:0]      i_wbuf1_layer_id,
    input      [OUT_IDX_W-1:0]    i_wbuf1_out_idx,
    input signed [ACC_W-1:0]      i_wbuf1_bias,
    input      [SHIFT_W-1:0]      i_wbuf1_shift,

    // weight tile. lane k = data[k*DATA_W +: DATA_W], lane_valid=0인 lane은 0으로 바꾼다
    input                         i_wbuf0_tile_valid,
    input      [LAYER_W-1:0]      i_wbuf0_tile_layer_id,
    input      [OUT_IDX_W-1:0]    i_wbuf0_tile_out_idx,
    input      [TILE_IDX_W-1:0]   i_wbuf0_tile_idx,
    input      [P*DATA_W-1:0]     i_wbuf0_tile_data,
    input      [P-1:0]            i_wbuf0_lane_valid,

    input                         i_wbuf1_tile_valid,
    input      [LAYER_W-1:0]      i_wbuf1_tile_layer_id,
    input      [OUT_IDX_W-1:0]    i_wbuf1_tile_out_idx,
    input      [TILE_IDX_W-1:0]   i_wbuf1_tile_idx,
    input      [P*DATA_W-1:0]     i_wbuf1_tile_data,
    input      [P-1:0]            i_wbuf1_lane_valid,

    // activation tile. 모든 출력 뉴런이 같이 쓰므로 out 태그는 없다
    input                         i_act_tile_valid,
    input      [LAYER_W-1:0]      i_act_layer_id,
    input      [BATCH_IDX_W-1:0]  i_act_batch_idx,
    input      [TILE_IDX_W-1:0]   i_act_tile_idx,
    input      [P*DATA_W-1:0]     i_act_tile_data,
    input      [P-1:0]            i_act_lane_valid,

    // 행 버퍼 제어
    output     [1:0]              o_wbuf_use,
    output reg [1:0]              o_wbuf_release,   // one-hot pulse, 마지막 weight 응답을 잡은 뒤
    output reg                    o_row_done,

    // weight tile 요청
    output                        o_wbuf_tile_advance,
    output                        o_wbuf_tile_target_buf,   // 요청할 port
    output     [TILE_IDX_W-1:0]   o_wbuf_tile_idx,
    output                        o_wbuf_tile_hold,   // 항상 0

    // activation tile 요청
    output                        o_act_tile_advance,
    output     [LAYER_W-1:0]      o_act_req_layer_id,
    output     [BATCH_IDX_W-1:0]  o_act_req_batch_idx,
    output     [TILE_IDX_W-1:0]   o_act_req_tile_idx,

    // 결과 쓰기 (역압 없음)
    output                        o_result_valid,
    output     [LAYER_W-1:0]      o_result_layer_id,
    output     [LAYER_W-1:0]      o_result_dst_act_buf_id,   // layer + 1
    output     [BATCH_IDX_W-1:0]  o_result_batch_idx,
    output     [OUT_IDX_W-1:0]    o_result_out_idx,
    output signed [OUT_W-1:0]     o_result_data,

    // argmax 결과, 이미지마다 한 번
    output                        o_class_valid,
    output     [BATCH_IDX_W-1:0]  o_class_batch_idx,
    output     [CLASS_IDX_W-1:0]  o_class_idx,
    output signed [OUT_W-1:0]     o_class_max_logit,   // softmax 전 점수

    // 상태, 디버그. compute_*와 tile 위치는 o_mac_fire일 때 유효
    output                        o_busy,
    output reg                    o_done,   // 마지막 결과 다음 사이클에 1 pulse
    output     [3:0]              o_state,
    output     [LAYER_W-1:0]      o_compute_layer_id,
    output     [OUT_IDX_W-1:0]    o_compute_out_idx,
    output     [TILE_IDX_W-1:0]   o_compute_tile_idx,
    output     [BATCH_IDX_W-1:0]  o_compute_batch_idx,
    output                        o_first_tile,
    output                        o_middle_tile,
    output                        o_last_tile,
    output                        o_mac_fire,
    output signed [ACC_W-1:0]     o_mac_tile_sum   // TILE_SUM_DEBUG=0이면 0
);

    localparam [3:0] S_IDLE     = 4'd0;
    localparam [3:0] S_WAIT_ROW = 4'd1;
    localparam [3:0] S_STREAM   = 4'd2;   // 매 사이클 요청 1개
    localparam [3:0] S_ROW_TAIL = 4'd3;   // 행의 마지막 응답 대기
    localparam [3:0] S_DRAIN    = 4'd4;   // 마지막 결과 대기

    reg [3:0] state;
    reg [LAYER_W-1:0]     cfg_layer_id;
    reg [OUT_CNT_W-1:0]   cfg_n_out;
    reg [TILE_IDX_W-1:0]  cfg_num_tiles;
    reg [LANE_CNT_W-1:0]  cfg_last_valid_lanes;
    reg [BATCH_CNT_W-1:0] cfg_batch_count;
    reg                   cfg_relu_enable;

    // 다음 요청의 좌표. 응답보다 1, MAC보다 2 사이클 앞선다
    reg [OUT_IDX_W-1:0]   req_out;
    reg [TILE_IDX_W-1:0]  req_tile;
    reg [BATCH_IDX_W-1:0] req_batch;
    reg                   row_owned;
    reg                   row_buf;
    reg signed [ACC_W-1:0] row_bias;
    reg [SHIFT_W-1:0]      row_shift;

    wire selected_row_match = row_owned &&
        (row_buf ? (i_wbuf1_row_ready &&
                    (i_wbuf1_layer_id == cfg_layer_id) &&
                    (i_wbuf1_out_idx == req_out)) :
                   (i_wbuf0_row_ready &&
                    (i_wbuf0_layer_id == cfg_layer_id) &&
                    (i_wbuf0_out_idx == req_out)));
    wire row0_match = i_wbuf0_row_ready &&
                      (i_wbuf0_layer_id == cfg_layer_id) &&
                      (i_wbuf0_out_idx == req_out);
    wire row1_match = i_wbuf1_row_ready &&
                      (i_wbuf1_layer_id == cfg_layer_id) &&
                      (i_wbuf1_out_idx == req_out);

    wire response_ok;
    reg resp_pending;
    reg resp_last_row;
    wire [OUT_IDX_W-1:0] next_out = req_out + 1'b1;
    wire next_row_ready = row_buf ?
        (i_wbuf0_row_ready && i_wbuf0_layer_id == cfg_layer_id &&
         i_wbuf0_out_idx == next_out) :
        (i_wbuf1_row_ready && i_wbuf1_layer_id == cfg_layer_id &&
         i_wbuf1_out_idx == next_out);
    wire issue_next = (state == S_ROW_TAIL) && resp_pending &&
        resp_last_row &&
        (req_out != (cfg_n_out - 1'b1)) && next_row_ready;
    // descriptor는 release까지 고정이므로 비교기를 issue 경로에 넣지 않는다 (타이밍)
    wire issue = ((state == S_STREAM) && row_owned) || issue_next;
    wire issue_buf = issue_next ? !row_buf : row_buf;
    wire [OUT_IDX_W-1:0] issue_out  = issue_next ? next_out : req_out;
    wire [TILE_IDX_W-1:0] issue_tile = issue_next ? {TILE_IDX_W{1'b0}} : req_tile;
    wire [BATCH_IDX_W-1:0] issue_batch =
        issue_next ? {BATCH_IDX_W{1'b0}} : req_batch;
    wire signed [ACC_W-1:0] issue_bias = issue_next ?
        (row_buf ? i_wbuf0_bias : i_wbuf1_bias) : row_bias;
    wire [SHIFT_W-1:0] issue_shift = issue_next ?
        (row_buf ? i_wbuf0_shift : i_wbuf1_shift) : row_shift;
    wire last_issue_batch = (issue_batch == (cfg_batch_count - 1'b1));
    wire last_issue_tile  = (issue_tile == (cfg_num_tiles - 1'b1));
    wire last_issue_row   = last_issue_batch && last_issue_tile;

    assign o_wbuf_use             = !row_owned ? 2'b00 :
                                    (issue_next ? 2'b11 :
                                     (row_buf ? 2'b10 : 2'b01));
    assign o_wbuf_tile_hold       = 1'b0;
    assign o_wbuf_tile_advance    = issue && (issue_batch == 'd0);
    assign o_wbuf_tile_target_buf = issue_buf;
    assign o_wbuf_tile_idx        = issue_tile;
    assign o_act_tile_advance     = issue;
    assign o_act_req_layer_id     = cfg_layer_id;
    assign o_act_req_batch_idx    = issue_batch;
    assign o_act_req_tile_idx     = issue_tile;

    // 요청 태그. 다음 사이클의 응답과 비교한다
    reg [LAYER_W-1:0]      resp_layer;
    reg [OUT_IDX_W-1:0]    resp_out;
    reg [TILE_IDX_W-1:0]   resp_tile;
    reg [BATCH_IDX_W-1:0]  resp_batch;
    reg                    resp_buf;
    reg signed [ACC_W-1:0] resp_bias;
    reg [SHIFT_W-1:0]      resp_shift;
    reg                    resp_relu;

    reg                    weight_resp_valid;
    reg [LAYER_W-1:0]      weight_resp_layer;
    reg [OUT_IDX_W-1:0]    weight_resp_out;
    reg [TILE_IDX_W-1:0]   weight_resp_tile;
    reg [P*DATA_W-1:0]     weight_resp_data;
    reg [P-1:0]            weight_resp_lanes;
    always @* begin
        if (resp_buf) begin
            weight_resp_valid = i_wbuf1_tile_valid;
            weight_resp_layer = i_wbuf1_tile_layer_id;
            weight_resp_out   = i_wbuf1_tile_out_idx;
            weight_resp_tile  = i_wbuf1_tile_idx;
            weight_resp_data  = i_wbuf1_tile_data;
            weight_resp_lanes = i_wbuf1_lane_valid;
        end else begin
            weight_resp_valid = i_wbuf0_tile_valid;
            weight_resp_layer = i_wbuf0_tile_layer_id;
            weight_resp_out   = i_wbuf0_tile_out_idx;
            weight_resp_tile  = i_wbuf0_tile_idx;
            weight_resp_data  = i_wbuf0_tile_data;
            weight_resp_lanes = i_wbuf0_lane_valid;
        end
    end

    wire weight_resp_match = weight_resp_valid &&
        (weight_resp_layer == resp_layer) &&
        (weight_resp_out   == resp_out) &&
        (weight_resp_tile  == resp_tile);
    wire act_resp_match = i_act_tile_valid &&
        (i_act_layer_id  == resp_layer) &&
        (i_act_batch_idx == resp_batch) &&
        (i_act_tile_idx  == resp_tile);

    // batch 0에서 잡은 weight tile, 나머지 batch가 재사용
    reg [P*DATA_W-1:0] held_weight;
    reg                   held_valid;
    reg [LAYER_W-1:0]     held_layer;
    reg [OUT_IDX_W-1:0]   held_out;
    reg [TILE_IDX_W-1:0]  held_tile;
    wire held_match = held_valid &&
        (held_layer == resp_layer) &&
        (held_out   == resp_out) &&
        (held_tile  == resp_tile);
    assign response_ok = resp_pending && act_resp_match &&
        ((resp_batch == 'd0) ? weight_resp_match : held_match);

    // 무효 lane은 operand 레지스터 앞에서 0으로 바꾼다
    wire [P*DATA_W-1:0] masked_weight;
    wire [P*DATA_W-1:0] next_mac_weight;
    wire [P*DATA_W-1:0] next_mac_act;
    genvar lane;
    generate
        for (lane = 0; lane < P; lane = lane + 1) begin : g_pad
            wire logical_lane =
                (resp_tile != (cfg_num_tiles - 1'b1)) ||
                (lane < cfg_last_valid_lanes);
            assign masked_weight[lane*DATA_W +: DATA_W] =
                (logical_lane && weight_resp_lanes[lane]) ?
                weight_resp_data[lane*DATA_W +: DATA_W] : {DATA_W{1'b0}};
            assign next_mac_weight[lane*DATA_W +: DATA_W] =
                (logical_lane && i_act_lane_valid[lane]) ?
                    ((resp_batch == 'd0) ?
                        masked_weight[lane*DATA_W +: DATA_W] :
                        held_weight[lane*DATA_W +: DATA_W]) : {DATA_W{1'b0}};
            assign next_mac_act[lane*DATA_W +: DATA_W] =
                (logical_lane && i_act_lane_valid[lane]) ?
                i_act_tile_data[lane*DATA_W +: DATA_W] : {DATA_W{1'b0}};
        end
    endgenerate

    reg [P*DATA_W-1:0]     mac_weight_q;
    reg [P*DATA_W-1:0]     mac_act_q;
    reg                    fire_valid;
    reg [LAYER_W-1:0]      fire_layer;
    reg [OUT_IDX_W-1:0]    fire_out;
    reg [TILE_IDX_W-1:0]   fire_tile;
    reg [BATCH_IDX_W-1:0] fire_batch;
    reg signed [ACC_W-1:0] fire_bias;
    reg [SHIFT_W-1:0]      fire_shift;
    reg                    fire_relu;
    reg                    fire_first;
    reg                    fire_last;

    assign o_mac_fire          = fire_valid;
    assign o_compute_layer_id  = fire_layer;
    assign o_compute_out_idx   = fire_out;
    assign o_compute_tile_idx  = fire_tile;
    assign o_compute_batch_idx = fire_batch;
    assign o_first_tile        = fire_first;
    assign o_last_tile         = fire_last;
    assign o_middle_tile       = !fire_first && !fire_last;
    assign o_busy              = (state != S_IDLE);
    assign o_state             = state;

    wire signed [ACC_W-1:0]    mac_result;
    wire [BATCH_IDX_W-1:0]     mac_result_batch;
    wire                       mac_result_valid;
    mac #(
        .DATA_W(DATA_W), .P(P), .ACC_W(ACC_W),
        .MAX_BATCH(MAX_BATCH), .BATCH_IDX_W(BATCH_IDX_W),
        .PIPELINED(1), .TILE_SUM_DEBUG(TILE_SUM_DEBUG)
    ) u_mac (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_weight_valid(fire_valid), .i_weight(mac_weight_q),
        .i_act_valid(fire_valid), .i_batch_idx(fire_batch),
        .i_first_tile(fire_first), .i_last_tile(fire_last),
        .i_activation(mac_act_q), .o_result(mac_result),
        .o_result_batch_idx(mac_result_batch),
        .o_result_valid(mac_result_valid), .o_tile_sum(o_mac_tile_sum)
    );

    // MAC 지연 4사이클. 행 태그를 같은 단수로 옮겨 결과와 맞춘다
    localparam MAC_STAGES = 4;
    reg [MAC_STAGES-1:0] meta_valid;
    reg [LAYER_W-1:0]    meta_layer [0:MAC_STAGES-1];
    reg [OUT_IDX_W-1:0]  meta_out   [0:MAC_STAGES-1];
    reg signed [ACC_W-1:0] meta_bias [0:MAC_STAGES-1];
    reg [SHIFT_W-1:0]    meta_shift [0:MAC_STAGES-1];
    reg                  meta_relu  [0:MAC_STAGES-1];

    // quant 지연 3사이클. batch/out 태그는 quant 안에서 같이 간다
    reg [LAYER_W-1:0] quant_layer [0:2];
    wire quant_in_valid = mac_result_valid && meta_valid[MAC_STAGES-1];
    wire quant_valid;
    wire [BATCH_IDX_W-1:0] quant_batch;
    wire [OUT_IDX_W-1:0] quant_out;
    wire signed [OUT_W-1:0] quant_data;
    quant #(
        .ACC_W(ACC_W), .OUT_W(OUT_W), .SHIFT_W(SHIFT_W),
        .PIPELINED(1),
        .BATCH_IDX_W(BATCH_IDX_W), .OUT_IDX_W(OUT_IDX_W)
    ) u_quant (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_valid(quant_in_valid), .i_batch_idx(mac_result_batch),
        .i_out_idx(meta_out[MAC_STAGES-1]), .i_accum(mac_result),
        .i_bias(meta_bias[MAC_STAGES-1]),
        .i_shift(meta_shift[MAC_STAGES-1]),
        .i_relu_enable(meta_relu[MAC_STAGES-1]),
        .o_valid(quant_valid), .o_batch_idx(quant_batch),
        .o_out_idx(quant_out), .o_data(quant_data)
    );

    assign o_result_valid          = quant_valid;
    assign o_result_layer_id       = quant_layer[2];
    assign o_result_dst_act_buf_id = quant_layer[2] + 1'b1;
    assign o_result_batch_idx      = quant_batch;
    assign o_result_out_idx        = quant_out;
    assign o_result_data           = quant_data;

    argmax10 #(
        .LOGIT_W(OUT_W), .MAX_BATCH(MAX_BATCH),
        .BATCH_IDX_W(BATCH_IDX_W), .LAYER_W(LAYER_W),
        .OUT_IDX_W(OUT_IDX_W), .NUM_CLASSES(NUM_CLASSES),
        .CLASS_IDX_W(CLASS_IDX_W), .LAST_LAYER_ID(LAST_LAYER_ID)
    ) u_argmax10 (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_valid(quant_valid), .i_layer_id(quant_layer[2]),
        .i_batch_idx(quant_batch), .i_out_idx(quant_out),
        .i_logit(quant_data), .o_valid(o_class_valid),
        .o_batch_idx(o_class_batch_idx), .o_class_idx(o_class_idx),
        .o_max_logit(o_class_max_logit)
    );

    integer m;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            state                <= S_IDLE;
            cfg_layer_id         <= 'd0;
            cfg_n_out            <= 'd0;
            cfg_num_tiles        <= 'd0;
            cfg_last_valid_lanes <= 'd0;
            cfg_batch_count      <= 'd0;
            cfg_relu_enable      <= 1'b0;
            req_out              <= 'd0;
            req_tile             <= 'd0;
            req_batch            <= 'd0;
            row_owned            <= 1'b0;
            row_buf              <= 1'b0;
            row_bias             <= 'sd0;
            row_shift            <= 'd0;
            resp_pending         <= 1'b0;
            resp_layer           <= 'd0;
            resp_out             <= 'd0;
            resp_tile            <= 'd0;
            resp_batch           <= 'd0;
            resp_buf             <= 1'b0;
            resp_bias            <= 'sd0;
            resp_shift           <= 'd0;
            resp_relu            <= 1'b0;
            resp_last_row        <= 1'b0;
            held_valid           <= 1'b0;
            held_layer           <= 'd0;
            held_out             <= 'd0;
            held_tile            <= 'd0;
            held_weight          <= 'd0;
            fire_valid           <= 1'b0;
            mac_weight_q         <= 'd0;
            mac_act_q            <= 'd0;
            fire_layer           <= 'd0;
            fire_out             <= 'd0;
            fire_tile            <= 'd0;
            fire_batch           <= 'd0;
            fire_bias            <= 'sd0;
            fire_shift           <= 'd0;
            fire_relu            <= 1'b0;
            fire_first           <= 1'b0;
            fire_last            <= 1'b0;
            meta_valid           <= 'd0;
            quant_layer[0]       <= 'd0;
            quant_layer[1]       <= 'd0;
            quant_layer[2]       <= 'd0;
            o_wbuf_release       <= 2'b00;
            o_row_done           <= 1'b0;
            o_done               <= 1'b0;
        end else begin
            o_wbuf_release <= 2'b00;
            o_row_done     <= 1'b0;
            o_done         <= 1'b0;

            resp_pending <= issue;
            if (issue) begin
                resp_layer    <= cfg_layer_id;
                resp_out      <= issue_out;
                resp_tile     <= issue_tile;
                resp_batch    <= issue_batch;
                resp_buf      <= issue_buf;
                resp_bias     <= issue_bias;
                resp_shift    <= issue_shift;
                resp_relu     <= cfg_relu_enable;
                resp_last_row <= last_issue_row;
            end

            fire_valid <= response_ok;
            if (response_ok) begin
                mac_weight_q <= next_mac_weight;
                mac_act_q    <= next_mac_act;
                fire_layer   <= resp_layer;
                fire_out     <= resp_out;
                fire_tile    <= resp_tile;
                fire_batch   <= resp_batch;
                fire_bias    <= resp_bias;
                fire_shift   <= resp_shift;
                fire_relu    <= resp_relu;
                fire_first   <= (resp_tile == 'd0);
                fire_last    <= (resp_tile == (cfg_num_tiles - 1'b1));
                if (resp_batch == 'd0) begin
                    held_weight <= masked_weight;
                    held_layer  <= resp_layer;
                    held_out    <= resp_out;
                    held_tile   <= resp_tile;
                    held_valid  <= 1'b1;
                end
            end

            meta_valid[0] <= fire_valid && fire_last;
            if (fire_valid && fire_last) begin
                meta_layer[0] <= fire_layer;
                meta_out[0]   <= fire_out;
                meta_bias[0]  <= fire_bias;
                meta_shift[0] <= fire_shift;
                meta_relu[0]  <= fire_relu;
            end
            for (m = 1; m < MAC_STAGES; m = m + 1) begin
                meta_valid[m] <= meta_valid[m-1];
                if (meta_valid[m-1]) begin
                    meta_layer[m] <= meta_layer[m-1];
                    meta_out[m]   <= meta_out[m-1];
                    meta_bias[m]  <= meta_bias[m-1];
                    meta_shift[m] <= meta_shift[m-1];
                    meta_relu[m]  <= meta_relu[m-1];
                end
            end
            if (quant_in_valid)
                quant_layer[0] <= meta_layer[MAC_STAGES-1];
            quant_layer[1] <= quant_layer[0];
            quant_layer[2] <= quant_layer[1];

            // 마지막 응답을 잡았으므로 MAC 결과 전에 행 버퍼를 덮어써도 된다
            if (state == S_ROW_TAIL && response_ok && resp_last_row) begin
                o_wbuf_release <= row_buf ? 2'b10 : 2'b01;
                o_row_done     <= 1'b1;
                row_owned      <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    if (i_start) begin
                        cfg_layer_id         <= i_layer_id;
                        cfg_n_out            <= i_n_out;
                        cfg_num_tiles        <= i_num_tiles;
                        cfg_last_valid_lanes <= i_last_valid_lanes;
                        cfg_batch_count      <= i_batch_count;
                        cfg_relu_enable      <= i_relu_enable;
                        req_out              <= 'd0;
                        req_tile             <= 'd0;
                        req_batch            <= 'd0;
                        held_valid           <= 1'b0;
                        state                <= S_WAIT_ROW;
                    end
                end
                S_WAIT_ROW: begin
                    if (row0_match || row1_match) begin
                        row_buf    <= row0_match ? 1'b0 : 1'b1;
                        row_bias   <= row0_match ? i_wbuf0_bias : i_wbuf1_bias;
                        row_shift  <= row0_match ? i_wbuf0_shift : i_wbuf1_shift;
                        row_owned  <= 1'b1;
                        held_valid <= 1'b0;
                        state      <= S_STREAM;
                    end
                end
                S_STREAM: begin
                    if (issue) begin
                        if (last_issue_row) begin
                            state <= S_ROW_TAIL;
                        end else if (last_issue_batch) begin
                            req_batch <= 'd0;
                            req_tile  <= req_tile + 1'b1;
                        end else begin
                            req_batch <= req_batch + 1'b1;
                        end
                    end
                end
                S_ROW_TAIL: begin
                    if (response_ok && resp_last_row) begin
                        if (req_out == (cfg_n_out - 1'b1)) begin
                            state <= S_DRAIN;
                        end else begin
                            req_out   <= req_out + 1'b1;
                            req_tile  <= 'd0;
                            if (issue_next) begin
                                row_buf    <= !row_buf;
                                row_bias   <= issue_bias;
                                row_shift  <= issue_shift;
                                row_owned  <= 1'b1;
                                held_valid <= 1'b0;
                                req_batch  <= (cfg_batch_count == 1) ?
                                              {BATCH_IDX_W{1'b0}} :
                                              {{(BATCH_IDX_W-1){1'b0}},1'b1};
                                if (cfg_batch_count == 1)
                                    req_tile <= 1'b1;
                                state <= (cfg_batch_count == 1 && cfg_num_tiles == 1) ?
                                         S_ROW_TAIL : S_STREAM;
                            end else begin
                                req_batch <= 'd0;
                                state     <= S_WAIT_ROW;
                            end
                        end
                    end
                end
                S_DRAIN: begin
                    // 다음 레이어가 읽을 값이므로 마지막 결과가 나온 뒤에 done
                    if (quant_valid &&
                        (quant_layer[2] == cfg_layer_id) &&
                        (quant_out == (cfg_n_out - 1'b1)) &&
                        (quant_batch == (cfg_batch_count - 1'b1))) begin
                        o_done <= 1'b1;
                        state  <= S_IDLE;
                    end
                end
                default: state <= S_IDLE;
            endcase

`ifndef SYNTHESIS
            if ((state == S_STREAM) && !selected_row_match) begin
                $display("[fc_engine_stream] owned row descriptor changed during streaming");
                $stop;
            end
            if (resp_pending && !response_ok) begin
                $display("[fc_engine_stream] missing or mismatched fixed-latency buffer response");
                $stop;
            end
            if (mac_result_valid != meta_valid[MAC_STAGES-1]) begin
                $display("[fc_engine_stream] MAC valid and metadata pipeline are misaligned");
                $stop;
            end
`endif
        end
    end
endmodule
