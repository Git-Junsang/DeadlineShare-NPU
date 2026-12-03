`timescale 1ns / 1ps

// axi_ddr_model - AXI4 읽기 포트가 있는 DDR3 모델
//   lat      AR을 받은 뒤 그 burst의 첫 beat까지 사이클 수
//   rate     사이클당 beat x 10^4 (10000 = 매 사이클 1 beat)
//   ref_per  refresh 주기 사이클 수 (0 = 끔)
//   ref_len  refresh마다 데이터가 없는 사이클 수
// rate 6466, refresh 780/26이면 0.625 beat/cycle = 2.0 GB/s (100 MHz)
// burst는 받은 순서대로 처리한다. DDR +0에 ddr3_image.hex(byte 0 = LSB), +0x300000에 이미지
// 검사: 32 B 정렬, ARSIZE=5, INCR, 4 KiB 경계, 적재한 범위 안의 주소
module axi_ddr_model #(
    parameter [31:0] BASE        = 32'h8000_0000,
    parameter        MODEL_BEATS = 86338,
    parameter        IMG_BEAT0   = 98304,       // 0x300000 / 32
    parameter        IMG_BEATS   = 4096,
    parameter        QD          = 16,
    parameter        BURST       = 8
) (
    input             i_clk,
    input             i_rstn,
    input      [31:0] lat,
    input      [31:0] rate,
    input      [31:0] ref_per,
    input      [31:0] ref_len,

    input      [31:0] s_axi_araddr,
    input      [7:0]  s_axi_arlen,
    input      [2:0]  s_axi_arsize,
    input      [1:0]  s_axi_arburst,
    input             s_axi_arvalid,
    output            s_axi_arready,
    output reg [255:0] s_axi_rdata,
    output     [1:0]  s_axi_rresp,
    output reg        s_axi_rlast,
    output reg        s_axi_rvalid,
    input             s_axi_rready,

    output reg [63:0] o_beats,
    output reg [31:0] o_errors,
    output reg [31:0] o_max_q
);
    reg [255:0] model_mem [0:MODEL_BEATS-1];
    reg [255:0] img_mem   [0:IMG_BEATS-1];

    reg [31:0] q_beat [0:QD-1];
    reg [8:0]  q_len  [0:QD-1];
    reg [63:0] q_t    [0:QD-1];
    integer q_head, q_tail, q_cnt;
    integer tok, cur_left, ref_phase;
    reg [31:0] cur_beat;
    reg [63:0] cur_t, now;
    wire in_ref = (ref_per > 0) && (ref_phase < ref_len);

    assign s_axi_arready = (q_cnt < QD);
    assign s_axi_rresp   = 2'b00;

    function [255:0] fetch;
        input [31:0] b;
        begin
            if (b < MODEL_BEATS)
                fetch = model_mem[b];
            else if (b >= IMG_BEAT0 && b < IMG_BEAT0 + IMG_BEATS)
                fetch = img_mem[b - IMG_BEAT0];
            else begin
                fetch = {8{32'hDEAD_BEEF}};
                o_errors = o_errors + 1;
                if (o_errors <= 5) $display("[ddr] read outside loaded data, beat %0d", b);
            end
        end
    endfunction

    reg [31:0] off;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            q_head = 0; q_tail = 0; q_cnt = 0;
            tok = 0; cur_left = 0; ref_phase = 0; now = 0;
            s_axi_rvalid <= 1'b0; s_axi_rlast <= 1'b0; s_axi_rdata <= 'd0;
            o_beats = 0; o_errors = 0; o_max_q = 0;
        end else begin
            now = now + 1;
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;

            if (ref_per > 0) begin
                ref_phase = ref_phase + 1;
                if (ref_phase >= ref_per) ref_phase = 0;
            end
            if (!in_ref && tok < BURST * 10000) tok = tok + rate;

            if (cur_left == 0 && q_cnt > 0) begin
                cur_beat = q_beat[q_head];
                cur_left = q_len[q_head];
                cur_t    = q_t[q_head];
                q_head = (q_head + 1) % QD;
                q_cnt  = q_cnt - 1;
            end

            if ((!s_axi_rvalid || s_axi_rready) && cur_left > 0 && !in_ref &&
                tok >= 10000 && now >= cur_t + lat) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= fetch(cur_beat);
                s_axi_rlast  <= (cur_left == 1);
                cur_beat = cur_beat + 1;
                cur_left = cur_left - 1;
                tok = tok - 10000;
                o_beats = o_beats + 1;
            end

            if (s_axi_arvalid && s_axi_arready) begin
                off = s_axi_araddr - BASE;
                if (s_axi_araddr[4:0] != 0 || s_axi_arsize != 3'd5 || s_axi_arburst != 2'b01 ||
                    ({20'd0, off[11:0]} + ({24'd0, s_axi_arlen} + 1) * 32 > 4096)) begin
                    o_errors = o_errors + 1;
                    $display("[ddr] AXI rule broken: addr %h len %0d size %0d burst %0d",
                             s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst);
                end
                q_beat[q_tail] = off >> 5;
                q_len[q_tail]  = s_axi_arlen + 1;
                q_t[q_tail]    = now;
                q_tail = (q_tail + 1) % QD;
                q_cnt  = q_cnt + 1;
                if (q_cnt > o_max_q) o_max_q = q_cnt;
            end
        end
    end
endmodule
