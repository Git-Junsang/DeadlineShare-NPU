`timescale 1ns / 1ps

// mac_pipe_trial - mac 파이프라인 시험 (실험 전용, P=64)
//   mac_trial_orig  : mac.v 그대로, 입력만 레지스터로 받는다
//   mac_trial_pipe3 : 레지스터 3단 추가 (곱 | 덧셈 64->8 | 덧셈 8->1 | 누산)
//                     결과가 3사이클 늦고 MAC은 매 사이클 1회
// 합성: scripts/synth_trials.tcl, 결과 비교: tb/tb_mac_trial.v
module mac_trial_orig #(parameter P = 64) (
    input                     i_clk,
    input                     i_rstn,
    input                     i_valid,
    input      [P*8-1:0]      i_w,
    input      [P*8-1:0]      i_a,
    input      [3:0]          i_b,
    input                     i_first,
    input                     i_last,
    output signed [31:0]      o_result,
    output                    o_valid
);
    reg v; reg [P*8-1:0] w, a; reg [3:0] b; reg f, l;
    always @(posedge i_clk) begin
        v <= i_valid; w <= i_w; a <= i_a; b <= i_b; f <= i_first; l <= i_last;
    end
    mac #(.P(P)) u (
        .i_clk(i_clk), .i_rstn(i_rstn), .i_weight_valid(v), .i_weight(w),
        .i_act_valid(v), .i_batch_idx(b), .i_first_tile(f), .i_last_tile(l),
        .i_activation(a), .o_result(o_result), .o_result_batch_idx(),
        .o_result_valid(o_valid), .o_tile_sum());
endmodule

module mac_trial_pipe3 #(parameter P = 64) (
    input                     i_clk,
    input                     i_rstn,
    input                     i_valid,
    input      [P*8-1:0]      i_w,
    input      [P*8-1:0]      i_a,
    input      [3:0]          i_b,
    input                     i_first,
    input                     i_last,
    output reg signed [31:0]  o_result,
    output reg                o_valid
);
    // 입력 레지스터
    reg v0; reg [P*8-1:0] w, a; reg [3:0] b0; reg f0, l0;
    always @(posedge i_clk) begin
        v0 <= i_valid; w <= i_w; a <= i_a; b0 <= i_b; f0 <= i_first; l0 <= i_last;
    end

    // 1단: 곱
    reg signed [15:0] prod [0:P-1];
    reg v1; reg [3:0] b1; reg f1, l1;
    integer k;
    always @(posedge i_clk) begin
        for (k = 0; k < P; k = k + 1)
            prod[k] <= $signed(w[k*8 +: 8]) * $signed(a[k*8 +: 8]);
        v1 <= v0; b1 <= b0; f1 <= f0; l1 <= l0;
    end

    // 2단: 64 -> 8
    reg signed [18:0] ps [0:P/8-1];
    reg v2; reg [3:0] b2; reg f2, l2;
    integer g, j;
    reg signed [18:0] t;
    always @(posedge i_clk) begin
        for (g = 0; g < P/8; g = g + 1) begin
            t = 0;
            for (j = 0; j < 8; j = j + 1) t = t + prod[g*8 + j];
            ps[g] <= t;
        end
        v2 <= v1; b2 <= b1; f2 <= f1; l2 <= l1;
    end

    // 3단: 8 -> 1
    reg signed [21:0] ts;
    reg v3; reg [3:0] b3; reg f3, l3;
    reg signed [21:0] u;
    always @(posedge i_clk) begin
        u = 0;
        for (g = 0; g < P/8; g = g + 1) u = u + ps[g];
        ts <= u; v3 <= v2; b3 <= b2; f3 <= f2; l3 <= l2;
    end

    // 4단: batch별 누산 (1사이클)
    reg signed [31:0] bank [0:15];
    wire signed [31:0] ts_ext = {{10{ts[21]}}, ts};
    wire signed [31:0] nxt = f3 ? ts_ext : bank[b3] + ts_ext;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_valid  <= 1'b0;
            o_result <= 'sd0;
        end else begin
            o_valid <= v3 && l3;
            if (v3 && l3) o_result <= nxt;
        end
    end
    always @(posedge i_clk)
        if (v3) bank[b3] <= nxt;
endmodule
