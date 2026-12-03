`timescale 1ns / 1ps

// wbuf_ring.v - weight 행 ring 버퍼
// slot N_MAX개, slot 하나는 SLOT_WORDS x (P*8)비트. 쓰는 slot 수는 CSR n_active로 정한다
// (구성 B = 1 slot, C = 2, D = 3 이상). BRAM 수는 폭이 정하므로 16 slot까지 늘지 않는다
// 행은 항상 순서대로 다음을 거친다
//   1. alloc   : tail slot을 잡고 descriptor를 적는다. MIG 읽기에 ready가 없으므로
//                DDR 읽기 요청은 alloc이 된 행만 보낸다
//   2. fill    : 256비트 beat가 alloc 순서로 온다 (alloc 다음 사이클부터 가능)
//   3. ready   : 모든 beat와 bias가 들어온 뒤
//   4. read    : head 행(i_rd_next=0)이나 next 행(1)의 tile. 다음 사이클부터 유효,
//                다음 읽기까지 유지. 엔진은 head를 release하기 전에 next 행을 읽는다
//   5. release : head slot 반납. 다음 사이클에 next가 head가 된다
// beat k는 bank k % BPW, 워드 k / BPW. beat 수가 홀수인 행(FC1 25 beat)은 마지막 워드의
// 위쪽 절반에 이전 값이 남고, 엔진이 i_last_valid_lanes로 가린다
// n_active는 버퍼가 비었을 때만 반영한다 (slot 포인터 초기화, 1..N_MAX로 제한)
// alloc_en은 bias 표를 채운 뒤에 켠다. 먼저 켜면 잘못된 bias를 읽는다
module wbuf_ring #(
    parameter P          = 64,
    parameter DATA_W     = 8,
    parameter BEAT_W     = 256,   // MIG UI 폭
    parameter SLOT_WORDS = 32,    // P=64면 2 KiB
    parameter N_MAX      = 16,
    parameter LAYER_W    = 2,
    parameter OUT_IDX_W  = 11,
    parameter ACC_W      = 32,
    parameter SHIFT_W    = 6,
    parameter BEAT_CNT_W = 7,    // SLOT_WORDS*BPW까지
    parameter BIAS_AW    = 12,   // 4,096개
    // 파생값, 덮어쓰지 않는다
    parameter CNT_W      = $clog2(N_MAX + 1),
    parameter WORD_AW    = $clog2(SLOT_WORDS),
    parameter BLINE_AW   = BIAS_AW - $clog2(BEAT_W / ACC_W)
) (
    input                         i_clk,
    input                         i_rstn,

    // CSR, 상태
    input                         i_alloc_en,
    input      [CNT_W-1:0]        i_n_active,
    output     [CNT_W-1:0]        o_n_active,   // 적용 중인 값
    output                        o_empty,
    output     [CNT_W-1:0]        o_used,   // 할당된 slot 수
    output reg [1:0]              o_err,    // sticky. [0] 행 없는 fill, [1] 빈 상태 release
    input                         i_err_clr,

    // bias 표 쓰기
    input                         i_bload_valid,
    input      [BLINE_AW-1:0]     i_bload_line,
    input      [BEAT_W-1:0]       i_bload_data,

    // 할당
    output                        o_can_alloc,
    input                         i_alloc,
    input      [LAYER_W-1:0]      i_alloc_layer,
    input      [OUT_IDX_W-1:0]    i_alloc_out,
    input      [SHIFT_W-1:0]      i_alloc_shift,
    input      [BEAT_CNT_W-1:0]   i_alloc_beats,   // 1..SLOT_WORDS*BPW
    input      [BIAS_AW-1:0]      i_alloc_bias_idx,

    // 채우기 (alloc 순서)
    input                         i_fill_valid,
    input      [BEAT_W-1:0]       i_fill_data,

    // 가장 오래된 행(head)과 그 다음 행(next)
    output                        o_head_ready,
    output     [LAYER_W-1:0]      o_head_layer,
    output     [OUT_IDX_W-1:0]    o_head_out,
    output signed [ACC_W-1:0]     o_head_bias,
    output     [SHIFT_W-1:0]      o_head_shift,
    output                        o_head_parity,   // 행 순번의 LSB
    output                        o_next_ready,
    output     [LAYER_W-1:0]      o_next_layer,
    output     [OUT_IDX_W-1:0]    o_next_out,
    output signed [ACC_W-1:0]     o_next_bias,
    output     [SHIFT_W-1:0]      o_next_shift,

    // tile 읽기
    input                         i_rd_en,
    input                         i_rd_next,
    input      [WORD_AW-1:0]      i_rd_word,
    output     [P*DATA_W-1:0]     o_rd_data,

    // head 반납
    input                         i_release
);

    localparam WORD_W = P * DATA_W;
    localparam BPW    = WORD_W / BEAT_W;   // 워드당 beat, P*8 >= 256이어야 한다
    localparam SLOT_W = (N_MAX <= 1) ? 1 : $clog2(N_MAX);
    localparam DEPTH  = (1 << SLOT_W) * SLOT_WORDS;

    // slot 상태
    reg [LAYER_W-1:0]      s_layer  [0:N_MAX-1];
    reg [OUT_IDX_W-1:0]    s_out    [0:N_MAX-1];
    reg [SHIFT_W-1:0]      s_shift  [0:N_MAX-1];
    reg [BEAT_CNT_W-1:0]   s_beats  [0:N_MAX-1];
    reg signed [ACC_W-1:0] s_bias   [0:N_MAX-1];
    reg [N_MAX-1:0]        s_filled;
    reg [N_MAX-1:0]        s_bias_ok;

    reg [CNT_W-1:0]      n_eff;
    reg [SLOT_W-1:0]     head, tail, fill;
    reg [SLOT_W-1:0]     nxt;   // wrap_inc(head, n_eff), 타이밍 때문에 레지스터로 둔다
    reg [BEAT_CNT_W-1:0] fill_beat;
    reg [CNT_W-1:0]      used;       // 할당 후 release 전
    reg [CNT_W-1:0]      unfilled;   // 할당 후 beat가 덜 온 행
    reg                  head_parity;

    // 1..N_MAX로 제한, 비었을 때만 반영
    wire [CNT_W-1:0] n_req = (i_n_active == 0)    ? 1 :
                             (i_n_active > N_MAX) ? N_MAX : i_n_active;
    wire n_change = (used == 0) && (n_req != n_eff);

    // n을 인자로 받아야 n_eff가 바뀔 때 assign이 다시 계산된다
    function [SLOT_W-1:0] wrap_inc;
        input [SLOT_W-1:0] x;
        input [CNT_W-1:0]  n;
        begin
            wrap_inc = (x == n - 1'b1) ? {SLOT_W{1'b0}} : x + 1'b1;
        end
    endfunction

    wire [SLOT_W-1:0] next_slot = nxt;

    assign o_n_active  = n_eff;
    assign o_empty     = (used == 0);
    assign o_used      = used;
    assign o_can_alloc = i_alloc_en && (used < n_eff) && !n_change;

    wire do_alloc   = i_alloc && o_can_alloc;
    wire do_fill    = i_fill_valid && (unfilled != 0);
    wire fill_last  = do_fill && (fill_beat == s_beats[fill] - 1'b1);
    wire do_release = i_release && (used != 0);

    assign o_head_ready  = (used != 0) && s_filled[head] && s_bias_ok[head];
    assign o_head_layer  = s_layer[head];
    assign o_head_out    = s_out[head];
    assign o_head_bias   = s_bias[head];
    assign o_head_shift  = s_shift[head];
    assign o_head_parity = head_parity;
    assign o_next_ready  = (used > 1) && s_filled[next_slot] && s_bias_ok[next_slot];
    assign o_next_layer  = s_layer[next_slot];
    assign o_next_out    = s_out[next_slot];
    assign o_next_bias   = s_bias[next_slot];
    assign o_next_shift  = s_shift[next_slot];

    // bias는 alloc 때 읽기 시작해 2사이클 뒤 slot에 쓴다
    wire                    bias_valid;
    wire signed [ACC_W-1:0] bias_data;
    reg [SLOT_W-1:0]        bias_slot_d1, bias_slot_d2;

    bias_table #(.ACC_W(ACC_W), .LINE_W(BEAT_W), .AW(BIAS_AW)) u_bias (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_wr_valid(i_bload_valid), .i_wr_line(i_bload_line), .i_wr_data(i_bload_data),
        .i_rd_en(do_alloc), .i_rd_idx(i_alloc_bias_idx),
        .o_rd_valid(bias_valid), .o_rd_bias(bias_data));

    always @(posedge i_clk) begin
        bias_slot_d1 <= tail;
        bias_slot_d2 <= bias_slot_d1;
    end

    integer s;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            n_eff       <= N_MAX;
            head        <= 'd0;
            nxt         <= wrap_inc('d0, N_MAX);
            tail        <= 'd0;
            fill        <= 'd0;
            fill_beat   <= 'd0;
            used        <= 'd0;
            unfilled    <= 'd0;
            head_parity <= 1'b0;
            s_filled    <= 'd0;
            s_bias_ok   <= 'd0;
            o_err       <= 2'b00;
            for (s = 0; s < N_MAX; s = s + 1) begin
                s_layer[s] <= 'd0;
                s_out[s]   <= 'd0;
                s_shift[s] <= 'd0;
                s_beats[s] <= 'd0;
                s_bias[s]  <= 'sd0;
            end
        end else begin
            if (n_change) begin
                n_eff <= n_req;
                head  <= 'd0;
                nxt   <= wrap_inc('d0, n_req);
                tail  <= 'd0;
                fill  <= 'd0;
                head_parity <= 1'b0;
            end

            if (do_alloc) begin
                s_layer[tail]   <= i_alloc_layer;
                s_out[tail]     <= i_alloc_out;
                s_shift[tail]   <= i_alloc_shift;
                s_beats[tail]   <= i_alloc_beats;
                s_filled[tail]  <= 1'b0;
                s_bias_ok[tail] <= 1'b0;
                tail <= wrap_inc(tail, n_eff);
            end

            if (bias_valid) begin
                s_bias[bias_slot_d2]    <= bias_data;
                s_bias_ok[bias_slot_d2] <= 1'b1;
            end

            if (do_fill) begin
                if (fill_last) begin
                    s_filled[fill] <= 1'b1;
                    fill      <= wrap_inc(fill, n_eff);
                    fill_beat <= 'd0;
                end else begin
                    fill_beat <= fill_beat + 1'b1;
                end
            end

            if (do_release) begin
                s_filled[head]  <= 1'b0;
                s_bias_ok[head] <= 1'b0;
                head        <= nxt;
                nxt         <= wrap_inc(nxt, n_eff);
                head_parity <= ~head_parity;
            end

            used     <= used + do_alloc - do_release;
            unfilled <= unfilled + do_alloc - fill_last;

            if (i_err_clr)
                o_err <= 2'b00;
            else begin
                if (i_fill_valid && unfilled == 0) o_err[0] <= 1'b1;
                if (i_release && used == 0)        o_err[1] <= 1'b1;
            end
        end
    end

    // weight 메모리, BEAT_W 폭 bank BPW개
    wire [WORD_AW-1:0]        wr_word = fill_beat / BPW;
    wire [SLOT_W+WORD_AW-1:0] wr_addr = {fill, wr_word};
    wire [SLOT_W+WORD_AW-1:0] rd_addr = {i_rd_next ? next_slot : head, i_rd_word};

    genvar b;
    generate
        for (b = 0; b < BPW; b = b + 1) begin : g_bank
            reg [BEAT_W-1:0] mem [0:DEPTH-1];
            reg [BEAT_W-1:0] rd_q;
            always @(posedge i_clk) begin
                if (do_fill && (fill_beat % BPW == b))
                    mem[wr_addr] <= i_fill_data;
                if (i_rd_en)
                    rd_q <= mem[rd_addr];
            end
            assign o_rd_data[b*BEAT_W +: BEAT_W] = rd_q;
        end
    endgenerate

endmodule
