`timescale 1ns / 1ps

// tb_npu_system - M_big 모델로 npu_top 전체 시험 (FC1 -> FC2 -> FC3)
//   CSR task(펌웨어와 같은 순서) -> npu_top -> AXI 읽기 -> axi_ddr_model
// 검사
//   - 세 레이어의 모든 결과를 golden_out{1,2,3}.hex와 비트 비교 (golden은 이미지 0..99)
//   - RES 레지스터의 class와 max logit
//   - batch당 가중치 2,692,096 B, DDR 규칙 위반 0, 오류 플래그 0
//   - B = 0 descriptor는 desc_err만 세우고 시작하지 않는다
// plusarg: SET=0 기능(기본), 1 시간 측정 B=1,2,3,4,8,16, 2 넷리스트용 B=1,5
//   N=slot 수(16) LAT(20) RATE(10000) REFP/REFL(0/0). LAT부터는 axi_ddr_model 참고
// $readmemh가 루트 기준 상대 경로라 프로젝트 루트에서 실행한다 (run.sh)
// -d NETLIST(run_netlist.sh)면 내부 신호가 없어 결과 모니터를 빼고 class와 logit만 본다
module tb_npu_system;
    localparam [31:0] BASE  = 32'h8000_0000;
    localparam [31:0] IMG0  = BASE + 32'h0030_0000;
    localparam NIMG_GOLD    = 100;

    reg clk = 1'b0, rstn = 1'b0;
    always #5 clk = ~clk;

    // DUT
    reg  [11:0] awaddr = 0, araddr = 0;
    reg         awvalid = 0, wvalid = 0, arvalid = 0;
    reg  [31:0] wdata = 0;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    wire [31:0]  m_araddr;
    wire [7:0]   m_arlen;
    wire [2:0]   m_arsize, m_arprot;
    wire [1:0]   m_arburst, m_rresp;
    wire [3:0]   m_arcache;
    wire         m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;
    wire [255:0] m_rdata;
    wire         npu_busy;

    npu_top dut (
        .aclk(clk), .aresetn(rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(1'b1),
        .m_axi_araddr(m_araddr), .m_axi_arlen(m_arlen), .m_axi_arsize(m_arsize),
        .m_axi_arburst(m_arburst), .m_axi_arcache(m_arcache), .m_axi_arprot(m_arprot),
        .m_axi_arvalid(m_arvalid), .m_axi_arready(m_arready),
        .m_axi_rdata(m_rdata), .m_axi_rresp(m_rresp), .m_axi_rlast(m_rlast),
        .m_axi_rvalid(m_rvalid), .m_axi_rready(m_rready),
        .i_calib_done(1'b1), .o_busy(npu_busy));

    reg  [31:0] lat = 20, rate = 10000, refp = 0, refl = 0;
    wire [63:0] ddr_beats;
    wire [31:0] ddr_errors, ddr_maxq;

    axi_ddr_model #(.BASE(BASE)) ddr (
        .i_clk(clk), .i_rstn(rstn), .lat(lat), .rate(rate), .ref_per(refp), .ref_len(refl),
        .s_axi_araddr(m_araddr), .s_axi_arlen(m_arlen), .s_axi_arsize(m_arsize),
        .s_axi_arburst(m_arburst), .s_axi_arvalid(m_arvalid), .s_axi_arready(m_arready),
        .s_axi_rdata(m_rdata), .s_axi_rresp(m_rresp), .s_axi_rlast(m_rlast),
        .s_axi_rvalid(m_rvalid), .s_axi_rready(m_rready),
        .o_beats(ddr_beats), .o_errors(ddr_errors), .o_max_q(ddr_maxq));

    // golden
    reg [7:0] g1 [0:NIMG_GOLD*2048-1];
    reg [7:0] g2 [0:NIMG_GOLD*512-1];
    reg [7:0] g3 [0:NIMG_GOLD*10-1];
    initial begin
        $readmemh("software/model_weights/M_big/ddr3_image.hex", ddr.model_mem);
        $readmemh("hardware/sim/npu_system/data/images_tb.hex", ddr.img_mem);
        $readmemh("software/model_weights/M_big/golden/golden_out1.hex", g1);
        $readmemh("software/model_weights/M_big/golden/golden_out2.hex", g2);
        $readmemh("software/model_weights/M_big/golden/golden_out3.hex", g3);
    end

    // CSR 접근
    task csr_wr(input [11:0] a, input [31:0] d);
        begin
            @(negedge clk);
            awaddr = a; wdata = d; awvalid = 1'b1; wvalid = 1'b1;
            while (!awready) @(negedge clk);
            @(negedge clk);
            awvalid = 1'b0; wvalid = 1'b0;
            while (bvalid) @(negedge clk);
        end
    endtask

    task csr_rd(input [11:0] a, output [31:0] d);
        begin
            @(negedge clk);
            araddr = a; arvalid = 1'b1;
            while (!arready) @(negedge clk);
            @(negedge clk);
            arvalid = 1'b0;
            while (!rvalid) @(negedge clk);
            d = rdata;
            @(negedge clk);
        end
    endtask

    // 엔진이 내는 결과를 모두 golden과 비교
    integer bimg [0:15];
    integer res_ok = 0, res_bad = 0, res_skip = 0;
    integer layer_cnt [0:2];
    reg [7:0] exp_v;
    integer im;
    initial begin layer_cnt[0] = 0; layer_cnt[1] = 0; layer_cnt[2] = 0; end
`ifndef NETLIST
    always @(posedge clk) begin
        if (dut.u_core.res_valid) begin
            im = bimg[dut.u_core.res_batch];
            layer_cnt[dut.u_core.res_layer] = layer_cnt[dut.u_core.res_layer] + 1;
            if (im < NIMG_GOLD) begin
                case (dut.u_core.res_layer)
                    2'd0: exp_v = g1[im*2048 + dut.u_core.res_out];
                    2'd1: exp_v = g2[im*512  + dut.u_core.res_out];
                    default: exp_v = g3[im*10 + dut.u_core.res_out];
                endcase
                if (dut.u_core.res_data !== exp_v) begin
                    res_bad = res_bad + 1;
                    if (res_bad <= 10)
                        $display("MISMATCH layer %0d img %0d out %0d: got %0d exp %0d",
                                 dut.u_core.res_layer, im, dut.u_core.res_out,
                                 $signed(dut.u_core.res_data), $signed(exp_v));
                end else
                    res_ok = res_ok + 1;
            end else
                res_skip = res_skip + 1;
        end
    end
`endif

    // batch 하나 실행
    integer class_bad = 0, batches = 0, wb_bad = 0;
    integer n_slots;

    function integer gold_class;
        input integer img;
        integer k, best;
        begin
            best = 0;
            for (k = 1; k < 10; k = k + 1)
                if ($signed(g3[img*10 + k]) > $signed(g3[img*10 + best])) best = k;
            gold_class = best;
        end
    endfunction

    task run_batch(input integer B);
        reg [31:0] st, r, cyc, wb, idc, rw;
        integer i, guard, gc;
        begin
            for (i = 0; i < B; i = i + 1)
                csr_wr(12'h060 + 4*i, IMG0 + bimg[i] * 784);
            csr_wr(12'h050, B);
            layer_cnt[0] = 0; layer_cnt[1] = 0; layer_cnt[2] = 0;
            csr_wr(12'h008, 32'h1);                         // START
            guard = 0;
            st = 0;
            while (!st[1] && guard < 2000000) begin
                repeat (200) @(posedge clk);
                csr_rd(12'h00C, st);
                guard = guard + 200;
            end
            if (!st[1]) begin
                $display("ERROR batch timeout, status %h", st);
                class_bad = class_bad + 1;
            end
            for (i = 0; i < B; i = i + 1) begin
                csr_rd(12'h0C0 + 4*i, r);
                if (bimg[i] < NIMG_GOLD) begin
                    gc = gold_class(bimg[i]);
                    if (!r[31] || r[3:0] != gc ||
                        r[15:8] != g3[bimg[i]*10 + gc]) begin
                        class_bad = class_bad + 1;
                        $display("ERROR class img %0d: reg %h, golden class %0d logit %0d",
                                 bimg[i], r, gc, $signed(g3[bimg[i]*10 + gc]));
                    end
                end
            end
            csr_rd(12'h100, cyc);
            csr_rd(12'h104, wb);
            csr_rd(12'h108, idc);
            csr_rd(12'h10C, rw);
            if (wb != 2692096) wb_bad = wb_bad + 1;
`ifdef NETLIST
            res_ok = res_ok + B;                            // class는 위에서 확인
`else
            if (layer_cnt[0] != 2048*B || layer_cnt[1] != 512*B || layer_cnt[2] != 10*B) begin
                class_bad = class_bad + 1;
                $display("ERROR result counts %0d %0d %0d", layer_cnt[0], layer_cnt[1], layer_cnt[2]);
            end
`endif
            batches = batches + 1;
            $display("BATCH B=%0d N=%0d cycles=%0d (%0d.%02d us) wbytes=%0d idma=%0d rowwait=%0d status=%h",
                     B, n_slots, cyc, cyc / 100, cyc % 100, wb, idc, rw, st);
        end
    endtask

    integer set, i, b;
    reg [31:0] v;
    initial begin
        if (!$value$plusargs("SET=%d", set))   set = 0;
        if (!$value$plusargs("N=%d", n_slots)) n_slots = 16;
        if ($value$plusargs("LAT=%d", v))  lat  = v;
        if ($value$plusargs("RATE=%d", v)) rate = v;
        if ($value$plusargs("REFP=%d", v)) refp = v;
        if ($value$plusargs("REFL=%d", v)) refl = v;
        for (i = 0; i < 16; i = i + 1) bimg[i] = 0;

        repeat (5) @(negedge clk);
        rstn = 1'b1;
        repeat (5) @(negedge clk);

        csr_rd(12'h000, v);
        if (v != 32'h4E505531) begin $display("ERROR ID %h", v); class_bad = class_bad + 1; end

        // 레이어 설정 (quantization_metadata.json, P=64)
        //               waddr                    nout        relu  shift      beats      lanes     tiles      bias idx
        csr_wr(12'h020, BASE + 32'h0000_0000); csr_wr(12'h024, 2048); csr_wr(12'h028, {1'b1, 1'b0, 6'd11, 1'b0, 7'd25, 1'b0, 7'd16, 8'd13}); csr_wr(12'h02C, 0);
        csr_wr(12'h030, BASE + 32'h0019_0000); csr_wr(12'h034, 512);  csr_wr(12'h038, {1'b1, 1'b0, 6'd9,  1'b0, 7'd64, 1'b0, 7'd64, 8'd32}); csr_wr(12'h03C, 2048);
        csr_wr(12'h040, BASE + 32'h0029_0000); csr_wr(12'h044, 10);   csr_wr(12'h048, {1'b0, 1'b0, 6'd11, 1'b0, 7'd16, 1'b0, 7'd64, 8'd8});  csr_wr(12'h04C, 2560);

        // bias table 322줄(DDR +0x2A0000)을 읽은 뒤 할당을 켠다
        csr_wr(12'h014, BASE + 32'h002A_0000);
        csr_wr(12'h018, 322);
        csr_wr(12'h008, 32'h2);
        v = 0;
        while (!v[3]) begin repeat (50) @(posedge clk); csr_rd(12'h00C, v); end
        csr_wr(12'h010, (1 << 8) | n_slots);

        // B = 0: desc_err가 서고 시작하지 않아야 한다
        csr_wr(12'h050, 0);
        csr_wr(12'h008, 32'h1);
        csr_rd(12'h00C, v);
        if (!v[9] || v[0]) begin $display("ERROR desc_err not raised (%h)", v); class_bad = class_bad + 1; end
        csr_wr(12'h008, 32'h4);
        csr_rd(12'h00C, v);
        if (v[9]) begin $display("ERROR desc_err not cleared"); class_bad = class_bad + 1; end

        if (set == 0) begin
            bimg[0] = 0;                                           run_batch(1);
            bimg[0] = 1; bimg[1] = 2;                              run_batch(2);
            bimg[0] = 3; bimg[1] = 4; bimg[2] = 5;                 run_batch(3);
            bimg[0] = 99; bimg[1] = 50; bimg[2] = 7; bimg[3] = 7; bimg[4] = 98; run_batch(5);
            for (i = 0; i < 16; i = i + 1) bimg[i] = 6 + i;        run_batch(16);
        end else if (set == 2) begin
            bimg[0] = 1;                                           run_batch(1);
            bimg[0] = 99; bimg[1] = 50; bimg[2] = 7; bimg[3] = 7; bimg[4] = 98; run_batch(5);
        end else begin
            for (b = 1; b <= 16; b = b * 2) begin
                for (i = 0; i < b; i = i + 1) bimg[i] = i;
                run_batch(b);
                if (b == 2) begin
                    for (i = 0; i < 3; i = i + 1) bimg[i] = i;
                    run_batch(3);
                end
            end
        end

        csr_rd(12'h00C, v);
        $display("STATUS %h  ddr beats=%0d errors=%0d max_queue=%0d", v, ddr_beats, ddr_errors, ddr_maxq);
        $display("RESULTS ok=%0d bad=%0d skipped=%0d class_err=%0d wbytes_err=%0d batches=%0d",
                 res_ok, res_bad, res_skip, class_bad, wb_bad, batches);
        if (res_bad == 0 && res_ok > 0 && class_bad == 0 && wb_bad == 0 && ddr_errors == 0 &&
            v[8:6] == 3'b000 && v[9] == 1'b0)
            $display("SUMMARY tb_npu_system PASS");
        else
            $display("SUMMARY tb_npu_system FAIL");
        $finish;
    end
endmodule
