`timescale 1ns / 1ps

// tb_buf_sys - 버퍼 시스템 시험: DDR -> DMA -> wbuf_ring -> fc_engine_pipe <-> abuf
// $readmemh가 루트 기준 상대 경로라 프로젝트 루트에서 실행한다
// plusarg [기본값]
//   N=[2] slot 수  B=[1] batch 크기  NB=[1] 연속 batch 수  XPF=[0] batch 간 프리페치
//   LAT=[20] RATE=[6466] REFP=[780] REFL=[26]  SH0/SH1/SH2=[8] requant shift
//   INFILE=<파일>  DUMP=<파일>  TAG=<문자열>
module tb_buf_sys;
    localparam P = 64, DW = 8, MAXB = 16, BIW = 4, BCW = 5, LW = 2;
    localparam OIW = 11, OCW = 12, TIW = 8, LCW = 7, NMAX = 16, SLOTW = 32;
    localparam WPATH = "software/model_weights/M_big/ddr3_weight/";
    localparam BPATH = "software/model_weights/M_big/ddr3_bias/";

    reg clk = 1'b0, rstn = 1'b0;
    always #5 clk = ~clk;

    integer N, B, NB, XPF, LAT, RATE, REFP, REFL, SH0, SH1, SH2, DUMPEN;
    reg [8*256-1:0] infile, dumpfile, tag;
    integer fd;

    // DDR, DMA, ring
    wire        req_valid, req_ready, rd_valid;
    wire [16:0] req_addr;
    wire [7:0]  req_len;
    wire [255:0] rd_data;
    wire [63:0] ddr_beats, ddr_ref;
    reg  [31:0] pass_allow;

    ddr_model u_ddr (
        .i_clk(clk), .i_rstn(rstn), .lat(LAT), .rate(RATE), .ref_per(REFP), .ref_len(REFL),
        .i_req_valid(req_valid), .i_req_addr(req_addr), .i_req_len(req_len),
        .o_req_ready(req_ready), .o_rd_valid(rd_valid), .o_rd_data(rd_data),
        .o_beats(ddr_beats), .o_ref_cycles(ddr_ref));

    wire can_alloc, alloc;
    wire [1:0]  alloc_layer;
    wire [10:0] alloc_out;
    wire [5:0]  alloc_shift;
    wire [6:0]  alloc_beats;
    wire [11:0] alloc_bidx;
    wire [63:0] dma_blocked;

    wdma_model u_dma (
        .i_clk(clk), .i_rstn(rstn), .i_npass(NB), .i_pass_allow(pass_allow), .i_xpf(XPF[0]),
        .i_shift0(SH0[5:0]), .i_shift1(SH1[5:0]), .i_shift2(SH2[5:0]),
        .i_can_alloc(can_alloc), .o_alloc(alloc), .o_alloc_layer(alloc_layer),
        .o_alloc_out(alloc_out), .o_alloc_shift(alloc_shift), .o_alloc_beats(alloc_beats),
        .o_alloc_bias_idx(alloc_bidx),
        .o_req_valid(req_valid), .o_req_addr(req_addr), .o_req_len(req_len),
        .i_req_ready(req_ready), .o_blocked_cycles(dma_blocked));

    wire        head_ready, head_parity, next_ready;
    wire [1:0]  head_layer, next_layer;
    wire [10:0] head_out, next_out;
    wire signed [31:0] head_bias, next_bias;
    wire [5:0]  head_shift, next_shift;
    wire        ring_rd_en, ring_release;
    wire [4:0]  ring_rd_word;
    wire [P*DW-1:0] ring_rd_data;
    wire [4:0]  ring_used, ring_n_eff;
    wire [1:0]  ring_err;
    wire        ring_empty;
    reg  [4:0]  n_active;
    reg         alloc_en;
    reg         bload_valid;
    reg  [8:0]  bload_line;
    reg  [255:0] bload_data;

    wbuf_ring #(.P(P), .SLOT_WORDS(SLOTW), .N_MAX(NMAX)) u_ring (
        .i_clk(clk), .i_rstn(rstn),
        .i_alloc_en(alloc_en), .i_n_active(n_active), .o_n_active(ring_n_eff), .o_empty(ring_empty),
        .o_used(ring_used), .o_err(ring_err), .i_err_clr(1'b0),
        .i_bload_valid(bload_valid), .i_bload_line(bload_line), .i_bload_data(bload_data),
        .o_can_alloc(can_alloc), .i_alloc(alloc), .i_alloc_layer(alloc_layer),
        .i_alloc_out(alloc_out), .i_alloc_shift(alloc_shift), .i_alloc_beats(alloc_beats),
        .i_alloc_bias_idx(alloc_bidx),
        .i_fill_valid(rd_valid), .i_fill_data(rd_data),
        .o_head_ready(head_ready), .o_head_layer(head_layer), .o_head_out(head_out),
        .o_head_bias(head_bias), .o_head_shift(head_shift), .o_head_parity(head_parity),
        .o_next_ready(next_ready), .o_next_layer(next_layer), .o_next_out(next_out),
        .o_next_bias(next_bias), .o_next_shift(next_shift),
        .i_rd_en(ring_rd_en), .i_rd_next(1'b0), .i_rd_word(ring_rd_word), .o_rd_data(ring_rd_data),
        .i_release(ring_release));

    // activation 버퍼
    wire          a_rd_en;
    wire [1:0]    a_rd_layer;
    wire [3:0]    a_rd_batch;
    wire [7:0]    a_rd_tile;
    wire          a_valid;
    wire [1:0]    a_layer;
    wire [3:0]    a_batch;
    wire [7:0]    a_tile;
    wire [P*DW-1:0] a_data;
    wire          res_valid;
    wire [1:0]    res_layer, res_dst;
    wire [3:0]    res_batch;
    wire [10:0]   res_out;
    wire signed [7:0] res_data;
    wire          ld_ready;
    reg           in_sel;

    // 입력 적재: batch가 도는 동안 다음 batch 이미지를 ld_sel 영역에 쓴다
    // 결과를 쓰는 사이클에는 기다린다
    reg  [P*DW-1:0] in_words [0:MAXB*13-1];
    reg           ld_active, ld_sel;
    integer       ld_idx;
    wire          ld_valid = ld_active;
    wire [3:0]    ld_batch = ld_idx / 13;
    wire [7:0]    ld_tile  = ld_idx % 13;
    wire [P*DW-1:0] ld_data = in_words[ld_idx];
    reg  [63:0]   ld_stall;
    always @(posedge clk)
        if (ld_active) begin
            if (!ld_ready) ld_stall <= ld_stall + 1;
            else if (ld_idx == B * 13 - 1) ld_active <= 1'b0;
            else ld_idx <= ld_idx + 1;
        end

    task load_inputs(input sel);
        begin
            @(negedge clk);
            ld_sel = sel; ld_idx = 0; ld_active = 1'b1;
        end
    endtask

    abuf #(.P(P), .MAX_BATCH(MAXB)) u_abuf (
        .i_clk(clk), .i_rstn(rstn), .i_in_sel(in_sel),
        .i_rd_en(a_rd_en), .i_rd_layer(a_rd_layer), .i_rd_batch(a_rd_batch), .i_rd_tile(a_rd_tile),
        .o_rd_valid(a_valid), .o_rd_layer(a_layer), .o_rd_batch(a_batch), .o_rd_tile(a_tile),
        .o_rd_data(a_data),
        .i_res_valid(res_valid), .i_res_buf(res_dst), .i_res_batch(res_batch),
        .i_res_out(res_out), .i_res_data(res_data),
        .i_ld_valid(ld_valid), .i_ld_sel(ld_sel), .i_ld_batch(ld_batch), .i_ld_tile(ld_tile),
        .i_ld_data(ld_data), .o_ld_ready(ld_ready));

    // 엔진
    reg          start;
    reg  [1:0]   c_layer;
    reg  [11:0]  c_n_out;
    reg  [7:0]   c_tiles;
    reg  [6:0]   c_lanes;
    reg  [4:0]   c_batch;
    reg          c_relu;
    wire         busy, done, fire, cls_valid;
    wire [3:0]   cls_batch, cls_idx;
    wire signed [7:0] cls_logit;
    wire         eng_wait_row;   // 가중치 행을 기다리는 사이클

    wire [7:0] wtile;
    fc_engine_pipe #(.P(P), .MAX_BATCH(MAXB), .BATCH_IDX_W(BIW), .BATCH_CNT_W(BCW),
                     .OUT_IDX_W(OIW), .OUT_CNT_W(OCW), .TILE_IDX_W(TIW),
                     .LANE_CNT_W(LCW)) u_eng (
        .i_clk(clk), .i_rstn(rstn), .i_start(start), .i_layer_id(c_layer),
        .i_n_out(c_n_out), .i_num_tiles(c_tiles), .i_last_valid_lanes(c_lanes),
        .i_batch_count(c_batch), .i_relu_enable(c_relu),
        .i_row_ready(head_ready), .i_row_layer(head_layer), .i_row_out(head_out),
        .i_row_bias(head_bias), .i_row_shift(head_shift),
        .o_wrd_en(ring_rd_en), .o_wrd_tile(wtile), .i_wrd_data(ring_rd_data),
        .o_release(ring_release),
        .o_ard_en(a_rd_en), .o_ard_layer(a_rd_layer), .o_ard_batch(a_rd_batch),
        .o_ard_tile(a_rd_tile), .i_ard_data(a_data),
        .o_result_valid(res_valid), .o_result_layer_id(res_layer),
        .o_result_dst_act_buf_id(res_dst), .o_result_batch_idx(res_batch),
        .o_result_out_idx(res_out), .o_result_data(res_data),
        .o_class_valid(cls_valid), .o_class_batch_idx(cls_batch),
        .o_class_idx(cls_idx), .o_class_max_logit(cls_logit),
        .o_busy(busy), .o_done(done), .o_mac_fire(fire), .o_stall(eng_wait_row));
    assign ring_rd_word = wtile[4:0];

    // 카운터
    reg [63:0] cyc, fires, wait_row, first_fire;
    reg        seen_fire;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (fire) fires <= fires + 1;
        if (busy && eng_wait_row) wait_row <= wait_row + 1;
        if (fire && !seen_fire) begin
            first_fire <= cyc;
            seen_fire  <= 1'b1;
        end
        if (DUMPEN && res_valid)
            $fdisplay(fd, "R %0d %0d %0d %0d", res_layer, res_batch, res_out, res_data);
        if (DUMPEN && cls_valid)
            $fdisplay(fd, "C %0d %0d %0d", cls_batch, cls_idx, cls_logit);
    end

    reg [255:0] bias_lines [0:321];
    reg [63:0] t0, t_layer [0:2], fires0, wait0, beats0, blk0, ref0;
    integer k, l, b, t;

    task run_layer(input integer lid);
        begin
            c_layer = lid;
            c_n_out = (lid == 0) ? 2048 : (lid == 1) ? 512 : 10;
            c_tiles = (lid == 0) ? 13   : (lid == 1) ? 32  : 8;
            c_lanes = (lid == 0) ? 16   : 64;
            c_relu  = (lid != 2);
            c_batch = B;
            @(negedge clk) start = 1'b1;
            @(negedge clk) start = 1'b0;
            @(posedge done);
            @(negedge clk);
        end
    endtask

    initial begin
        if (!$value$plusargs("N=%d", N)) N = 2;
        if (!$value$plusargs("B=%d", B)) B = 1;
        if (!$value$plusargs("NB=%d", NB)) NB = 1;
        if (!$value$plusargs("XPF=%d", XPF)) XPF = 0;
        if (!$value$plusargs("LAT=%d", LAT)) LAT = 20;
        if (!$value$plusargs("RATE=%d", RATE)) RATE = 6466;
        if (!$value$plusargs("REFP=%d", REFP)) REFP = 780;
        if (!$value$plusargs("REFL=%d", REFL)) REFL = 26;
        if (!$value$plusargs("SH0=%d", SH0)) SH0 = 8;
        if (!$value$plusargs("SH1=%d", SH1)) SH1 = 8;
        if (!$value$plusargs("SH2=%d", SH2)) SH2 = 8;
        if (!$value$plusargs("INFILE=%s", infile)) infile = "hardware/sim/buffer_exp/data/inputs.hex";
        if (!$value$plusargs("TAG=%s", tag)) tag = "-";
        DUMPEN = $value$plusargs("DUMP=%s", dumpfile);
        if (DUMPEN) fd = $fopen(dumpfile, "w");

        $readmemh({WPATH, "fc1_weight_int8.hex"}, u_ddr.mem, 0, 51199);
        $readmemh({WPATH, "fc2_weight_int8.hex"}, u_ddr.mem, 51200, 83967);
        $readmemh({WPATH, "fc3_weight_int8.hex"}, u_ddr.mem, 83968, 84127);
        // bias 영역: FC1 0..255줄, FC2 256..319줄, FC3 320..321줄
        $readmemh({BPATH, "fc1_bias_int32.hex"}, bias_lines, 0, 255);
        $readmemh({BPATH, "fc2_bias_int32.hex"}, bias_lines, 256, 319);
        $readmemh({BPATH, "fc3_bias_int32.hex"}, bias_lines, 320, 321);
        $readmemh(infile, in_words);

        n_active = N; pass_allow = 0; start = 0; ld_active = 0; ld_sel = 0; ld_idx = 0;
        bload_valid = 0; bload_line = 0; bload_data = 0; alloc_en = 0;
        ld_stall = 0; in_sel = 0;
        c_layer = 0; c_n_out = 0; c_tiles = 0; c_lanes = 0; c_batch = 0; c_relu = 0;
        cyc = 0; fires = 0; wait_row = 0; first_fire = 0; seen_fire = 0;
        repeat (4) @(negedge clk);
        rstn = 1'b1;
        @(negedge clk);

        // bias table 적재 (측정 구간 밖)
        for (b = 0; b < 322; b = b + 1) begin
            bload_valid = 1'b1; bload_line = b; bload_data = bias_lines[b];
            @(negedge clk);
        end
        bload_valid = 1'b0;
        alloc_en = 1'b1;          // bias 적재가 끝난 뒤 할당을 켠다

        // 첫 batch 이미지를 IN0에 (측정 구간 밖)
        load_inputs(1'b0);
        wait (!ld_active);
        @(negedge clk);

        for (k = 0; k < NB; k = k + 1) begin
            t0 = cyc; fires0 = fires; wait0 = wait_row; beats0 = ddr_beats;
            blk0 = dma_blocked; ref0 = ddr_ref; seen_fire = 0;
            pass_allow = k + 1;
            in_sel = k % 2;
            // 다음 batch 이미지는 반대쪽 영역에
            if (k + 1 < NB) load_inputs((k + 1) % 2);
            for (l = 0; l < 3; l = l + 1) begin
                run_layer(l);
                t_layer[l] = cyc;
            end
            $display("RESULT tag=%0s eng=1 N=%0d B=%0d XPF=%0d LAT=%0d RATE=%0d REFP=%0d batch=%0d cycles=%0d L1=%0d L2=%0d L3=%0d first_fire=%0d fires=%0d wait_row=%0d dma_blocked=%0d beats=%0d ref=%0d",
                     tag, N, B, XPF, LAT, RATE, REFP, k, cyc - t0,
                     t_layer[0] - t0, t_layer[1] - t_layer[0], t_layer[2] - t_layer[1],
                     first_fire - t0, fires - fires0, wait_row - wait0,
                     dma_blocked - blk0, ddr_beats - beats0, ddr_ref - ref0);
            wait (!ld_active);
        end
        $display("LOADER stall_cycles=%0d", ld_stall);
        $display("RING err=%b used=%0d", ring_err, ring_used);
        // 마지막 class 결과가 o_done과 같은 사이클에 나온다. 덤프할 시간을 준다
        repeat (2) @(negedge clk);
        if (DUMPEN) $fclose(fd);
        $finish;
    end
endmodule
