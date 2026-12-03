`timescale 1ns / 1ps

// qaunt.v - bias 덧셈, requantize, ReLU, INT8 포화 (모듈 이름 quant)
//   o_data = sat8(relu((i_accum + i_bias) >>> i_shift))
// bias는 누산기 스케일(S_act * S_weight)로 미리 바꿔 둔다. 곱셈기 없이 산술 shift만 쓴다
// PIPELINED=0: 1사이클, PIPELINED=1: 3사이클 (bias, shift, 포화). ready/역압 없음
module quant #(
    parameter ACC_W       = 32,
    parameter PIPELINED   = 0,
    parameter OUT_W       = 8,
    parameter SHIFT_W     = 6,   // shift 0..63
    parameter BATCH_IDX_W = 4,
    parameter OUT_IDX_W   = 11
) (
    input                         i_clk,
    input                         i_rstn,

    // MAC 결과와 쓸 위치
    input                         i_valid,
    input      [BATCH_IDX_W-1:0] i_batch_idx,
    input      [OUT_IDX_W-1:0]   i_out_idx,
    input signed [ACC_W-1:0]     i_accum,
    input signed [ACC_W-1:0]     i_bias,
    input      [SHIFT_W-1:0]     i_shift,
    input                         i_relu_enable,   // FC3는 0

    // INT8 결과
    output reg                    o_valid,
    output reg [BATCH_IDX_W-1:0] o_batch_idx,
    output reg [OUT_IDX_W-1:0]   o_out_idx,
    output reg signed [OUT_W-1:0] o_data
);

    localparam integer OUT_MAX_I =  (1 << (OUT_W - 1)) - 1;
    localparam integer OUT_MIN_I = -(1 << (OUT_W - 1));

    wire signed [ACC_W-1:0] biased_acc;
    wire signed [ACC_W-1:0] shifted_acc;
    // 범위 확인 전에 자르면 부호가 뒤집히므로 ACC_W 폭을 유지한다
    reg  signed [ACC_W-1:0] saturated_acc;

    assign biased_acc  = $signed(i_accum) + $signed(i_bias);

    assign shifted_acc = $signed(biased_acc) >>> i_shift;

    always @* begin
        if (i_relu_enable) begin
            if ($signed(shifted_acc) <= 0)
                saturated_acc = 'sd0;
            else if ($signed(shifted_acc) > OUT_MAX_I)
                saturated_acc = OUT_MAX_I;
            else
                saturated_acc = shifted_acc;
        end else begin
            if ($signed(shifted_acc) > OUT_MAX_I)
                saturated_acc = OUT_MAX_I;
            else if ($signed(shifted_acc) < OUT_MIN_I)
                saturated_acc = OUT_MIN_I;
            else
                saturated_acc = shifted_acc;
        end
    end

    generate
        if (PIPELINED == 0) begin : g_legacy
            always @(posedge i_clk or negedge i_rstn) begin
                if (!i_rstn) begin
                    o_valid     <= 1'b0;
                    o_batch_idx <= 'd0;
                    o_out_idx   <= 'd0;
                    o_data      <= 'sd0;
                end else begin
                    o_valid <= i_valid;
                    if (i_valid) begin
                        o_batch_idx <= i_batch_idx;
                        o_out_idx   <= i_out_idx;
                        o_data      <= saturated_acc[OUT_W-1:0];
                    end
                end
            end
        end else begin : g_pipeline
            // Q0: bias 덧셈
            reg signed [ACC_W-1:0] bias_q;
            reg [SHIFT_W-1:0] shift_q;
            reg relu_q0;
            reg [BATCH_IDX_W-1:0] batch_q0;
            reg [OUT_IDX_W-1:0] out_q0;
            reg valid_q0;

            // Q1: 산술 shift
            reg signed [ACC_W-1:0] shifted_q;
            reg relu_q1;
            reg [BATCH_IDX_W-1:0] batch_q1;
            reg [OUT_IDX_W-1:0] out_q1;
            reg valid_q1;

            // Q2: ReLU, 포화
            reg signed [ACC_W-1:0] clipped_q;
            always @* begin
                if (relu_q1) begin
                    if ($signed(shifted_q) <= 0)
                        clipped_q = 'sd0;
                    else if ($signed(shifted_q) > OUT_MAX_I)
                        clipped_q = OUT_MAX_I;
                    else
                        clipped_q = shifted_q;
                end else begin
                    if ($signed(shifted_q) > OUT_MAX_I)
                        clipped_q = OUT_MAX_I;
                    else if ($signed(shifted_q) < OUT_MIN_I)
                        clipped_q = OUT_MIN_I;
                    else
                        clipped_q = shifted_q;
                end
            end

            always @(posedge i_clk or negedge i_rstn) begin
                if (!i_rstn) begin
                    valid_q0    <= 1'b0;
                    valid_q1    <= 1'b0;
                    relu_q0     <= 1'b0;
                    relu_q1     <= 1'b0;
                    batch_q0    <= 'd0;
                    batch_q1    <= 'd0;
                    out_q0      <= 'd0;
                    out_q1      <= 'd0;
                    shift_q     <= 'd0;
                    o_valid     <= 1'b0;
                    o_batch_idx <= 'd0;
                    o_out_idx   <= 'd0;
                    o_data      <= 'sd0;
                end else begin
                    valid_q0 <= i_valid;
                    valid_q1 <= valid_q0;
                    o_valid  <= valid_q1;

                    if (i_valid) begin
                        bias_q   <= $signed(i_accum) + $signed(i_bias);
                        shift_q  <= i_shift;
                        relu_q0  <= i_relu_enable;
                        batch_q0 <= i_batch_idx;
                        out_q0   <= i_out_idx;
                    end
                    if (valid_q0) begin
                        shifted_q <= $signed(bias_q) >>> shift_q;
                        relu_q1   <= relu_q0;
                        batch_q1  <= batch_q0;
                        out_q1    <= out_q0;
                    end
                    if (valid_q1) begin
                        o_data      <= clipped_q[OUT_W-1:0];
                        o_batch_idx <= batch_q1;
                        o_out_idx   <= out_q1;
                    end
                end
            end
        end
    endgenerate

endmodule
