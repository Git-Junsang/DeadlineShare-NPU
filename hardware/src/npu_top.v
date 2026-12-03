`timescale 1ns / 1ps

// npu_top.v - NPU 최상위. AXI4-Lite CSR slave + AXI4 읽기 master
// CSR 표 (byte offset, 32비트). software/firmware_develop/src/npu_csr.h와 같아야 한다
//   0x000 ID          RO  0x4E505531 ("NPU1")
//   0x004 VERSION     RO  0x00010000
//   0x008 CTRL        WO  pulse. bit0 START, bit1 BIAS_LOAD, bit2 ERR_CLR, bit3 CNT_CLR(누적값)
//   0x00C STATUS      RO  bit0 busy, bit1 done(sticky, START에서 0),
//                         bit2 bias_busy, bit3 bias_done, bit4 calib_done,
//                         bit5 ring_empty, bit7:6 ring_err, bit8 rresp_err,
//                         bit9 desc_err, bit10 in_sel, bit15:12 엔진 상태
//   0x010 CFG         RW  bit4:0 n_active(weight slot 수), bit8 alloc_en
//   0x014 BIAS_ADDR   RW  bias 영역 AXI 주소 (32 B 정렬)
//   0x018 BIAS_LINES  RW  읽을 32 B 줄 수 (M_big 322)
//   0x020+16*l        레이어 l = 0,1,2 (FC1, FC2, FC3)
//     +0x0 L_WADDR    RW  weight 0행의 AXI 주소 (32 B 정렬)
//     +0x4 L_NOUT     RW  bit11:0 출력 행 수
//     +0x8 L_SHAPE    RW  bit7:0 행당 tile 수, bit14:8 마지막 tile의 lane 수,
//                         bit22:16 행당 beat 수, bit29:24 shift, bit31 relu
//     +0xC L_BIAS     RW  bit11:0 0행의 bias_table 번호
//   0x050 BATCH       RW  bit4:0 B (1..16)
//   0x060+4*i IMG     RW  이미지 i의 AXI 주소 (16 B 정렬), i < 16
//   0x0C0+4*i RES     RO  bit3:0 class, bit15:8 최대 logit, bit31 valid
//   0x100 BATCH_CYC   RO  START부터 done까지 사이클 (마지막 batch)
//   0x104 WBYTES      RO  마지막 batch에서 읽은 weight B
//   0x108 IDMA_CYC    RO  이미지가 abuf에 다 들어올 때까지 사이클
//   0x10C ROWWAIT     RO  엔진이 weight 행을 기다린 사이클
//   0x110 TOT_WB_LO   RO  CNT_CLR 이후 weight B 하위 (읽을 때 상위를 잡아 둔다)
//   0x114 TOT_WB_HI   RO  잡아 둔 상위
//   0x118 TOT_BATCH   RO  CNT_CLR 이후 batch 수
//   0x140 TIME_US_LO  RO  us 카운터 하위 (읽을 때 상위를 잡아 둔다)
//   0x144 TIME_US_HI  RO  잡아 둔 상위
//   0x148 CYCLE_LO    RO  사이클 카운터 하위 (읽을 때 상위를 잡아 둔다)
//   0x14C CYCLE_HI    RO  잡아 둔 상위
module npu_top #(
    parameter AW         = 32,
    parameter CLK_MHZ    = 100,
    parameter P          = 64
) (
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:m_axi, ASSOCIATED_RESET aresetn, FREQ_HZ 100000000" *)
    input                 aclk,
    input                 aresetn,

    // AXI4-Lite slave (CSR)
    input      [11:0]     s_axi_awaddr,
    input      [2:0]      s_axi_awprot,
    input                 s_axi_awvalid,
    output                s_axi_awready,
    input      [31:0]     s_axi_wdata,
    input      [3:0]      s_axi_wstrb,
    input                 s_axi_wvalid,
    output                s_axi_wready,
    output     [1:0]      s_axi_bresp,
    output reg            s_axi_bvalid,
    input                 s_axi_bready,
    input      [11:0]     s_axi_araddr,
    input      [2:0]      s_axi_arprot,
    input                 s_axi_arvalid,
    output                s_axi_arready,
    output reg [31:0]     s_axi_rdata,
    output     [1:0]      s_axi_rresp,
    output reg            s_axi_rvalid,
    input                 s_axi_rready,

    // AXI4 읽기 master (DDR)
    output     [AW-1:0]   m_axi_araddr,
    output     [7:0]      m_axi_arlen,
    output     [2:0]      m_axi_arsize,
    output     [1:0]      m_axi_arburst,
    output     [3:0]      m_axi_arcache,
    output     [2:0]      m_axi_arprot,
    output                m_axi_arvalid,
    input                 m_axi_arready,
    input      [255:0]    m_axi_rdata,
    input      [1:0]      m_axi_rresp,
    input                 m_axi_rlast,
    input                 m_axi_rvalid,
    output                m_axi_rready,

    input                 i_calib_done,
    output                o_busy
);

    localparam MAX_BATCH = 16;

    wire rstn = aresetn;

    reg [4:0]           cfg_n_active;
    reg                 cfg_alloc_en;
    reg [AW-1:0]        bias_addr;
    reg [9:0]           bias_lines;
    reg [AW-1:0]        l_waddr [0:2];
    reg [11:0]          l_nout  [0:2];
    reg [31:0]          l_shape [0:2];
    reg [11:0]          l_bias  [0:2];
    reg [4:0]           batch;
    reg [AW-1:0]        img     [0:MAX_BATCH-1];
    reg                 p_start, p_bias, p_errclr, p_cntclr;

    reg [63:0] us_cnt, cyc_cnt;
    reg [7:0]  pre;
    always @(posedge aclk or negedge rstn) begin
        if (!rstn) begin
            us_cnt <= 64'd0; cyc_cnt <= 64'd0; pre <= 8'd0;
        end else begin
            cyc_cnt <= cyc_cnt + 1'b1;
            if (pre == CLK_MHZ - 1) begin
                pre <= 8'd0;
                us_cnt <= us_cnt + 1'b1;
            end else
                pre <= pre + 1'b1;
        end
    end

    wire                  c_busy, c_done, c_bias_busy, c_bias_done, c_desc_err, c_rresp_err;
    wire [1:0]            c_ring_err;
    wire                  c_ring_empty, c_in_sel;
    wire [3:0]            c_eng_state;
    wire [MAX_BATCH-1:0]  c_res_valid;
    wire [MAX_BATCH*4-1:0] c_res_class;
    wire [MAX_BATCH*8-1:0] c_res_logit;
    wire [31:0]           c_batch_cyc, c_idma_cyc, c_rowwait, c_wbytes, c_tot_batches;
    wire [63:0]           c_tot_wbytes;

    wire [3*AW-1:0] f_waddr = {l_waddr[2], l_waddr[1], l_waddr[0]};
    wire [3*12-1:0] f_nout  = {l_nout[2], l_nout[1], l_nout[0]};
    wire [3*8-1:0]  f_tiles = {l_shape[2][7:0], l_shape[1][7:0], l_shape[0][7:0]};
    wire [3*7-1:0]  f_lanes = {l_shape[2][14:8], l_shape[1][14:8], l_shape[0][14:8]};
    wire [3*7-1:0]  f_beats = {l_shape[2][22:16], l_shape[1][22:16], l_shape[0][22:16]};
    wire [3*6-1:0]  f_shift = {l_shape[2][29:24], l_shape[1][29:24], l_shape[0][29:24]};
    wire [2:0]      f_relu  = {l_shape[2][31], l_shape[1][31], l_shape[0][31]};
    wire [3*12-1:0] f_bias  = {l_bias[2], l_bias[1], l_bias[0]};
    wire [MAX_BATCH*AW-1:0] f_img;
    genvar gi;
    generate
        for (gi = 0; gi < MAX_BATCH; gi = gi + 1) begin : g_img
            assign f_img[gi*AW +: AW] = img[gi];
        end
    endgenerate

    npu_core #(.AW(AW), .P(P), .MAX_BATCH(MAX_BATCH)) u_core (
        .i_clk(aclk), .i_rstn(rstn),
        .i_start(p_start), .i_bias_load(p_bias), .i_err_clr(p_errclr),
        .i_alloc_en(cfg_alloc_en), .i_n_active(cfg_n_active),
        .i_bias_addr(bias_addr), .i_bias_lines(bias_lines),
        .i_l_waddr(f_waddr), .i_l_nout(f_nout), .i_l_tiles(f_tiles), .i_l_lanes(f_lanes),
        .i_l_beats(f_beats), .i_l_shift(f_shift), .i_l_relu(f_relu), .i_l_bias_idx(f_bias),
        .i_batch(batch), .i_img_addr(f_img),
        .o_busy(c_busy), .o_done(c_done), .o_bias_busy(c_bias_busy), .o_bias_done(c_bias_done),
        .o_desc_err(c_desc_err), .o_rresp_err(c_rresp_err), .o_ring_err(c_ring_err),
        .o_ring_empty(c_ring_empty), .o_eng_state(c_eng_state),
        .o_res_valid(c_res_valid), .o_res_class(c_res_class), .o_res_logit(c_res_logit),
        .o_cnt_batch_cyc(c_batch_cyc), .o_cnt_idma_cyc(c_idma_cyc), .o_cnt_rowwait(c_rowwait),
        .o_cnt_wbytes(c_wbytes), .o_tot_wbytes(c_tot_wbytes), .o_tot_batches(c_tot_batches),
        .i_cnt_clr(p_cntclr), .o_in_sel(c_in_sel),
        .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen), .m_axi_arsize(m_axi_arsize),
        .m_axi_arburst(m_axi_arburst), .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot),
        .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
        .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp), .m_axi_rlast(m_axi_rlast),
        .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready));

    assign o_busy = c_busy;

    // 쓰기. 주소와 데이터를 함께 받고 한 번에 하나만 처리한다
    wire w_go = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid;
    assign s_axi_awready = w_go;
    assign s_axi_wready  = w_go;
    assign s_axi_bresp   = 2'b00;
    wire [11:0] wa = s_axi_awaddr;
    wire [31:0] wd = s_axi_wdata;
    wire [9:0]  ww = wa[11:2];
    wire        w_layer = (ww >= 10'h008) && (ww < 10'h014);   // 0x020..0x04F
    wire [1:0]  w_l     = ww[3:2] - 2'd2;                      // 2,3,0 -> 0,1,2
    wire        w_img   = (ww >= 10'h018) && (ww < 10'h028);   // 0x060..0x09F
    wire [3:0]  w_i     = ww[3:0] - 4'h8;

    integer i;
    always @(posedge aclk or negedge rstn) begin
        if (!rstn) begin
            s_axi_bvalid <= 1'b0;
            cfg_n_active <= 5'd16;
            cfg_alloc_en <= 1'b0;
            bias_addr    <= 'd0;
            bias_lines   <= 10'd0;
            batch        <= 5'd1;
            p_start <= 1'b0; p_bias <= 1'b0; p_errclr <= 1'b0; p_cntclr <= 1'b0;
            for (i = 0; i < 3; i = i + 1) begin
                l_waddr[i] <= 'd0; l_nout[i] <= 12'd1; l_shape[i] <= 32'd0; l_bias[i] <= 12'd0;
            end
            for (i = 0; i < MAX_BATCH; i = i + 1) img[i] <= 'd0;
        end else begin
            p_start <= 1'b0; p_bias <= 1'b0; p_errclr <= 1'b0; p_cntclr <= 1'b0;
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
            if (w_go) begin
                s_axi_bvalid <= 1'b1;
                case (wa[11:2])
                    10'h002: begin   // 0x008 CTRL
                        p_start  <= wd[0];
                        p_bias   <= wd[1];
                        p_errclr <= wd[2];
                        p_cntclr <= wd[3];
                    end
                    10'h004: begin   // 0x010 CFG
                        cfg_n_active <= wd[4:0];
                        cfg_alloc_en <= wd[8];
                    end
                    10'h005: bias_addr  <= wd;        // 0x014
                    10'h006: bias_lines <= wd[9:0];   // 0x018
                    10'h014: batch      <= wd[4:0];   // 0x050
                    default: ;
                endcase
                if (w_layer)
                    case (ww[1:0])
                        2'd0: l_waddr[w_l] <= wd;
                        2'd1: l_nout [w_l] <= wd[11:0];
                        2'd2: l_shape[w_l] <= wd;
                        2'd3: l_bias [w_l] <= wd[11:0];
                    endcase
                if (w_img)
                    img[w_i] <= wd;
            end
        end
    end

    // 읽기
    assign s_axi_arready = !s_axi_rvalid;
    assign s_axi_rresp   = 2'b00;
    reg [31:0] tot_hi_q, us_hi_q, cyc_hi_q;
    wire [11:0] ra = s_axi_araddr;
    wire [9:0]  rw = ra[11:2];
    wire        r_layer = (rw >= 10'h008) && (rw < 10'h014);
    wire [1:0]  r_l     = rw[3:2] - 2'd2;
    wire        r_img   = (rw >= 10'h018) && (rw < 10'h028);
    wire [3:0]  r_i     = rw[3:0] - 4'h8;
    wire        r_res   = (rw >= 10'h030) && (rw < 10'h040);   // 0x0C0..0x0FF
    wire [3:0]  r_k     = rw[3:0];
    reg  [31:0] r_layer_q;
    always @* begin
        case (rw[1:0])
            2'd0: r_layer_q = l_waddr[r_l];
            2'd1: r_layer_q = {20'd0, l_nout[r_l]};
            2'd2: r_layer_q = l_shape[r_l];
            default: r_layer_q = {20'd0, l_bias[r_l]};
        endcase
    end

    always @(posedge aclk or negedge rstn) begin
        if (!rstn) begin
            s_axi_rvalid <= 1'b0;
            s_axi_rdata  <= 32'd0;
            tot_hi_q <= 32'd0; us_hi_q <= 32'd0; cyc_hi_q <= 32'd0;
        end else begin
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_rvalid <= 1'b1;
                casez (rw)
                    10'h000: s_axi_rdata <= 32'h4E50_5531;
                    10'h001: s_axi_rdata <= 32'h0001_0000;
                    10'h003: s_axi_rdata <= {16'd0, c_eng_state, 1'b0, c_in_sel, c_desc_err,
                                             c_rresp_err, c_ring_err, c_ring_empty, i_calib_done,
                                             c_bias_done, c_bias_busy, c_done, c_busy};
                    10'h004: s_axi_rdata <= {23'd0, cfg_alloc_en, 3'd0, cfg_n_active};
                    10'h005: s_axi_rdata <= bias_addr;
                    10'h006: s_axi_rdata <= {22'd0, bias_lines};
                    10'h014: s_axi_rdata <= {27'd0, batch};
                    10'h040: s_axi_rdata <= c_batch_cyc;
                    10'h041: s_axi_rdata <= c_wbytes;
                    10'h042: s_axi_rdata <= c_idma_cyc;
                    10'h043: s_axi_rdata <= c_rowwait;
                    10'h044: begin s_axi_rdata <= c_tot_wbytes[31:0]; tot_hi_q <= c_tot_wbytes[63:32]; end
                    10'h045: s_axi_rdata <= tot_hi_q;
                    10'h046: s_axi_rdata <= c_tot_batches;
                    10'h050: begin s_axi_rdata <= us_cnt[31:0];  us_hi_q  <= us_cnt[63:32];  end
                    10'h051: s_axi_rdata <= us_hi_q;
                    10'h052: begin s_axi_rdata <= cyc_cnt[31:0]; cyc_hi_q <= cyc_cnt[63:32]; end
                    10'h053: s_axi_rdata <= cyc_hi_q;
                    default: s_axi_rdata <= r_layer ? r_layer_q :
                                            r_img   ? img[r_i] :
                                            r_res   ? {c_res_valid[r_k], 15'd0,
                                                       c_res_logit[r_k*8 +: 8], 4'd0,
                                                       c_res_class[r_k*4 +: 4]} : 32'd0;
                endcase
            end
        end
    end

endmodule
