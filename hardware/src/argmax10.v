`timescale 1ns / 1ps

// argmax10.v - 마지막 레이어 logit의 argmax
// softmax를 해도 순서가 같으므로 최댓값만 찾는다
// 각 이미지는 class 0..NUM_CLASSES-1 순서로 들어와야 한다. 이미지끼리는 섞여도 된다
// 동점이면 작은 class 번호 (> 비교)
module argmax10 #(
    parameter LOGIT_W      = 8,
    parameter MAX_BATCH    = 16,
    parameter BATCH_IDX_W  = (MAX_BATCH <= 1) ? 1 : $clog2(MAX_BATCH),
    parameter LAYER_W      = 2,
    parameter OUT_IDX_W    = 11,
    parameter integer NUM_CLASSES = 10,
    parameter CLASS_IDX_W  = (NUM_CLASSES <= 1) ? 1 : $clog2(NUM_CLASSES),
    parameter [LAYER_W-1:0] LAST_LAYER_ID = 2   // FC3
) (
    input                         i_clk,
    input                         i_rstn,

    // 엔진 결과. LAST_LAYER_ID가 아니면 무시한다
    input                         i_valid,
    input      [LAYER_W-1:0]      i_layer_id,
    input      [BATCH_IDX_W-1:0]  i_batch_idx,
    input      [OUT_IDX_W-1:0]    i_out_idx,
    input signed [LOGIT_W-1:0]    i_logit,

    // 이미지마다 한 번, 마지막 class가 들어온 다음 사이클
    output reg                    o_valid,
    output reg [BATCH_IDX_W-1:0]  o_batch_idx,
    output reg [CLASS_IDX_W-1:0]  o_class_idx,
    output reg signed [LOGIT_W-1:0] o_max_logit   // softmax 전 점수
);

    localparam [OUT_IDX_W-1:0] LAST_CLASS_IDX = NUM_CLASSES - 1;

    // 이미지별 현재 최댓값
    reg signed [LOGIT_W-1:0] max_logit_bank [0:MAX_BATCH-1];
    reg        [CLASS_IDX_W-1:0] max_class_bank [0:MAX_BATCH-1];

    wire final_layer_fire;
    wire first_class;
    wire last_class;
    wire choose_current;

    assign final_layer_fire = i_valid && (i_layer_id == LAST_LAYER_ID);
    assign first_class      = (i_out_idx == 'd0);
    assign last_class       = (i_out_idx == LAST_CLASS_IDX);
    assign choose_current   = first_class ||
                            ($signed(i_logit) > $signed(max_logit_bank[i_batch_idx]));

    integer batch;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_valid     <= 1'b0;
            o_batch_idx <= 'd0;
            o_class_idx <= 'd0;
            o_max_logit <= 'sd0;

            for (batch = 0; batch < MAX_BATCH; batch = batch + 1) begin
                max_logit_bank[batch] <= 'sd0;
                max_class_bank[batch] <= 'd0;
            end
        end else begin
            o_valid <= 1'b0;

            if (final_layer_fire) begin
                if (choose_current) begin
                    max_logit_bank[i_batch_idx] <= i_logit;
                    max_class_bank[i_batch_idx] <= i_out_idx[CLASS_IDX_W-1:0];

                    if (last_class) begin
                        o_valid     <= 1'b1;
                        o_batch_idx <= i_batch_idx;
                        o_class_idx <= i_out_idx[CLASS_IDX_W-1:0];
                        o_max_logit <= i_logit;
                    end
                end else if (last_class) begin
                    o_valid     <= 1'b1;
                    o_batch_idx <= i_batch_idx;
                    o_class_idx <= max_class_bank[i_batch_idx];
                    o_max_logit <= max_logit_bank[i_batch_idx];
                end
            end
        end
    end

endmodule
