`timescale 1ns / 1ps

// mac.v - P-lane MAC과 batch별 누산기
//   tile_sum = sum(weight[k] * activation[k]),  result[batch] = sum(tile_sum)
// weight 재사용과 tile 순서는 엔진이 정한다. ready/역압 없음
// PIPELINED=0: 1사이클, PIPELINED=1: 4사이클 (곱셈, 덧셈 트리 두 단, 누산)
module mac #(
    parameter DATA_W      = 8,
    parameter P           = 64,   // 2의 거듭제곱
    parameter ACC_W       = 32,
    parameter PIPELINED   = 0,
    parameter TILE_SUM_DEBUG = 1,   // 0이면 디버그 트리가 합성에서 빠진다
    parameter MAX_BATCH   = 16,
    parameter BATCH_IDX_W = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH)
) (
    input                         i_clk,
    input                         i_rstn,

    // weight tile. lane k = [k*DATA_W +: DATA_W]
    input                         i_weight_valid,
    input      [P*DATA_W-1:0]     i_weight,

    // activation tile. lane 배치는 weight와 같고, 마지막 tile의 빈 lane은 엔진이 0으로 채운다
    input                         i_act_valid,
    input      [BATCH_IDX_W-1:0] i_batch_idx,
    input                         i_first_tile,   // 행의 첫 tile
    input                         i_last_tile,    // 행의 마지막 tile
    input      [P*DATA_W-1:0]     i_activation,

    // 완성된 dot product
    output reg signed [ACC_W-1:0] o_result,
    output reg [BATCH_IDX_W-1:0]  o_result_batch_idx,
    output reg                    o_result_valid,

    output signed [ACC_W-1:0]     o_tile_sum   // 같은 사이클 조합 출력
);

    localparam PROD_W      = 2 * DATA_W;
    localparam TREE_LEVELS = $clog2(P);
    localparam TREE_W      = PROD_W + TREE_LEVELS;   // P개 부호 있는 곱의 합, 단마다 1비트 증가

    reg signed [ACC_W-1:0] accum_bank [0:MAX_BATCH-1];   // batch별 부분합

    wire signed [DATA_W-1:0] weight_lane     [0:P-1];
    wire signed [DATA_W-1:0] activation_lane [0:P-1];
    wire signed [PROD_W-1:0] product         [0:P-1];
    wire signed [TREE_W-1:0] tree            [0:TREE_LEVELS][0:P-1];
    wire signed [TREE_W-1:0] tile_sum_tree;
    wire signed [ACC_W-1:0]  tile_sum_ext;
    wire signed [ACC_W-1:0]  accum_next;
    wire                      compute_fire;

    assign compute_fire = i_weight_valid && i_act_valid;

    genvar lane;
    genvar pipe_l, pipe_n;
    generate
        for (lane = 0; lane < P; lane = lane + 1) begin : g_lanes
            // PIPELINED=1은 DSP 앞에 valid 게이트를 두지 않는다 (타이밍)
            assign weight_lane[lane] = PIPELINED ?
                $signed(i_weight[lane*DATA_W +: DATA_W]) :
                (i_weight_valid ?
                 $signed(i_weight[lane*DATA_W +: DATA_W]) : 'sd0);

            assign activation_lane[lane] = PIPELINED ?
                $signed(i_activation[lane*DATA_W +: DATA_W]) :
                (compute_fire ?
                 $signed(i_activation[lane*DATA_W +: DATA_W]) : 'sd0);

            mul #(.DATA_W(DATA_W)) u_mul (
                .i_weight     (weight_lane[lane]),
                .i_activation (activation_lane[lane]),
                .o_product    (product[lane])
            );

            assign tree[0][lane] = {{(TREE_W-PROD_W){product[lane][PROD_W-1]}},
                                     product[lane]};
        end
    endgenerate

    // 이진 덧셈 트리, P=64면 6단
    genvar level;
    genvar node;
    generate
        for (level = 0; level < TREE_LEVELS; level = level + 1) begin : g_tree_level
            for (node = 0; node < (P >> (level + 1)); node = node + 1) begin : g_tree_node
                assign tree[level+1][node] = $signed(tree[level][2*node]) +
                                             $signed(tree[level][2*node+1]);
            end
        end
    endgenerate

    assign tile_sum_tree = tree[TREE_LEVELS][0];
    assign tile_sum_ext  = {{(ACC_W-TREE_W){tile_sum_tree[TREE_W-1]}},
                            tile_sum_tree};
    // 검증용. 여러 tile로 된 행에서는 전체 합이 아니다
    assign o_tile_sum    = TILE_SUM_DEBUG ?
                           (PIPELINED ? (compute_fire ? tile_sum_ext : 'sd0)
                                      : tile_sum_ext) : 'sd0;

    // 첫 tile은 이전 합을 버리고 새로 시작한다
    assign accum_next = i_first_tile ? tile_sum_ext :
                       $signed(accum_bank[i_batch_idx]) + $signed(tile_sum_ext);

    generate
        if (PIPELINED == 0) begin : g_legacy
            integer batch;
            always @(posedge i_clk or negedge i_rstn) begin
                if (!i_rstn) begin
                    o_result           <= 'sd0;
                    o_result_batch_idx <= 'd0;
                    o_result_valid     <= 1'b0;
                    for (batch = 0; batch < MAX_BATCH; batch = batch + 1)
                        accum_bank[batch] <= 'sd0;
                end else begin
                    o_result_valid <= 1'b0;
                    if (compute_fire) begin
                        accum_bank[i_batch_idx] <= accum_next;
                        if (i_last_tile) begin
                            o_result           <= accum_next;
                            o_result_batch_idx <= i_batch_idx;
                            o_result_valid     <= 1'b1;
                        end
                    end
                end
            end
        end else begin : g_pipeline
            reg signed [PROD_W-1:0] product_q [0:P-1];
            reg valid_product_q, first_product_q, last_product_q;
            reg [BATCH_IDX_W-1:0] batch_product_q;

            // 덧셈 트리를 아래 절반(partial_q)과 위 절반(tile_sum_q)으로 나눈다
            localparam LOW_LEVELS = (TREE_LEVELS + 1) / 2;
            localparam GROUPS     = P >> LOW_LEVELS;
            localparam PART_W     = PROD_W + LOW_LEVELS;
            localparam HIGH_LEVELS = TREE_LEVELS - LOW_LEVELS;

            wire signed [PART_W-1:0] low_tree [0:LOW_LEVELS][0:P-1];
            reg  signed [PART_W-1:0] partial_q [0:GROUPS-1];
            wire signed [TREE_W-1:0] high_tree [0:HIGH_LEVELS][0:GROUPS-1];
            reg  signed [TREE_W-1:0] tile_sum_q;
            reg valid_partial_q, first_partial_q, last_partial_q;
            reg valid_sum_q, first_sum_q, last_sum_q;
            reg [BATCH_IDX_W-1:0] batch_partial_q, batch_sum_q;

            for (pipe_l = 0; pipe_l < P; pipe_l = pipe_l + 1) begin : g_low_leaf
                assign low_tree[0][pipe_l] =
                    {{(PART_W-PROD_W){product_q[pipe_l][PROD_W-1]}},
                      product_q[pipe_l]};
            end
            for (pipe_l = 0; pipe_l < LOW_LEVELS; pipe_l = pipe_l + 1) begin : g_low_level
                for (pipe_n = 0; pipe_n < (P >> (pipe_l+1)); pipe_n = pipe_n + 1) begin : g_low_node
                    assign low_tree[pipe_l+1][pipe_n] =
                        $signed(low_tree[pipe_l][2*pipe_n]) +
                        $signed(low_tree[pipe_l][2*pipe_n+1]);
                end
            end
            for (pipe_l = 0; pipe_l < GROUPS; pipe_l = pipe_l + 1) begin : g_high_leaf
                assign high_tree[0][pipe_l] =
                    {{(TREE_W-PART_W){partial_q[pipe_l][PART_W-1]}},
                      partial_q[pipe_l]};
            end
            for (pipe_l = 0; pipe_l < HIGH_LEVELS; pipe_l = pipe_l + 1) begin : g_high_level
                for (pipe_n = 0; pipe_n < (GROUPS >> (pipe_l+1)); pipe_n = pipe_n + 1) begin : g_high_node
                    assign high_tree[pipe_l+1][pipe_n] =
                        $signed(high_tree[pipe_l][2*pipe_n]) +
                        $signed(high_tree[pipe_l][2*pipe_n+1]);
                end
            end

            wire signed [ACC_W-1:0] tile_acc =
                {{(ACC_W-TREE_W){tile_sum_q[TREE_W-1]}}, tile_sum_q};
            wire signed [ACC_W-1:0] accum_pipe_next = first_sum_q ? tile_acc :
                $signed(accum_bank[batch_sum_q]) + $signed(tile_acc);

            integer k, group, batch;
            always @(posedge i_clk or negedge i_rstn) begin
                if (!i_rstn) begin
                    valid_product_q     <= 1'b0;
                    valid_partial_q     <= 1'b0;
                    valid_sum_q         <= 1'b0;
                    first_product_q     <= 1'b0;
                    first_partial_q     <= 1'b0;
                    first_sum_q         <= 1'b0;
                    last_product_q      <= 1'b0;
                    last_partial_q      <= 1'b0;
                    last_sum_q          <= 1'b0;
                    batch_product_q     <= 'd0;
                    batch_partial_q     <= 'd0;
                    batch_sum_q         <= 'd0;
                    o_result           <= 'sd0;
                    o_result_batch_idx <= 'd0;
                    o_result_valid     <= 1'b0;
                    for (batch = 0; batch < MAX_BATCH; batch = batch + 1)
                        accum_bank[batch] <= 'sd0;
                end else begin
                    valid_product_q <= compute_fire;
                    valid_partial_q <= valid_product_q;
                    valid_sum_q     <= valid_partial_q;
                    o_result_valid <= 1'b0;

                    if (compute_fire) begin
                        for (k = 0; k < P; k = k + 1)
                            product_q[k] <= product[k];
                        first_product_q <= i_first_tile;
                        last_product_q  <= i_last_tile;
                        batch_product_q <= i_batch_idx;
                    end
                    if (valid_product_q) begin
                        for (group = 0; group < GROUPS; group = group + 1)
                            partial_q[group] <= low_tree[LOW_LEVELS][group];
                        first_partial_q <= first_product_q;
                        last_partial_q  <= last_product_q;
                        batch_partial_q <= batch_product_q;
                    end
                    if (valid_partial_q) begin
                        tile_sum_q <= high_tree[HIGH_LEVELS][0];
                        first_sum_q <= first_partial_q;
                        last_sum_q  <= last_partial_q;
                        batch_sum_q <= batch_partial_q;
                    end
                    if (valid_sum_q) begin
                        accum_bank[batch_sum_q] <= accum_pipe_next;
                        if (last_sum_q) begin
                            o_result           <= accum_pipe_next;
                            o_result_batch_idx <= batch_sum_q;
                            o_result_valid     <= 1'b1;
                        end
                    end
                end
            end
        end
    endgenerate

endmodule
