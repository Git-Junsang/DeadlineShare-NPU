`timescale 1ns / 1ps

// npu_core.v - batch 제어, DMA, 버퍼, 엔진
//   DDR --AXI--> npu_axi_rd --+--> bias 적재 ---> wbuf_ring.bload   (한 번)
//                             +--> npu_idma ----> abuf IN[in_sel]   (batch마다)
//                             +--> npu_wdma ----> wbuf_ring -> wbuf_fc_adapter
//                                                   -> fc_engine_stream <-> abuf
// batch 하나 (B와 이미지 주소 B개는 CSR)
//   1. START : 입력 DMA와 weight DMA가 같이 시작. 이미지가 오는 동안 FC1 행을 미리 채운다
//   2. 이미지가 다 들어오면 FC1, FC2, FC3 명령을 차례로 준다 (앞 레이어의 o_done 뒤)
//   3. B개의 class가 다 나오면 done, in_sel을 뒤집는다
// 다음 batch는 이번 batch가 끝날 때 펌웨어가 정하므로 입력은 FC1 전에 읽는다 (프리페치 없음)
module npu_core #(
    parameter AW         = 32,
    parameter P          = 64,
    parameter MAX_BATCH  = 16,
    parameter N_MAX      = 16
) (
    input                         i_clk,
    input                         i_rstn,

    // CSR 쪽
    input                         i_start,       // pulse
    input                         i_bias_load,   // pulse
    input                         i_err_clr,
    input                         i_alloc_en,
    input      [4:0]              i_n_active,
    input      [AW-1:0]           i_bias_addr,
    input      [9:0]              i_bias_lines,   // 32 B 줄, 1..512
    input      [3*AW-1:0]         i_l_waddr,
    input      [3*12-1:0]         i_l_nout,
    input      [3*8-1:0]          i_l_tiles,
    input      [3*7-1:0]          i_l_lanes,
    input      [3*7-1:0]          i_l_beats,
    input      [3*6-1:0]          i_l_shift,
    input      [2:0]              i_l_relu,
    input      [3*12-1:0]         i_l_bias_idx,
    input      [4:0]              i_batch,   // B, 1..16
    input      [MAX_BATCH*AW-1:0] i_img_addr,

    output                        o_busy,
    output reg                    o_done,   // sticky, 다음 START까지
    output reg                    o_bias_busy,
    output reg                    o_bias_done,   // sticky, 다음 적재까지
    output reg                    o_desc_err,    // sticky
    output                        o_rresp_err,
    output     [1:0]              o_ring_err,
    output                        o_ring_empty,
    output     [3:0]              o_eng_state,
    output reg [MAX_BATCH-1:0]    o_res_valid,
    output reg [MAX_BATCH*4-1:0]  o_res_class,
    output reg [MAX_BATCH*8-1:0]  o_res_logit,
    output reg [31:0]             o_cnt_batch_cyc,
    output reg [31:0]             o_cnt_idma_cyc,
    output reg [31:0]             o_cnt_rowwait,
    output reg [31:0]             o_cnt_wbytes,
    output reg [63:0]             o_tot_wbytes,
    output reg [31:0]             o_tot_batches,
    input                         i_cnt_clr,
    output reg                    o_in_sel,

    // AXI4 읽기 master
    output     [AW-1:0]           m_axi_araddr,
    output     [7:0]              m_axi_arlen,
    output     [2:0]              m_axi_arsize,
    output     [1:0]              m_axi_arburst,
    output     [3:0]              m_axi_arcache,
    output     [2:0]              m_axi_arprot,
    output                        m_axi_arvalid,
    input                         m_axi_arready,
    input      [255:0]            m_axi_rdata,
    input      [1:0]              m_axi_rresp,
    input                         m_axi_rlast,
    input                         m_axi_rvalid,
    output                        m_axi_rready
);

    localparam LAYER_W = 2, OUT_IDX_W = 11, TILE_IDX_W = 8, SHIFT_W = 6, ACC_W = 32;
    localparam BATCH_IDX_W = 4, BIAS_AW = 12;
    localparam CLI_BIAS = 0, CLI_IDMA = 1, CLI_WDMA = 2;

    // batch 제어
    localparam S_IDLE = 3'd0, S_LOAD = 3'd1, S_LAYER = 3'd2, S_WAIT = 3'd3, S_FIN = 3'd4;
    reg [2:0]  st;
    reg [1:0]  layer;
    reg        eng_start;
    reg [4:0]  n_class;
    reg [31:0] cyc;

    reg  [4:0] batch_q;   // START 때의 B
    wire eng_done, eng_busy;
    wire idma_busy, wdma_busy;
    wire [3:0] eng_state_w;
    wire desc_ok, start_ok;
    wire idma_start = (st == S_IDLE) && start_ok;
    wire wdma_start = idma_start;

    // descriptor 검사: 1 <= B <= 16, 이미지 주소 16 B 정렬
    reg addr_bad;
    integer a;
    always @* begin
        addr_bad = 1'b0;
        for (a = 0; a < MAX_BATCH; a = a + 1)
            if (a < i_batch && i_img_addr[a*AW +: 4] != 4'd0)
                addr_bad = 1'b1;
    end
    assign desc_ok  = (i_batch != 0) && (i_batch <= MAX_BATCH) && !addr_bad;
    assign start_ok = i_start && desc_ok && !o_bias_busy;

    assign o_busy = (st != S_IDLE);

    wire class_valid;
    wire [BATCH_IDX_W-1:0] class_batch;
    wire [3:0]             class_idx;
    wire signed [7:0]      class_logit;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            st              <= S_IDLE;
            layer           <= 2'd0;
            eng_start       <= 1'b0;
            n_class         <= 5'd0;
            batch_q         <= 5'd1;
            cyc             <= 32'd0;
            o_done          <= 1'b0;
            o_desc_err      <= 1'b0;
            o_in_sel        <= 1'b0;
            o_res_valid     <= 'd0;
            o_res_class     <= 'd0;
            o_res_logit     <= 'd0;
            o_cnt_batch_cyc <= 32'd0;
            o_cnt_idma_cyc  <= 32'd0;
            o_cnt_rowwait   <= 32'd0;
            o_tot_batches   <= 32'd0;
        end else begin
            eng_start <= 1'b0;
            if (i_err_clr) o_desc_err <= 1'b0;
            if (i_cnt_clr) o_tot_batches <= 32'd0;
            if (st != S_IDLE) cyc <= cyc + 1'b1;

            if (class_valid) begin
                o_res_valid[class_batch]           <= 1'b1;
                o_res_class[class_batch*4 +: 4]    <= class_idx;
                o_res_logit[class_batch*8 +: 8]    <= class_logit;
                n_class <= n_class + 1'b1;
            end
            if (st == S_LAYER && eng_state_w == 4'd1)   // 엔진 S_WAIT_ROW
                o_cnt_rowwait <= o_cnt_rowwait + 1'b1;

            case (st)
                S_IDLE: begin
                    if (i_start && !desc_ok)
                        o_desc_err <= 1'b1;
                    if (start_ok) begin
                        st             <= S_LOAD;
                        o_done         <= 1'b0;
                        cyc            <= 32'd1;
                        batch_q        <= i_batch;
                        n_class        <= 5'd0;
                        o_res_valid    <= 'd0;
                        o_cnt_rowwait  <= 32'd0;
                    end
                end
                S_LOAD: if (!idma_busy) begin
                    o_cnt_idma_cyc <= cyc;
                    layer     <= 2'd0;
                    eng_start <= 1'b1;
                    st        <= S_LAYER;
                end
                S_LAYER: if (eng_done) begin
                    if (layer == 2'd2) begin
                        st <= S_FIN;
                    end else begin
                        layer     <= layer + 1'b1;
                        eng_start <= 1'b1;
                    end
                end
                S_FIN: if (n_class == batch_q && !wdma_busy) begin
                    st              <= S_IDLE;
                    o_done          <= 1'b1;
                    o_in_sel        <= ~o_in_sel;
                    o_cnt_batch_cyc <= cyc;
                    o_tot_batches   <= o_tot_batches + 1'b1;
                end
                default: st <= S_IDLE;
            endcase
        end
    end

    // 엔진 레이어 명령, 레이어가 도는 동안 유지
    wire [11:0] cmd_nout  = i_l_nout [layer*12 +: 12];
    wire [7:0]  cmd_tiles = i_l_tiles[layer*8  +: 8];
    wire [6:0]  cmd_lanes = i_l_lanes[layer*7  +: 7];
    wire        cmd_relu  = i_l_relu [layer];

    // bias 적재 (M_big 322줄)
    reg  [AW-1:0] b_addr;
    reg  [9:0]    b_req_left;   // 아직 요청하지 않은 줄
    reg  [9:0]    b_line;       // 다음에 쓸 줄
    reg  [9:0]    b_total;
    wire [6:0]    b_beats = (b_req_left > 10'd64) ? 7'd64 : b_req_left[6:0];
    wire          b_req_valid = o_bias_busy && (b_req_left != 0);
    wire          b_req_ready;
    wire          b_d_valid;
    wire [255:0]  rd_data;

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_bias_busy <= 1'b0;
            o_bias_done <= 1'b0;
            b_addr      <= 'd0;
            b_req_left  <= 10'd0;
            b_line      <= 10'd0;
            b_total     <= 10'd0;
        end else if (i_bias_load && !o_bias_busy && st == S_IDLE) begin
            o_bias_busy <= (i_bias_lines != 0);
            o_bias_done <= (i_bias_lines == 0);
            b_addr      <= {i_bias_addr[AW-1:5], 5'd0};
            b_req_left  <= (i_bias_lines > 10'd512) ? 10'd512 : i_bias_lines;
            b_total     <= (i_bias_lines > 10'd512) ? 10'd512 : i_bias_lines;
            b_line      <= 10'd0;
        end else if (o_bias_busy) begin
            if (b_req_valid && b_req_ready) begin
                b_req_left <= b_req_left - b_beats;
                b_addr     <= b_addr + ({{(AW-7){1'b0}}, b_beats} << 5);
            end
            if (b_d_valid) begin
                b_line <= b_line + 1'b1;
                if (b_line + 1'b1 == b_total) begin
                    o_bias_busy <= 1'b0;
                    o_bias_done <= 1'b1;
                end
            end
        end
    end

    // AXI 읽기 master (bias, 입력, weight 공용)
    wire          i_req_valid, w_req_valid;
    wire          i_req_ready_w, w_req_ready;
    wire [AW-1:0] i_req_addr_w, w_req_addr;
    wire [6:0]    i_req_beats_w, w_req_beats;
    wire          i_d_valid, w_d_valid, i_d_ready;
    wire          rd_idle;

    // 동시 burst 4개면 2.9 GB/s에서 MIG 지연을 가리고,
    // MicroBlaze의 DDR 접근도 burst 4개까지만 기다린다
    npu_axi_rd #(.AW(AW), .NCLI(3), .MAXOUT(4)) u_rd (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_req_valid({w_req_valid, i_req_valid, b_req_valid}),
        .o_req_ready({w_req_ready, i_req_ready_w, b_req_ready}),
        .i_req_addr ({w_req_addr, i_req_addr_w, b_addr}),
        .i_req_beats({w_req_beats, i_req_beats_w, b_beats}),
        .o_rd_data(rd_data),
        .o_rd_valid({w_d_valid, i_d_valid, b_d_valid}),
        .i_rd_ready({1'b1, i_d_ready, 1'b1}),
        .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen),
        .m_axi_arsize(m_axi_arsize), .m_axi_arburst(m_axi_arburst),
        .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot),
        .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
        .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp),
        .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid),
        .m_axi_rready(m_axi_rready),
        .o_rresp_err(o_rresp_err), .i_err_clr(i_err_clr), .o_idle(rd_idle));

    always @(posedge i_clk or negedge i_rstn) begin
        if (!i_rstn) begin
            o_cnt_wbytes <= 32'd0;
            o_tot_wbytes <= 64'd0;
        end else begin
            // weight DMA로 간 R beat x 32 B
            if (start_ok && st == S_IDLE)
                o_cnt_wbytes <= 32'd0;
            else if (w_d_valid)
                o_cnt_wbytes <= o_cnt_wbytes + 32'd32;
            if (i_cnt_clr)
                o_tot_wbytes <= 64'd0;
            else if (w_d_valid)
                o_tot_wbytes <= o_tot_wbytes + 64'd32;
        end
    end

    // 입력 DMA
    wire                   ld_valid, ld_ready;
    wire [BATCH_IDX_W-1:0] ld_batch;
    wire [TILE_IDX_W-1:0]  ld_tile;
    wire [P*8-1:0]         ld_data;

    npu_idma #(.AW(AW), .P(P), .MAX_BATCH(MAX_BATCH)) u_idma (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_start(idma_start), .i_count(st == S_IDLE ? i_batch : batch_q), .i_addrs(i_img_addr), .o_busy(idma_busy),
        .o_req_valid(i_req_valid), .i_req_ready(i_req_ready_w),
        .o_req_addr(i_req_addr_w), .o_req_beats(i_req_beats_w),
        .i_d_valid(i_d_valid), .i_d_data(rd_data), .o_d_ready(i_d_ready),
        .o_ld_valid(ld_valid), .o_ld_batch(ld_batch), .o_ld_tile(ld_tile),
        .o_ld_data(ld_data), .i_ld_ready(ld_ready));

    // weight DMA, ring 버퍼
    wire                 can_alloc, alloc;
    wire [LAYER_W-1:0]   a_layer;
    wire [OUT_IDX_W-1:0] a_out;
    wire [SHIFT_W-1:0]   a_shift;
    wire [6:0]           a_beats;
    wire [BIAS_AW-1:0]   a_bidx;

    npu_wdma #(.AW(AW)) u_wdma (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_start(wdma_start), .o_busy(wdma_busy),
        .i_waddr(i_l_waddr), .i_nout(i_l_nout), .i_beats(i_l_beats),
        .i_shift(i_l_shift), .i_bias_idx(i_l_bias_idx),
        .i_can_alloc(can_alloc), .o_alloc(alloc),
        .o_alloc_layer(a_layer), .o_alloc_out(a_out), .o_alloc_shift(a_shift),
        .o_alloc_beats(a_beats), .o_alloc_bias_idx(a_bidx),
        .o_req_valid(w_req_valid), .i_req_ready(w_req_ready),
        .o_req_addr(w_req_addr), .o_req_beats(w_req_beats));

    wire                     h_ready, h_par, n_ready;
    wire [LAYER_W-1:0]       h_layer, n_layer;
    wire [OUT_IDX_W-1:0]     h_out, n_out;
    wire signed [ACC_W-1:0]  h_bias, n_bias;
    wire [SHIFT_W-1:0]       h_shift, n_shift;
    wire                     r_rd_en, r_rd_next, r_release;
    wire [4:0]               r_rd_word;
    wire [P*8-1:0]           r_rd_data;
    wire [4:0]               ring_used, ring_n;

    wbuf_ring #(.P(P), .N_MAX(N_MAX)) u_ring (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_alloc_en(i_alloc_en), .i_n_active(i_n_active), .o_n_active(ring_n),
        .o_empty(o_ring_empty), .o_used(ring_used),
        .o_err(o_ring_err), .i_err_clr(i_err_clr),
        .i_bload_valid(b_d_valid), .i_bload_line(b_line[8:0]), .i_bload_data(rd_data),
        .o_can_alloc(can_alloc), .i_alloc(alloc), .i_alloc_layer(a_layer),
        .i_alloc_out(a_out), .i_alloc_shift(a_shift), .i_alloc_beats(a_beats),
        .i_alloc_bias_idx(a_bidx),
        .i_fill_valid(w_d_valid), .i_fill_data(rd_data),
        .o_head_ready(h_ready), .o_head_layer(h_layer), .o_head_out(h_out),
        .o_head_bias(h_bias), .o_head_shift(h_shift), .o_head_parity(h_par),
        .o_next_ready(n_ready), .o_next_layer(n_layer), .o_next_out(n_out),
        .o_next_bias(n_bias), .o_next_shift(n_shift),
        .i_rd_en(r_rd_en), .i_rd_next(r_rd_next), .i_rd_word(r_rd_word),
        .o_rd_data(r_rd_data), .i_release(r_release));

    // 어댑터, 엔진, activation 버퍼
    wire                     e_rr0, e_rr1;
    wire [LAYER_W-1:0]       e_l0, e_l1, e_tl;
    wire [OUT_IDX_W-1:0]     e_o0, e_o1, e_to;
    wire signed [ACC_W-1:0]  e_b0, e_b1;
    wire [SHIFT_W-1:0]       e_s0, e_s1;
    wire                     e_tv0, e_tv1;
    wire [TILE_IDX_W-1:0]    e_ti;
    wire [P*8-1:0]           e_td;
    wire [1:0]               w_release;
    wire                     w_adv, w_target;
    wire [TILE_IDX_W-1:0]    w_tile;

    wbuf_fc_adapter #(.P(P)) u_adp (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_head_ready(h_ready), .i_head_layer(h_layer), .i_head_out(h_out),
        .i_head_bias(h_bias), .i_head_shift(h_shift), .i_head_parity(h_par),
        .i_next_ready(n_ready), .i_next_layer(n_layer), .i_next_out(n_out),
        .i_next_bias(n_bias), .i_next_shift(n_shift),
        .i_rd_data(r_rd_data), .o_rd_en(r_rd_en), .o_rd_next(r_rd_next),
        .o_rd_word(r_rd_word), .o_release(r_release),
        .i_wbuf_release(w_release), .i_wbuf_tile_advance(w_adv),
        .i_wbuf_tile_target_buf(w_target), .i_wbuf_tile_idx(w_tile),
        .o_row_ready0(e_rr0), .o_layer0(e_l0), .o_out0(e_o0), .o_bias0(e_b0), .o_shift0(e_s0),
        .o_row_ready1(e_rr1), .o_layer1(e_l1), .o_out1(e_o1), .o_bias1(e_b1), .o_shift1(e_s1),
        .o_tile_valid0(e_tv0), .o_tile_valid1(e_tv1), .o_tile_layer(e_tl),
        .o_tile_out(e_to), .o_tile_idx(e_ti), .o_tile_data(e_td));

    wire                   act_adv;
    wire [LAYER_W-1:0]     act_req_layer;
    wire [BATCH_IDX_W-1:0] act_req_batch;
    wire [TILE_IDX_W-1:0]  act_req_tile;
    wire                   act_valid;
    wire [LAYER_W-1:0]     act_layer;
    wire [BATCH_IDX_W-1:0] act_batch;
    wire [TILE_IDX_W-1:0]  act_tile;
    wire [P*8-1:0]         act_data;
    wire                   res_valid;
    wire [LAYER_W-1:0]     res_layer, res_buf;
    wire [BATCH_IDX_W-1:0] res_batch;
    wire [OUT_IDX_W-1:0]   res_out;
    wire signed [7:0]      res_data;
    assign o_eng_state = eng_state_w;

    fc_engine_stream #(.P(P), .MAX_BATCH(MAX_BATCH), .TILE_SUM_DEBUG(0)) u_eng (
        .i_clk(i_clk), .i_rstn(i_rstn),
        .i_start(eng_start), .i_layer_id(layer), .i_n_out(cmd_nout),
        .i_num_tiles(cmd_tiles), .i_last_valid_lanes(cmd_lanes),
        .i_batch_count(batch_q), .i_relu_enable(cmd_relu),
        .i_wbuf0_row_ready(e_rr0), .i_wbuf0_layer_id(e_l0), .i_wbuf0_out_idx(e_o0),
        .i_wbuf0_bias(e_b0), .i_wbuf0_shift(e_s0),
        .i_wbuf1_row_ready(e_rr1), .i_wbuf1_layer_id(e_l1), .i_wbuf1_out_idx(e_o1),
        .i_wbuf1_bias(e_b1), .i_wbuf1_shift(e_s1),
        .i_wbuf0_tile_valid(e_tv0), .i_wbuf0_tile_layer_id(e_tl), .i_wbuf0_tile_out_idx(e_to),
        .i_wbuf0_tile_idx(e_ti), .i_wbuf0_tile_data(e_td), .i_wbuf0_lane_valid({P{1'b1}}),
        .i_wbuf1_tile_valid(e_tv1), .i_wbuf1_tile_layer_id(e_tl), .i_wbuf1_tile_out_idx(e_to),
        .i_wbuf1_tile_idx(e_ti), .i_wbuf1_tile_data(e_td), .i_wbuf1_lane_valid({P{1'b1}}),
        .i_act_tile_valid(act_valid), .i_act_layer_id(act_layer), .i_act_batch_idx(act_batch),
        .i_act_tile_idx(act_tile), .i_act_tile_data(act_data), .i_act_lane_valid({P{1'b1}}),
        .o_wbuf_use(), .o_wbuf_release(w_release), .o_row_done(),
        .o_wbuf_tile_advance(w_adv), .o_wbuf_tile_target_buf(w_target),
        .o_wbuf_tile_idx(w_tile), .o_wbuf_tile_hold(),
        .o_act_tile_advance(act_adv), .o_act_req_layer_id(act_req_layer),
        .o_act_req_batch_idx(act_req_batch), .o_act_req_tile_idx(act_req_tile),
        .o_result_valid(res_valid), .o_result_layer_id(res_layer),
        .o_result_dst_act_buf_id(res_buf), .o_result_batch_idx(res_batch),
        .o_result_out_idx(res_out), .o_result_data(res_data),
        .o_class_valid(class_valid), .o_class_batch_idx(class_batch),
        .o_class_idx(class_idx), .o_class_max_logit(class_logit),
        .o_busy(eng_busy), .o_done(eng_done), .o_state(eng_state_w),
        .o_compute_layer_id(), .o_compute_out_idx(), .o_compute_tile_idx(),
        .o_compute_batch_idx(), .o_first_tile(), .o_middle_tile(), .o_last_tile(),
        .o_mac_fire(), .o_mac_tile_sum());

    abuf #(.P(P), .MAX_BATCH(MAX_BATCH)) u_abuf (
        .i_clk(i_clk), .i_rstn(i_rstn), .i_in_sel(o_in_sel),
        .i_rd_en(act_adv), .i_rd_layer(act_req_layer), .i_rd_batch(act_req_batch),
        .i_rd_tile(act_req_tile),
        .o_rd_valid(act_valid), .o_rd_layer(act_layer), .o_rd_batch(act_batch),
        .o_rd_tile(act_tile), .o_rd_data(act_data),
        .i_res_valid(res_valid), .i_res_buf(res_buf), .i_res_batch(res_batch),
        .i_res_out(res_out), .i_res_data(res_data),
        .i_ld_valid(ld_valid), .i_ld_sel(o_in_sel), .i_ld_batch(ld_batch),
        .i_ld_tile(ld_tile), .i_ld_data(ld_data), .o_ld_ready(ld_ready));

endmodule
