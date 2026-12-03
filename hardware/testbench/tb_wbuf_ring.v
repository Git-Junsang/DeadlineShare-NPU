`timescale 1ns / 1ps

// tb_wbuf_ring - wbuf_ring + bias_table 랜덤 시험 (자체 검사)
// 할당: 행 길이와 간격이 랜덤. fill: 랜덤 지연 뒤 할당 순서대로
// 읽기: head descriptor 확인 -> 모든 word 비교 -> 랜덤 지연 뒤 release
//   head를 쓰는 중에 next 행(i_rd_next=1)도 읽고, release 사이클에 next 행 word 0도 읽는다
// n_active = 1, 2, 3, 5, 16, 0, 20 (0과 20은 1과 16으로 clamp)
//   5일 때는 동작 중에 CSR을 바꿔, 버퍼가 빌 때까지 반영되지 않는지 본다
// 끝에서 오류 플래그를 일부러 세우고 지운다
// 실행: bash hardware/testbench/run_tb.sh wbuf_ring
module tb_wbuf_ring;
    localparam P = 64, NMAX = 16, ROWS = 300, MAXSEQ = 8192;

    reg clk = 1'b0, rstn = 1'b0;
    always #5 clk = ~clk;

    // DUT
    reg  [4:0]   n_active;
    reg          alloc_en;
    reg          err_clr;
    reg          bload_valid;
    reg  [8:0]   bload_line;
    reg  [255:0] bload_data;
    reg          alloc;
    reg  [1:0]   a_layer;
    reg  [10:0]  a_out;
    reg  [5:0]   a_shift;
    reg  [6:0]   a_beats;
    reg  [11:0]  a_bidx;
    reg          fill_valid;
    reg  [255:0] fill_data;
    reg          rd_en;
    reg          rd_next;
    reg  [4:0]   rd_word;
    reg          release_;

    wire [4:0]   n_eff, used;
    wire         empty, can_alloc;
    wire [1:0]   err;
    wire         h_ready, h_par, n_ready;
    wire [1:0]   h_layer, n_layer;
    wire [10:0]  h_out, n_out;
    wire signed [31:0] h_bias, n_bias;
    wire [5:0]   h_shift, n_shift;
    wire [511:0] rd_data;

    wbuf_ring #(.P(P), .N_MAX(NMAX)) dut (
        .i_clk(clk), .i_rstn(rstn),
        .i_alloc_en(alloc_en), .i_n_active(n_active), .o_n_active(n_eff), .o_empty(empty), .o_used(used),
        .o_err(err), .i_err_clr(err_clr),
        .i_bload_valid(bload_valid), .i_bload_line(bload_line), .i_bload_data(bload_data),
        .o_can_alloc(can_alloc), .i_alloc(alloc), .i_alloc_layer(a_layer),
        .i_alloc_out(a_out), .i_alloc_shift(a_shift), .i_alloc_beats(a_beats),
        .i_alloc_bias_idx(a_bidx),
        .i_fill_valid(fill_valid), .i_fill_data(fill_data),
        .o_head_ready(h_ready), .o_head_layer(h_layer), .o_head_out(h_out),
        .o_head_bias(h_bias), .o_head_shift(h_shift), .o_head_parity(h_par),
        .o_next_ready(n_ready), .o_next_layer(n_layer), .o_next_out(n_out),
        .o_next_bias(n_bias), .o_next_shift(n_shift),
        .i_rd_en(rd_en), .i_rd_next(rd_next), .i_rd_word(rd_word), .o_rd_data(rd_data),
        .i_release(release_));

    // 기대값
    reg [31:0] bref [0:4095];
    reg [1:0]  d_layer [0:MAXSEQ-1];
    reg [10:0] d_out   [0:MAXSEQ-1];
    reg [5:0]  d_shift [0:MAXSEQ-1];
    reg [6:0]  d_beats [0:MAXSEQ-1];
    reg [11:0] d_bidx  [0:MAXSEQ-1];
    integer    d_ready_at [0:MAXSEQ-1];   // 이 사이클부터 fill 가능

    function [255:0] beat_pat;          // (행, beat, lane)마다 다른 값
        input integer seq, beat;
        integer k;
        begin
            for (k = 0; k < 8; k = k + 1)
                beat_pat[k*32 +: 32] = {seq[15:0], beat[7:0], k[7:0]} ^ 32'h5A5A_0000;
        end
    endfunction

    integer seed = 20261009;
    integer cyc = 0, errors = 0, rows_ok = 0, words_ok = 0, max_used = 0;
    integer alloc_seq, fill_seq, fill_beat, cons_seq, seq_end;
    integer c_state, c_word, c_wait, rd_pend_word, rd_pend;
    integer rd_hold_word, rd_pend_seq, rd_hold_seq, peeks = 0, w;
    reg     rd_hold;
    reg     par_exp;
    reg [4:0] n_prev;
    reg       prev_empty;
    integer k, phase_n;

    task fail(input [8*64-1:0] what);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("ERROR cyc=%0d seq=%0d: %0s", cyc, cons_seq, what);
        end
    endtask

    function [6:0] pick_beats;
        input integer r;
        begin
            case (r % 5)
                0: pick_beats = 25;   // FC1 행, 800 B
                1: pick_beats = 64;   // FC2 행, 2 KiB
                2: pick_beats = 16;   // FC3 행
                3: pick_beats = 1;
                default: pick_beats = 63;
            endcase
        end
    endfunction

    // 한 클록. negedge에서 출력을 확인하고 다음 입력을 정한다
    task step;
        integer r, b, beat;
        reg [255:0] exp_half;
        begin
            @(negedge clk);
            cyc = cyc + 1;
            alloc = 1'b0; fill_valid = 1'b0; rd_en = 1'b0; rd_next = 1'b0; release_ = 1'b0;

            // 지난 사이클에 요청한 읽기 확인
            if (rd_pend) begin
                for (b = 0; b < 2; b = b + 1) begin
                    beat = rd_pend_word * 2 + b;
                    if (beat < d_beats[rd_pend_seq]) begin
                        exp_half = beat_pat(rd_pend_seq, beat);
                        if (rd_data[b*256 +: 256] !== exp_half) fail("tile data");
                    end
                end
                words_ok = words_ok + 1;
                rd_hold = 1'b1; rd_hold_word = rd_pend_word; rd_hold_seq = rd_pend_seq;
                rd_pend = 0;
            end else if (rd_hold) begin
                // 새 읽기가 없으면 출력이 유지돼야 한다
                beat = rd_hold_word * 2;
                if (beat < d_beats[rd_hold_seq] && rd_data[255:0] !== beat_pat(rd_hold_seq, beat))
                    fail("read data not held");
                rd_hold = 1'b0;
            end

            // 항상 지켜야 하는 조건
            if (used > n_eff) fail("used > n_active");
            if (can_alloc && used >= n_eff) fail("can_alloc while full");
            if (n_eff == 1 && n_ready) fail("next_ready with one slot");
            if (err != 2'b00) fail("unexpected error flag");
            if (used > max_used) max_used = used;
            // n_active는 빈 사이클 바로 뒤에만 바뀐다
            if (n_eff != n_prev) begin
                if (!prev_empty) fail("CSR applied while busy");
                par_exp = 1'b0; n_prev = n_eff;
            end
            prev_empty = empty;

            // fill: 할당된 행을 지연 뒤 순서대로
            r = $random(seed);
            if (fill_seq < alloc_seq && cyc >= d_ready_at[fill_seq] && (r & 3) != 0) begin
                fill_valid = 1'b1;
                fill_data  = beat_pat(fill_seq, fill_beat);
                if (fill_beat == d_beats[fill_seq] - 1) begin
                    fill_seq = fill_seq + 1; fill_beat = 0;
                end else
                    fill_beat = fill_beat + 1;
            end

            // alloc_en을 가끔 내린다. 내리면 할당이 막혀야 한다
            if (!alloc_en && can_alloc) fail("can_alloc while alloc_en=0");
            alloc_en = (($random(seed) & 15) != 0);

            // 할당 쪽
            r = $random(seed);
            if (alloc_seq < seq_end && can_alloc && alloc_en && (r & 7) < 5) begin
                alloc   = 1'b1;
                a_layer = d_layer[alloc_seq]; a_out = d_out[alloc_seq];
                a_shift = d_shift[alloc_seq]; a_beats = d_beats[alloc_seq];
                a_bidx  = d_bidx[alloc_seq];
                d_ready_at[alloc_seq] = cyc + 1 + (($random(seed) & 32'h7fff_ffff) % 40);
                alloc_seq = alloc_seq + 1;
            end

            // 엔진 쪽
            r = $random(seed);
            case (c_state)
                0: if (cons_seq < seq_end && h_ready) begin
                       if (h_layer !== d_layer[cons_seq] || h_out !== d_out[cons_seq] ||
                           h_shift !== d_shift[cons_seq])           fail("head descriptor");
                       if (h_bias !== bref[d_bidx[cons_seq]])       fail("head bias");
                       if (h_par !== par_exp)                       fail("head parity");
                       if (n_ready && (n_out !== d_out[cons_seq + 1] ||
                           n_bias !== bref[d_bidx[cons_seq + 1]]))  fail("next descriptor");
                       c_word = 0; c_state = 1;
                   end
                1: begin
                       if (!h_ready) fail("head_ready dropped");
                       if ((r & 3) != 0) begin
                           rd_en = 1'b1; rd_word = c_word;
                           rd_pend = 1; rd_pend_word = c_word; rd_pend_seq = cons_seq;
                           c_word = c_word + 1;
                           if (c_word * 2 >= d_beats[cons_seq]) begin
                               c_state = 2; c_wait = ($random(seed) & 32'h7fff_ffff) % 4;
                           end
                       end else if (n_ready && (r & 12) == 0) begin
                           // head를 쓰는 중에 next 행 읽기
                           w = (($random(seed) & 32'h7fff_ffff) % ((d_beats[cons_seq + 1] + 1) / 2));
                           rd_en = 1'b1; rd_next = 1'b1; rd_word = w;
                           rd_pend = 1; rd_pend_word = w; rd_pend_seq = cons_seq + 1;
                           peeks = peeks + 1;
                       end
                   end
                2: if (!rd_pend) begin
                       if (c_wait == 0) begin
                           release_ = 1'b1;
                           if (n_ready && (r & 1)) begin
                               // handoff: release 사이클에 next 행 tile 0
                               rd_en = 1'b1; rd_next = 1'b1; rd_word = 0;
                               rd_pend = 1; rd_pend_word = 0; rd_pend_seq = cons_seq + 1;
                               peeks = peeks + 1;
                           end
                           rows_ok  = rows_ok + 1;
                           cons_seq = cons_seq + 1;
                           par_exp  = ~par_exp;
                           rd_hold  = 1'b0;
                           c_state  = 0;
                       end else
                           c_wait = c_wait - 1;
                   end
            endcase
        end
    endtask

    task run_phase(input integer n_set, input integer n_expect, input integer csr_poke);
        integer guard;
        begin
            n_active = n_set;
            step; step;
            if (n_eff !== n_expect) fail("n_active not applied/clamped");
            seq_end = seq_end + ROWS;
            guard = 0;
            while ((cons_seq < seq_end || !empty) && guard < 200000) begin
                if (csr_poke && cons_seq == seq_end - ROWS / 2) begin
                    n_active = 2;               // 동작 중이라 아직 반영되면 안 된다
                end
                step;
                guard = guard + 1;
            end
            if (guard >= 200000) fail("phase timeout");
            if (csr_poke) begin
                step; step;
                if (n_eff !== 2) fail("CSR not applied after empty");
            end
            $display("phase n_active=%0d -> %0d : rows %0d..%0d done, max_used=%0d, cycles=%0d",
                     n_set, n_eff, seq_end - ROWS, seq_end - 1, max_used, cyc);
            max_used = 0;
        end
    endtask

    initial begin
        n_active = 1; alloc_en = 0; err_clr = 0; bload_valid = 0; alloc = 0; fill_valid = 0;
        rd_en = 0; rd_next = 0; rd_word = 0; release_ = 0;
        a_layer = 0; a_out = 0; a_shift = 0; a_beats = 0; a_bidx = 0;
        alloc_seq = 0; fill_seq = 0; fill_beat = 0; cons_seq = 0; seq_end = 0;
        c_state = 0; rd_pend = 0; rd_hold = 0; par_exp = 0; n_prev = NMAX; prev_empty = 1;

        for (k = 0; k < MAXSEQ; k = k + 1) begin
            d_layer[k] = k % 3;
            d_out[k]   = (k * 7) % 2048;
            d_shift[k] = k % 64;
            d_beats[k] = pick_beats($random(seed) & 32'h7fff_ffff);
            d_bidx[k]  = $random(seed);
        end
        for (k = 0; k < 4096; k = k + 1) bref[k] = $random(seed);

        repeat (3) @(negedge clk);
        rstn = 1'b1;

        // bias table 적재 (512줄 x 8개, alloc_en=0)
        for (k = 0; k < 512; k = k + 1) begin
            @(negedge clk);
            bload_valid = 1'b1; bload_line = k;
            bload_data = {bref[k*8+7], bref[k*8+6], bref[k*8+5], bref[k*8+4],
                          bref[k*8+3], bref[k*8+2], bref[k*8+1], bref[k*8]};
        end
        @(negedge clk) bload_valid = 1'b0;

        run_phase(1,  1,  0);
        run_phase(2,  2,  0);
        run_phase(3,  3,  0);
        run_phase(5,  5,  1);   // 동작 중 CSR을 2로 바꾼다
        run_phase(16, 16, 0);
        run_phase(0,  1,  0);   // clamp
        run_phase(20, 16, 0);   // clamp

        // 오류 플래그: 행 없이 fill, 빈 상태에서 release. 그다음 clear
        @(negedge clk) fill_valid = 1'b1;
        @(negedge clk) begin fill_valid = 1'b0; release_ = 1'b1; end
        @(negedge clk) release_ = 1'b0;
        @(negedge clk);
        if (err !== 2'b11) begin errors = errors + 1; $display("ERROR error flags = %b", err); end
        err_clr = 1'b1;
        @(negedge clk) err_clr = 1'b0;
        @(negedge clk);
        if (err !== 2'b00) begin errors = errors + 1; $display("ERROR error clear failed"); end

        $display("SUMMARY rows=%0d words=%0d next_reads=%0d errors=%0d -> %s",
                 rows_ok, words_ok, peeks, errors, (errors == 0 && peeks > 0) ? "PASS" : "FAIL");
        $finish;
    end
endmodule
