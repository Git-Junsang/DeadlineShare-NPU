`timescale 1ns / 1ps

// npu_axi_rd.v - DMA 공용 AXI4 읽기 master (단일 ID, 순서 유지)
// (addr, beats) 요청을 valid/ready로 받는다. 클라이언트 0이 최우선
// 4 KiB 경계를 넘지 않게 요청 하나를 INCR burst 1~2개로 나눈다
// 데이터는 AR 순서로 오고, FIFO에 적어 둔 클라이언트로 보낸다
// RREADY는 그 클라이언트의 ready를 따른다 (R 채널을 멈추는 것은 입력 DMA뿐)
// 주소는 32 B 정렬, beats = 1..64
module npu_axi_rd #(
    parameter AW      = 32,
    parameter BEAT_W  = 256,
    parameter NCLI    = 3,
    parameter MAXOUT  = 32,   // 동시 burst 수, <= 2**RF_AW
    parameter RF_AW   = 6     // FIFO 깊이 64
) (
    input                       i_clk,
    input                       i_rstn,

    input      [NCLI-1:0]       i_req_valid,
    output     [NCLI-1:0]       o_req_ready,
    input      [NCLI*AW-1:0]    i_req_addr,
    input      [NCLI*7-1:0]     i_req_beats,

    output     [BEAT_W-1:0]     o_rd_data,
    output     [NCLI-1:0]       o_rd_valid,
    input      [NCLI-1:0]       i_rd_ready,

    output     [AW-1:0]         m_axi_araddr,
    output     [7:0]            m_axi_arlen,
    output     [2:0]            m_axi_arsize,
    output     [1:0]            m_axi_arburst,
    output     [3:0]            m_axi_arcache,
    output     [2:0]            m_axi_arprot,
    output                      m_axi_arvalid,
    input                       m_axi_arready,
    input      [BEAT_W-1:0]     m_axi_rdata,
    input      [1:0]            m_axi_rresp,
    input                       m_axi_rlast,
    input                       m_axi_rvalid,
    output                      m_axi_rready,

    output reg                  o_rresp_err,   // sticky
    input                       i_err_clr,
    output                      o_idle   // 잡은 요청과 남은 burst 없음
);

    localparam CW = (NCLI <= 1) ? 1 : $clog2(NCLI);
    localparam BYTES_PER_BEAT = BEAT_W / 8;    // 32
    localparam BSH = $clog2(BYTES_PER_BEAT);   // 5

    // 요청 하나를 잡아 burst로 나눈다
    reg              cur_active;
    reg [CW-1:0]     cur_cli;
    reg [AW-1:0]     cur_addr;
    reg [6:0]        cur_beats;

    // 고정 우선순위
    reg [CW-1:0] grant;
    reg          any_valid;
    integer c;
    always @* begin
        grant = {CW{1'b0}};
        any_valid = 1'b0;
        for (c = NCLI - 1; c >= 0; c = c - 1)
            if (i_req_valid[c]) begin
                grant = c;
                any_valid = 1'b1;
            end
    end

    genvar g;
    generate
        for (g = 0; g < NCLI; g = g + 1) begin : g_ready
            assign o_req_ready[g] = !cur_active && any_valid && (grant == g);
        end
    endgenerate
    wire take = !cur_active && any_valid;

    // 다음 4 KiB 경계까지 남은 beat (1..128)
    wire [7:0] to_4k  = 8'd128 - cur_addr[11:BSH];
    wire [6:0] blen   = ({1'b0, cur_beats} <= to_4k) ? cur_beats : to_4k[6:0];

    // burst별 클라이언트 FIFO
    reg [CW-1:0]     rf_mem [0:(1<<RF_AW)-1];
    reg [RF_AW:0]    rf_wp, rf_rp;
    wire             rf_empty = (rf_wp == rf_rp);
    wire [RF_AW:0]   rf_cnt   = rf_wp - rf_rp;
    wire             room     = (rf_cnt < MAXOUT);

    assign m_axi_arvalid = cur_active && room;
    assign m_axi_araddr  = cur_addr;
    assign m_axi_arlen   = {1'b0, blen} - 8'd1;
    assign m_axi_arsize  = BSH[2:0];
    assign m_axi_arburst = 2'b01;     // INCR
    assign m_axi_arcache = 4'b0011;   // normal, non-cacheable, bufferable
    assign m_axi_arprot  = 3'b000;
    wire ar_fire = m_axi_arvalid && m_axi_arready;

    // 읽기 데이터
    wire [CW-1:0] head = rf_mem[rf_rp[RF_AW-1:0]];
    assign m_axi_rready = !rf_empty && i_rd_ready[head];
    assign o_rd_data    = m_axi_rdata;
    generate
        for (g = 0; g < NCLI; g = g + 1) begin : g_valid
            assign o_rd_valid[g] = m_axi_rvalid && !rf_empty && (head == g);
        end
    endgenerate
    wire r_fire = m_axi_rvalid && m_axi_rready;

    assign o_idle = !cur_active && rf_empty;

    always @(posedge i_clk)
        if (ar_fire)
            rf_mem[rf_wp[RF_AW-1:0]] <= cur_cli;

    integer k;
    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            cur_active  <= 1'b0;
            cur_cli     <= {CW{1'b0}};
            cur_addr    <= {AW{1'b0}};
            cur_beats   <= 7'd0;
            rf_wp       <= 'd0;
            rf_rp       <= 'd0;
            o_rresp_err <= 1'b0;
        end else begin
            if (take) begin
                cur_active <= 1'b1;
                cur_cli    <= grant;
                for (k = 0; k < NCLI; k = k + 1)
                    if (grant == k) begin
                        cur_addr  <= i_req_addr[k*AW +: AW];
                        cur_beats <= i_req_beats[k*7 +: 7];
                    end
            end else if (ar_fire) begin
                rf_wp     <= rf_wp + 1'b1;
                cur_addr  <= cur_addr + ({{(AW-7){1'b0}}, blen} << BSH);
                cur_beats <= cur_beats - blen;
                if (cur_beats == blen)
                    cur_active <= 1'b0;
            end

            if (r_fire && m_axi_rlast)
                rf_rp <= rf_rp + 1'b1;

            if (i_err_clr)
                o_rresp_err <= 1'b0;
            else if (r_fire && m_axi_rresp != 2'b00)
                o_rresp_err <= 1'b1;
        end
    end

endmodule
