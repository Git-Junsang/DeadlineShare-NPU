`timescale 1ns / 1ps

// npu_idma.v - 입력 DMA. 이미지 B장을 DDR에서 abuf 입력 영역으로 옮긴다
// 이미지는 784 B, 주소 base + id x 784. 784 % 32 = 16이므로 beat 안 시작 위치가 0 또는 16
// addr & ~31부터 25 beat를 읽어 13개 워드로 다시 묶는다 (byte k -> 워드 k/64, lane k%64)
//   chunk c = 이미지 byte [32c, 32c+32)
//     시작 위치 0  : chunk c = beat c
//     시작 위치 16 : chunk c = {beat c+1 [127:0], beat c [255:128]}
//   워드 k = {chunk 2k+1, chunk 2k}. 워드 12는 byte 768..783만 쓰고 나머지는 0
// 이미지 주소의 16 B 정렬은 npu_core가 검사한다
// abuf가 못 받으면(o_ld_ready=0) 워드를 유지하고 읽기 데이터를 멈춘다
module npu_idma #(
    parameter AW          = 32,
    parameter P           = 64,
    parameter MAX_BATCH   = 16,
    parameter BATCH_IDX_W = 4,
    parameter TILE_IDX_W  = 8
) (
    input                          i_clk,
    input                          i_rstn,
    input                          i_start,
    input      [BATCH_IDX_W:0]     i_count,   // 이미지 수, 1..MAX_BATCH
    input      [MAX_BATCH*AW-1:0]  i_addrs,   // 이미지별 byte 주소
    output reg                     o_busy,

    output                         o_req_valid,
    input                          i_req_ready,
    output     [AW-1:0]            o_req_addr,
    output     [6:0]               o_req_beats,

    input                          i_d_valid,
    input      [255:0]             i_d_data,
    output                         o_d_ready,

    output reg                     o_ld_valid,
    output reg [BATCH_IDX_W-1:0]   o_ld_batch,
    output reg [TILE_IDX_W-1:0]    o_ld_tile,
    output reg [P*8-1:0]           o_ld_data,
    input                          i_ld_ready
);

    localparam BEATS = 25;   // 800 B
    localparam WORDS = 13;

    // 요청
    reg [BATCH_IDX_W:0] req_i;
    reg                 req_left;
    wire [AW-1:0]       req_a = i_addrs[req_i[BATCH_IDX_W-1:0]*AW +: AW];

    assign o_req_valid = req_left;
    assign o_req_addr  = {req_a[AW-1:5], 5'd0};
    assign o_req_beats = BEATS[6:0];

    // 워드 묶기
    reg [BATCH_IDX_W:0] img;    // 묶는 중인 이미지
    reg [4:0]           beat;   // 0..24
    reg [127:0]         carry;
    reg [255:0]         even;    // chunk 2k+1을 기다리는 chunk 2k
    reg                 flush;   // 시작 위치 16: 워드 12를 carry에서 만든다
    wire [AW-1:0]       img_a = i_addrs[img[BATCH_IDX_W-1:0]*AW +: AW];
    wire                off16 = img_a[4];

    wire out_free = !o_ld_valid || i_ld_ready;
    assign o_d_ready = o_busy && out_free && !flush && (img < i_count);
    wire d_fire = i_d_valid && o_d_ready;

    // 이번 beat로 완성되는 chunk
    wire         has_chunk = d_fire && (!off16 || beat != 5'd0);
    wire [255:0] chunk     = off16 ? {i_d_data[127:0], carry} : i_d_data;
    wire [4:0]   chunk_idx = off16 ? beat - 5'd1 : beat;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_busy     <= 1'b0;
            req_i      <= 'd0;
            req_left   <= 1'b0;
            img        <= 'd0;
            beat       <= 'd0;
            carry      <= 'd0;
            even       <= 'd0;
            flush      <= 1'b0;
            o_ld_valid <= 1'b0;
            o_ld_batch <= 'd0;
            o_ld_tile  <= 'd0;
            o_ld_data  <= 'd0;
        end else begin
            if (o_ld_valid && i_ld_ready)
                o_ld_valid <= 1'b0;

            if (i_start && !o_busy) begin
                o_busy   <= 1'b1;
                req_i    <= 'd0;
                req_left <= 1'b1;
                img      <= 'd0;
                beat     <= 'd0;
                flush    <= 1'b0;
            end else if (o_busy) begin
                if (req_left && i_req_ready) begin
                    req_i <= req_i + 1'b1;
                    if (req_i + 1'b1 == i_count)
                        req_left <= 1'b0;
                end

                if (d_fire) begin
                    carry <= i_d_data[255:128];
                    beat  <= (beat == BEATS - 1) ? 5'd0 : beat + 1'b1;
                    if (beat == BEATS - 1 && off16)
                        flush <= 1'b1;
                end
                if (has_chunk) begin
                    if (chunk_idx[0] == 1'b0 && chunk_idx != 5'd24) begin
                        even <= chunk;
                    end else begin
                        o_ld_valid <= 1'b1;
                        o_ld_batch <= img[BATCH_IDX_W-1:0];
                        o_ld_tile  <= chunk_idx[4:1];
                        o_ld_data  <= (chunk_idx == 5'd24) ? {384'd0, chunk[127:0]}
                                                          : {chunk, even};
                        if (chunk_idx == 5'd24)
                            img <= img + 1'b1;
                    end
                end
                if (flush && out_free) begin
                    flush      <= 1'b0;
                    o_ld_valid <= 1'b1;
                    o_ld_batch <= img[BATCH_IDX_W-1:0];
                    o_ld_tile  <= WORDS - 1;
                    o_ld_data  <= {384'd0, carry};
                    img        <= img + 1'b1;
                end

                // 마지막 워드까지 abuf가 받은 뒤 종료
                if (img == i_count && !req_left && !flush && (!o_ld_valid || i_ld_ready))
                    o_busy <= 1'b0;
            end
        end
    end

endmodule
