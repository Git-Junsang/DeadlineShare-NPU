`timescale 1ns / 1ps

// tb_mac_trial - mac_trial_pipe3와 mac_trial_orig(mac.v)의 결과 비교
// 같은 입력을 엔진 순서(행 -> tile -> batch)로 준다. B 1..16, 행당 tile 1..32, 빈 사이클 랜덤
// 값과 순서가 같아야 한다 (pipe3은 3사이클 늦게 나온다)
module tb_mac_trial;
    localparam P = 64, ROWS = 400;

    reg clk = 1'b0, rstn = 1'b0;
    always #5 clk = ~clk;

    reg          valid, first, last;
    reg  [P*8-1:0] w, a;
    reg  [3:0]   bidx;
    wire signed [31:0] r0, r1;
    wire         v0, v1;

    mac_trial_orig  #(.P(P)) u0 (.i_clk(clk), .i_rstn(rstn), .i_valid(valid), .i_w(w), .i_a(a),
                                 .i_b(bidx), .i_first(first), .i_last(last), .o_result(r0), .o_valid(v0));
    mac_trial_pipe3 #(.P(P)) u1 (.i_clk(clk), .i_rstn(rstn), .i_valid(valid), .i_w(w), .i_a(a),
                                 .i_b(bidx), .i_first(first), .i_last(last), .o_result(r1), .o_valid(v1));

    // 결과를 나온 순서대로 모은다
    reg signed [31:0] q0 [0:16383];
    reg signed [31:0] q1 [0:16383];
    integer n0 = 0, n1 = 0;
    always @(posedge clk) begin
        if (v0) begin q0[n0] = r0; n0 = n0 + 1; end
        if (v1) begin q1[n1] = r1; n1 = n1 + 1; end
    end

    integer seed = 20261009;
    integer row, tile, b, B, T, k, errors = 0;

    function [P*8-1:0] rand_vec;
        input integer dummy;
        integer i;
        begin
            for (i = 0; i < P / 4; i = i + 1) rand_vec[i*32 +: 32] = $random(seed);
        end
    endfunction

    initial begin
        valid = 0; first = 0; last = 0; w = 0; a = 0; bidx = 0;
        repeat (3) @(negedge clk);
        rstn = 1'b1;
        for (row = 0; row < ROWS; row = row + 1) begin
            B = 1 + (($random(seed) & 32'h7fff_ffff) % 16);
            T = 1 + (($random(seed) & 32'h7fff_ffff) % 32);
            for (tile = 0; tile < T; tile = tile + 1) begin
                w = rand_vec(0);
                if (row % 7 == 0) w = {P{8'h80}};        // -128만 있는 경우
                for (b = 0; b < B; b = b + 1) begin
                    @(negedge clk);
                    valid = 1'b1; a = rand_vec(0); bidx = b;
                    first = (tile == 0); last = (tile == T - 1);
                    if (($random(seed) & 7) == 0) begin   // 빈 사이클
                        valid = 1'b0;
                        @(negedge clk);
                        valid = 1'b1;
                    end
                end
            end
        end
        @(negedge clk) valid = 1'b0;
        repeat (10) @(negedge clk);

        if (n0 != n1) errors = errors + 1;
        for (k = 0; k < n0 && k < n1; k = k + 1)
            if (q0[k] !== q1[k]) begin
                if (errors < 5) $display("ERROR result %0d: orig=%0d pipe3=%0d", k, q0[k], q1[k]);
                errors = errors + 1;
            end
        $display("SUMMARY results orig=%0d pipe3=%0d errors=%0d -> %s",
                 n0, n1, errors, errors == 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule
