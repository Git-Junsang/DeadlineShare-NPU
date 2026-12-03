`timescale 1ns / 1ps

// tb_mb_smoke - 블록 디자인(sim = 1)에서 실제 펌웨어 ELF를 부팅하는 시험
// UART v4 프레임을 보내고 응답을 확인한다. 추론은 돌리지 않는다
//   1. INFO(0x11)      -> INFO_DATA: 펌웨어 버전, NPU ready 0
//   2. CHECK_READY     -> ACK status 3 (적재한 것 없음)
//   3. BEGIN / WRITE_CHUNK / COMMIT, DDR +0에 64 B
//                      -> ACK, COMMIT detail = DDR에서 다시 읽은 CRC32
//   4. 없는 명령 0x55  -> ACK status 7
module tb_mb_smoke;
    parameter integer BAUD = 230400;
    localparam integer RATIO = 100000000 / (16 * BAUD);   // UART Lite 분주비
    localparam real    BIT   = 16.0 * RATIO * 10.0;       // ns

    reg clk = 1'b0, resetn = 1'b0, rxd = 1'b1;
    wire txd;
    always #5 clk = ~clk;

    system_wrapper dut (.clk(clk), .resetn(resetn), .calib(1'b1),
                        .UART_rxd(rxd), .UART_txd(txd), .led_calib(), .led_busy_n());

    // CRC32 (zlib)
    function [31:0] crc_step(input [31:0] c, input [7:0] b);
        integer k; reg [31:0] x;
        begin
            x = c ^ {24'd0, b};
            for (k = 0; k < 8; k = k + 1) x = x[0] ? (x >> 1) ^ 32'hEDB88320 : (x >> 1);
            crc_step = x;
        end
    endfunction

    // UART 송신 (보드로)
    task send_byte(input [7:0] b);
        integer i;
        begin
            rxd = 1'b0; #(BIT);
            for (i = 0; i < 8; i = i + 1) begin rxd = b[i]; #(BIT); end
            rxd = 1'b1; #(BIT);
        end
    endtask

    reg [7:0] pl [0:255];
    task send_frame(input [7:0] cmd, input [31:0] id, input integer n);
        integer i; reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            send_byte(8'hA5); send_byte(8'h5A);
            send_byte(8'h04);     c = crc_step(c, 8'h04);
            send_byte(cmd);       c = crc_step(c, cmd);
            send_byte(n[7:0]);    c = crc_step(c, n[7:0]);
            send_byte(n[15:8]);   c = crc_step(c, n[15:8]);
            for (i = 0; i < 4; i = i + 1) begin send_byte(id[8*i +: 8]); c = crc_step(c, id[8*i +: 8]); end
            for (i = 0; i < n; i = i + 1) begin send_byte(pl[i]); c = crc_step(c, pl[i]); end
            c = ~c;
            for (i = 0; i < 4; i = i + 1) send_byte(c[8*i +: 8]);
        end
    endtask

    // UART 수신 (보드에서)
    reg [7:0] rq [0:4095];
    integer rq_w = 0, rq_r = 0, k;
    reg [7:0] rb;
    always @(negedge txd) if (resetn) begin
        #(BIT * 1.5);
        for (k = 0; k < 8; k = k + 1) begin rb[k] = txd; #(BIT); end
        rq[rq_w % 4096] = rb; rq_w = rq_w + 1;
    end

    task get_byte(output [7:0] b, input real limit_ns);
        real t0;
        begin
            t0 = $realtime;
            while (rq_r == rq_w && $realtime - t0 < limit_ns) #(BIT);
            if (rq_r == rq_w) b = 8'hXX;
            else begin b = rq[rq_r % 4096]; rq_r = rq_r + 1; end
        end
    endtask

    reg [7:0] rp [0:4095];
    integer errors = 0;
    task recv_frame(output [7:0] cmd, output [31:0] id, output integer n);
        reg [7:0] b, h [0:7]; reg [31:0] c, rc; integer i, guard;
        begin
            cmd = 8'hFF; id = 0; n = -1; guard = 0;
            get_byte(b, 20.0e6);
            while (b !== 8'hA5 && guard < 64) begin get_byte(b, 2.0e6); guard = guard + 1; end
            get_byte(b, 1.0e6);
            if (b !== 8'h5A) begin $display("ERROR no frame start"); errors = errors + 1; end
            else begin
                c = 32'hFFFFFFFF;
                for (i = 0; i < 8; i = i + 1) begin get_byte(h[i], 1.0e6); c = crc_step(c, h[i]); end
                n = {h[3], h[2]};
                for (i = 0; i < n; i = i + 1) begin get_byte(rp[i], 1.0e6); c = crc_step(c, rp[i]); end
                for (i = 0; i < 4; i = i + 1) begin get_byte(b, 1.0e6); rc[8*i +: 8] = b; end
                if (h[0] !== 8'h04 || rc !== ~c) begin
                    $display("ERROR reply version %h or CRC %h != %h", h[0], rc, ~c); errors = errors + 1;
                end
                cmd = h[1]; id = {h[7], h[6], h[5], h[4]};
            end
        end
    endtask

    task expect_ack(input [7:0] acked, input [7:0] status, input [31:0] detail, input check_detail);
        reg [7:0] cmd; reg [31:0] id, d; integer n;
        begin
            recv_frame(cmd, id, n);
            d = {rp[5], rp[4], rp[3], rp[2]};
            if (cmd !== 8'h02 || n != 6 || rp[0] !== acked || rp[1] !== status ||
                (check_detail && d !== detail)) begin
                $display("ERROR ACK for %h: cmd %h len %0d acked %h status %h detail %h (want status %h detail %h)",
                         acked, cmd, n, rp[0], rp[1], d, status, detail);
                errors = errors + 1;
            end else
                $display("ok ACK %h status %0d detail %h", acked, status, d);
        end
    endtask

    integer i;
    reg [7:0] cmd; reg [31:0] id, w0, w1, w2, dcrc;
    integer n;
    initial begin
        $display("tb_mb_smoke: BAUD %0d (divider %0d, bit %0.1f ns)", BAUD, RATIO, BIT);
        repeat (20) @(posedge clk);
        resetn = 1'b1;
        #(2000000);                                  // 부팅: BSS 초기화 약 1 ms

        send_frame(8'h11, 32'hFFFFFFFF, 0);          // INFO
        recv_frame(cmd, id, n);
        w0 = {rp[3], rp[2], rp[1], rp[0]}; w1 = {rp[7], rp[6], rp[5], rp[4]}; w2 = {rp[11], rp[10], rp[9], rp[8]};
        if (cmd !== 8'h12 || n != 184 || w0 !== 32'h00010000 || w1 !== 0 || w2 !== 16) begin
            $display("ERROR INFO reply cmd %h len %0d fw %h ready %h slots %0d", cmd, n, w0, w1, w2);
            errors = errors + 1;
        end else
            $display("ok INFO: firmware %h, NPU ready %0d, slots %0d", w0, w1, w2);

        for (i = 0; i < 16; i = i + 1) pl[i] = 8'h00;
        send_frame(8'h09, 32'hFFFFFFFF, 16);         // CHECK_READY, 적재 전
        expect_ack(8'h09, 8'd3, 0, 0);

        dcrc = 32'hFFFFFFFF;
        for (i = 0; i < 64; i = i + 1) dcrc = crc_step(dcrc, (i * 7 + 3) & 8'hFF);
        dcrc = ~dcrc;
        pl[0] = 0; {pl[4], pl[3], pl[2], pl[1]} = 0; {pl[8], pl[7], pl[6], pl[5]} = 64;
        {pl[12], pl[11], pl[10], pl[9]} = dcrc;
        send_frame(8'h06, 32'hFFFFFFFF, 13);         // BEGIN_REGION: 모델, DDR +0, 64 B
        expect_ack(8'h06, 8'd0, 0, 1);
        pl[0] = 0; {pl[4], pl[3], pl[2], pl[1]} = 0;
        for (i = 0; i < 64; i = i + 1) pl[5 + i] = (i * 7 + 3) & 8'hFF;
        send_frame(8'h07, 32'd0, 69);                // WRITE_CHUNK, offset 0
        expect_ack(8'h07, 8'd0, 64, 1);
        pl[0] = 0; {pl[4], pl[3], pl[2], pl[1]} = 64; {pl[8], pl[7], pl[6], pl[5]} = dcrc;
        send_frame(8'h08, 32'hFFFFFFFF, 9);          // COMMIT
        expect_ack(8'h08, 8'd0, dcrc, 1);

        send_frame(8'h55, 32'h12345678, 0);          // 없는 명령
        expect_ack(8'h55, 8'd7, 0, 0);

        $display("SUMMARY tb_mb_smoke %s (errors %0d)", errors == 0 ? "PASS" : "FAIL", errors);
        $finish;
    end
endmodule
