`timescale 1ns / 1ps

// ddr_model - DDR3 읽기 모델 (시뮬레이션 전용)
// 32 B beat 단위 요청을 받은 순서대로 처리한다. 읽기 데이터에 ready가 없다 (MIG native와 같음)
//   lat      요청부터 첫 beat까지 사이클 수. 요청이 이어지면 데이터도 이어서 나온다
//   rate     사이클당 beat x 10^4. 토큰은 BURST beat까지 쌓이고 refresh 중에는 쌓이지 않는다
//   ref_per  refresh 주기 (7.8 us = 100 MHz에서 780사이클)
//   ref_len  refresh마다 데이터가 없는 사이클 수 (tRFC 260 ns = 26사이클)
// 기본 rate 6466: 0.6466 x 754/780 = 0.625 beat/cycle = 2.0 GB/s (100 MHz)
module ddr_model #(
    parameter BEAT_W = 256,
    parameter AW     = 17,      // beat 주소 폭 (4 MiB)
    parameter QD     = 16,      // 요청 큐 깊이
    parameter BURST  = 8
) (
    input                   i_clk,
    input                   i_rstn,
    input  [31:0]           lat,
    input  [31:0]           rate,
    input  [31:0]           ref_per,
    input  [31:0]           ref_len,

    input                   i_req_valid,
    input      [AW-1:0]     i_req_addr,
    input      [7:0]        i_req_len,
    output                  o_req_ready,

    output reg              o_rd_valid,
    output reg [BEAT_W-1:0] o_rd_data,

    output reg [63:0]       o_beats,
    output reg [63:0]       o_ref_cycles
);
    reg [BEAT_W-1:0] mem [0:(1<<AW)-1];

    reg [AW-1:0]  q_addr [0:QD-1];
    reg [7:0]     q_len  [0:QD-1];
    reg [63:0]    q_t    [0:QD-1];
    integer q_head, q_tail, q_cnt;

    reg [63:0] now;
    integer tok, cur_left;
    reg [AW-1:0] cur_addr;
    reg [63:0] cur_t;
    integer ref_phase;
    wire in_ref = (ref_per > 0) && (ref_phase < ref_len);

    assign o_req_ready = (q_cnt < QD);

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            q_head = 0; q_tail = 0; q_cnt = 0;
            now = 0; tok = 0; cur_left = 0; ref_phase = 0;
            o_rd_valid <= 1'b0;
            o_beats = 0; o_ref_cycles = 0;
        end else begin
            now = now + 1;
            o_rd_valid <= 1'b0;

            if (ref_per > 0) begin
                ref_phase = ref_phase + 1;
                if (ref_phase >= ref_per) ref_phase = 0;
            end
            if (in_ref) o_ref_cycles = o_ref_cycles + 1;
            else if (tok < BURST * 10000) tok = tok + rate;

            // 처리 중인 요청이 없으면 다음 요청을 꺼낸다
            if (cur_left == 0 && q_cnt > 0) begin
                cur_addr = q_addr[q_head];
                cur_left = q_len[q_head];
                cur_t    = q_t[q_head];
                q_head = (q_head + 1) % QD;
                q_cnt  = q_cnt - 1;
            end

            if (cur_left > 0 && !in_ref && tok >= 10000 && now >= cur_t + lat) begin
                o_rd_valid <= 1'b1;
                o_rd_data  <= mem[cur_addr];
                cur_addr = cur_addr + 1;
                cur_left = cur_left - 1;
                tok = tok - 10000;
                o_beats = o_beats + 1;
            end

            if (i_req_valid && q_cnt < QD) begin
                q_addr[q_tail] = i_req_addr;
                q_len[q_tail]  = i_req_len;
                q_t[q_tail]    = now;
                q_tail = (q_tail + 1) % QD;
                q_cnt  = q_cnt + 1;
            end
        end
    end
endmodule
