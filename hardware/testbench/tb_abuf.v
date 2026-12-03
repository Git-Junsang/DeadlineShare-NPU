`timescale 1ns / 1ps

// tb_abuf - abuf 랜덤 시험 (자체 검사)
// batch마다 in_sel = batch % 2, batch 크기 1..16
//   layer 0: IN[sel] 읽기 | H1 쓰기 | 다음 batch를 IN[!sel]에 적재
//   layer 1: H1 읽기      | H2 쓰기 (IN[sel] 자리)
//   layer 2: H2 읽기      | logit 쓰기 (IN[sel]의 H2 뒤)
//   layer 3: logit 읽기
// 읽기, 결과 쓰기, 적재가 랜덤 간격으로 겹친다. 결과 순서는 엔진과 같다(뉴런마다 batch 순)
// 모든 읽기를 byte 모델과 비교한다. 다음 batch 입력도 그 batch가 읽을 때 비교하므로
// H2와 logit 쓰기가 반대쪽 IN을 망가뜨리면 걸린다
// 실행: bash hardware/testbench/run_tb.sh abuf
module tb_abuf;
    localparam P = 64, MAXB = 16, NBATCH = 6;
    localparam IN_B = 13 * 64, H1_B = 2048;

    reg clk = 1'b0, rstn = 1'b0;
    always #5 clk = ~clk;

    reg          in_sel;
    reg          rd_en;
    reg  [1:0]   rd_layer;
    reg  [3:0]   rd_batch;
    reg  [7:0]   rd_tile;
    wire         rd_valid;
    wire [1:0]   rd_layer_o;
    wire [3:0]   rd_batch_o;
    wire [7:0]   rd_tile_o;
    wire [511:0] rd_data;
    reg          res_valid;
    reg  [1:0]   res_buf;
    reg  [3:0]   res_batch;
    reg  [10:0]  res_out;
    reg  [7:0]   res_data;
    reg          ld_valid, ld_sel;
    reg  [3:0]   ld_batch;
    reg  [7:0]   ld_tile;
    reg  [511:0] ld_data;
    wire         ld_ready;

    abuf #(.P(P), .MAX_BATCH(MAXB)) dut (
        .i_clk(clk), .i_rstn(rstn), .i_in_sel(in_sel),
        .i_rd_en(rd_en), .i_rd_layer(rd_layer), .i_rd_batch(rd_batch), .i_rd_tile(rd_tile),
        .o_rd_valid(rd_valid), .o_rd_layer(rd_layer_o), .o_rd_batch(rd_batch_o),
        .o_rd_tile(rd_tile_o), .o_rd_data(rd_data),
        .i_res_valid(res_valid), .i_res_buf(res_buf), .i_res_batch(res_batch),
        .i_res_out(res_out), .i_res_data(res_data),
        .i_ld_valid(ld_valid), .i_ld_sel(ld_sel), .i_ld_batch(ld_batch),
        .i_ld_tile(ld_tile), .i_ld_data(ld_data), .o_ld_ready(ld_ready));

    // byte 모델
    reg [7:0] INm [0:2*MAXB*IN_B-1];   // [sel][batch][byte]
    reg [7:0] H1m [0:MAXB*H1_B-1];     // [batch][byte]

    function integer in_ix;  input integer sel, b, byt; in_ix = (sel * MAXB + b) * IN_B + byt; endfunction
    function integer h1_ix;  input integer b, byt;      h1_ix = b * H1_B + byt;               endfunction

    // 지금 in_sel에서 (layer, batch, tile)을 읽을 때의 기대값
    function [511:0] expect_word;
        input integer layer, b, tile;
        integer i;
        begin
            for (i = 0; i < 64; i = i + 1)
                case (layer)
                    0, 2: expect_word[i*8 +: 8] = INm[in_ix(in_sel, b, tile * 64 + i)];
                    1:    expect_word[i*8 +: 8] = H1m[h1_ix(b, tile * 64 + i)];
                    default: expect_word[i*8 +: 8] = INm[in_ix(in_sel, b, 512 + tile * 64 + i)];
                endcase
        end
    endfunction

    integer seed = 20261009;
    integer cyc = 0, errors = 0, reads_ok = 0, writes = 0, loads = 0, ld_waits = 0;

    // 현재 phase에서 할 일
    integer B, Bnext, r_layer, r_tiles, r_idx, r_total;
    integer w_buf, w_nout, w_idx, w_total;
    integer l_idx, l_total, l_sel;
    reg [511:0] exp_q;
    reg [1:0]   exp_layer;
    reg [3:0]   exp_batch;
    reg [7:0]   exp_tile;
    reg         rd_pend, hold_chk;

    task fail(input [8*48-1:0] what);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("ERROR cyc=%0d: %0s", cyc, what);
        end
    endtask

    task step;
        integer r, i, b, o, t;
        reg [511:0] w;
        begin
            @(negedge clk);
            cyc = cyc + 1;

            // 지난 사이클 읽기 확인. 그다음 사이클에는 값이 유지되는지 본다
            if (rd_pend) begin
                if (!rd_valid || rd_layer_o !== exp_layer || rd_batch_o !== exp_batch ||
                    rd_tile_o !== exp_tile)   fail("read tags");
                if (rd_data !== exp_q)        fail("read data");
                reads_ok = reads_ok + 1;
                rd_pend = 1'b0; hold_chk = 1'b1;
            end else if (hold_chk) begin
                if (rd_data !== exp_q)        fail("read data not held");
                hold_chk = 1'b0;
            end
            rd_en = 1'b0; res_valid = 1'b0; ld_valid = 1'b0;

            // 결과 쓰기 (뉴런마다 batch 순)
            r = $random(seed);
            if (w_idx < w_total && (r & 3) != 0) begin
                o = w_idx / B; b = w_idx % B;
                res_valid = 1'b1; res_buf = w_buf; res_batch = b; res_out = o;
                res_data = $random(seed);
                case (w_buf)
                    1:       H1m[h1_ix(b, o)] = res_data;
                    2:       INm[in_ix(in_sel, b, o)] = res_data;
                    default: INm[in_ix(in_sel, b, 512 + o)] = res_data;
                endcase
                w_idx = w_idx + 1; writes = writes + 1;
            end

            // 입력 적재 (다음 batch, 반대쪽 IN). 결과를 쓰는 사이클에는 기다린다
            if (l_idx < l_total) begin
                b = l_idx / 13; t = l_idx % 13;
                ld_valid = 1'b1; ld_sel = l_sel; ld_batch = b; ld_tile = t;
                for (i = 0; i < 16; i = i + 1) w[i*32 +: 32] = $random(seed);
                ld_data = w;
                if (!res_valid) begin
                    for (i = 0; i < 64; i = i + 1)
                        INm[in_ix(l_sel, b, t * 64 + i)] = w[i*8 +: 8];
                    l_idx = l_idx + 1; loads = loads + 1;
                end else
                    ld_waits = ld_waits + 1;
            end

            // 읽기
            r = $random(seed);
            if (r_idx < r_total && (r & 3) != 0) begin
                b = r_idx / r_tiles; t = r_idx % r_tiles;
                rd_en = 1'b1; rd_layer = r_layer; rd_batch = b; rd_tile = t;
                exp_q = expect_word(r_layer, b, t);
                exp_layer = r_layer; exp_batch = b; exp_tile = t;
                rd_pend = 1'b1;
                r_idx = r_idx + 1;
            end

            #1;
            if (ld_ready !== !res_valid) fail("ld_ready != !res_valid");
        end
    endtask

    task phase(input integer layer, input integer tiles, input integer wbuf, input integer nout);
        begin
            r_layer = layer; r_tiles = tiles; r_idx = 0; r_total = B * tiles;
            w_buf = wbuf; w_nout = nout; w_idx = 0; w_total = (wbuf == 0) ? 0 : B * nout;
            while (r_idx < r_total || w_idx < w_total || rd_pend) step;
        end
    endtask

    task load_all(input integer sel, input integer nb);
        begin
            l_sel = sel; l_idx = 0; l_total = nb * 13;
        end
    endtask

    integer k;
    initial begin
        in_sel = 0; rd_en = 0; res_valid = 0; ld_valid = 0;
        rd_layer = 0; rd_batch = 0; rd_tile = 0; res_buf = 0; res_batch = 0;
        res_out = 0; res_data = 0; ld_sel = 0; ld_batch = 0; ld_tile = 0; ld_data = 0;
        rd_pend = 0; hold_chk = 0; r_idx = 0; r_total = 0; w_idx = 0; w_total = 0;
        l_idx = 0; l_total = 0; B = 1;
        repeat (3) @(negedge clk);
        rstn = 1'b1;

        // 첫 batch 입력을 IN0에
        Bnext = 1 + (($random(seed) & 32'h7fff_ffff) % MAXB);
        load_all(0, Bnext);
        while (l_idx < l_total) step;

        for (k = 0; k < NBATCH; k = k + 1) begin
            B = Bnext;
            in_sel = k % 2;
            Bnext = (k == NBATCH - 2) ? MAXB : 1 + (($random(seed) & 32'h7fff_ffff) % MAXB);
            if (k + 1 < NBATCH) load_all((k + 1) % 2, Bnext);

            phase(0, 13, 1, 2048);   // IN 읽기, H1 쓰기
            phase(1, 32, 2, 512);    // H1 읽기, H2 쓰기
            phase(2,  8, 3, 10);     // H2 읽기, logit 쓰기
            phase(3,  1, 0, 0);      // logit 읽기
            while (l_idx < l_total) step;
            $display("batch %0d: in_sel=%0d B=%0d reads=%0d writes=%0d loads=%0d cyc=%0d",
                     k, in_sel, B, reads_ok, writes, loads, cyc);
        end
        $display("SUMMARY reads=%0d result_writes=%0d loads=%0d load_waits=%0d errors=%0d -> %s",
                 reads_ok, writes, loads, ld_waits, errors, errors == 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule
