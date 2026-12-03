`timescale 1ns / 1ps

// tb_mac_quant - mac + quant 시험 (P=16, MAX_BATCH=2)
// 세트 1, 2는 tile 1개. 세트 3은 tile 2개로 batch별 누산값이 유지되는지 본다
// 세트 1: weight 1, bias -20, shift 1
//   batch 0: activation  -1 -> MAC  -16, quant  -18, ReLU -> 0
//   batch 1: activation -20 -> MAC -320, quant -170, 포화 -> -128
// 세트 2: weight -1, bias 20, shift 1
//   batch 0: activation -20 -> MAC 320, quant 170, 포화 -> 127
//   batch 1: activation -30 -> MAC 480, quant 250, 포화 -> 127
// 세트 3: tile 0 weight 1, tile 1 weight 2, bias 0, shift 0
//   batch 0: 16 + 64 = 80, batch 1: -16 - 64 = -80
module tb_mac_quant;

    localparam DATA_W      = 8;
    localparam P           = 16;
    localparam ACC_W       = 32;
    localparam MAX_BATCH   = 2;
    localparam BATCH_IDX_W = 1;
    localparam OUT_W       = 8;
    localparam OUT_IDX_W   = 2;

    reg i_clk;
    reg i_rstn;

    reg                         i_weight_valid;
    reg [P*DATA_W-1:0]          i_weight;
    reg                         i_act_valid;
    reg [BATCH_IDX_W-1:0]       i_batch_idx;
    reg                         i_first_tile;
    reg                         i_last_tile;
    reg [P*DATA_W-1:0]          i_activation;

    wire signed [ACC_W-1:0]     mac_result;
    wire [BATCH_IDX_W-1:0]      mac_result_batch_idx;
    wire                        mac_result_valid;
    wire signed [ACC_W-1:0]     mac_tile_sum;

    // 두 batch 결과가 나올 때까지 세트의 bias, shift를 유지한다. ReLU는 batch 0만
    reg [OUT_IDX_W-1:0]         current_set;
    reg signed [ACC_W-1:0]      quant_bias;
    reg [4:0]                   quant_shift;
    reg                         quant_relu_enable;
    wire [OUT_IDX_W-1:0]        quant_in_out_idx;

    wire                        quant_valid;
    wire [BATCH_IDX_W-1:0]      quant_batch_idx;
    wire [OUT_IDX_W-1:0]        quant_out_idx;
    wire signed [OUT_W-1:0]     quant_data;

    reg signed [ACC_W-1:0] exp_accum    [0:5];
    reg signed [ACC_W-1:0] exp_biased   [0:5];
    reg signed [ACC_W-1:0] exp_quant    [0:5];
    reg signed [ACC_W-1:0] exp_relu     [0:5];
    reg signed [ACC_W-1:0] exp_final    [0:5];
    reg                     exp_relu_en [0:5];

    reg signed [ACC_W-1:0] actual_relu;
    integer stage_seen;
    integer output_seen;
    integer errors;

    always #5 i_clk = ~i_clk;

    // 세트 번호 = 뉴런 번호. bias와 shift는 뉴런마다 다르다
    always @* begin
        case (current_set)
            2'd0: begin
                quant_bias  = -32'sd20;
                quant_shift = 5'd1;
            end
            2'd1: begin
                quant_bias  =  32'sd20;
                quant_shift = 5'd1;
            end
            default: begin
                quant_bias  =  32'sd0;
                quant_shift = 5'd0;
            end
        endcase

        quant_relu_enable = ~mac_result_batch_idx[0];
    end

    assign quant_in_out_idx = current_set;

    mac #(
        .DATA_W      (DATA_W),
        .P           (P),
        .ACC_W       (ACC_W),
        .MAX_BATCH   (MAX_BATCH),
        .BATCH_IDX_W (BATCH_IDX_W)
    ) u_mac (
        .i_clk              (i_clk),
        .i_rstn             (i_rstn),
        .i_weight_valid     (i_weight_valid),
        .i_weight           (i_weight),
        .i_act_valid        (i_act_valid),
        .i_batch_idx        (i_batch_idx),
        .i_first_tile       (i_first_tile),
        .i_last_tile        (i_last_tile),
        .i_activation       (i_activation),
        .o_result           (mac_result),
        .o_result_batch_idx (mac_result_batch_idx),
        .o_result_valid     (mac_result_valid),
        .o_tile_sum         (mac_tile_sum)
    );

    quant #(
        .ACC_W       (ACC_W),
        .OUT_W       (OUT_W),
        .SHIFT_W     (5),
        .BATCH_IDX_W (BATCH_IDX_W),
        .OUT_IDX_W   (OUT_IDX_W)
    ) u_quant (
        .i_clk         (i_clk),
        .i_rstn        (i_rstn),
        .i_valid       (mac_result_valid),
        .i_batch_idx   (mac_result_batch_idx),
        .i_out_idx     (quant_in_out_idx),
        .i_accum       (mac_result),
        .i_bias        (quant_bias),
        .i_shift       (quant_shift),
        .i_relu_enable (quant_relu_enable),
        .o_valid       (quant_valid),
        .o_batch_idx   (quant_batch_idx),
        .o_out_idx     (quant_out_idx),
        .o_data        (quant_data)
    );

    // tile 하나를 지정한 batch의 누산기에 넣는다
    task send_one_tile;
        input [BATCH_IDX_W-1:0] batch_id;
        input [P*DATA_W-1:0]    weight_tile;
        input [P*DATA_W-1:0]    activation_tile;
        input                   first_tile_flag;
        input                   last_tile_flag;
        begin
            @(negedge i_clk);
            i_weight_valid = 1'b1;
            i_weight       = weight_tile;
            i_act_valid    = 1'b1;
            i_batch_idx    = batch_id;
            i_first_tile   = first_tile_flag;
            i_last_tile    = last_tile_flag;
            i_activation   = activation_tile;
            @(posedge i_clk);
        end
    endtask

    // 세트 3의 tile 0 뒤 누산값 확인. 입력을 먼저 꺼서 MAC이 반복되지 않게 한다
    task check_set3_partial_sums;
        begin
            @(negedge i_clk);
            i_weight_valid = 1'b0;
            i_act_valid    = 1'b0;
            i_first_tile   = 1'b0;
            i_last_tile    = 1'b0;
            #1;
            $display("\n========== 세트 3 / tile 0 부분합 검사 ==========");
            $display("accum_bank[0] 예상/실제: 16 / %0d", $signed(u_mac.accum_bank[0]));
            $display("accum_bank[1] 예상/실제: -16 / %0d", $signed(u_mac.accum_bank[1]));
            if ($signed(u_mac.accum_bank[0]) !== 32'sd16) begin
                $display("ERROR: batch 0 partial sum mismatch.");
                errors = errors + 1;
            end
            if ($signed(u_mac.accum_bank[1]) !== -32'sd16) begin
                $display("ERROR: batch 1 partial sum mismatch.");
                errors = errors + 1;
            end
        end
    endtask

    task idle_inputs;
        begin
            @(negedge i_clk);
            i_weight_valid = 1'b0;
            i_weight       = 'd0;
            i_act_valid    = 1'b0;
            i_batch_idx    = 'd0;
            i_first_tile   = 1'b0;
            i_last_tile    = 1'b0;
            i_activation   = 'd0;
        end
    endtask

    // mac 결과가 유효한 사이클의 negedge에서 quant 내부 값도 함께 확인
    always @(negedge i_clk) begin
        #1;
        if (mac_result_valid) begin
            if (exp_relu_en[stage_seen] && ($signed(u_quant.shifted_acc) < 0))
                actual_relu = 'sd0;
            else
                actual_relu = $signed(u_quant.shifted_acc);

            $display("\n========== 세트 %0d / 배치 %0d ==========" ,
                     (stage_seen / 2) + 1, (stage_seen % 2) + 1);
            $display("예상 누적합 값             : %0d", exp_accum[stage_seen]);
            $display("실제 누적합 값             : %0d", $signed(mac_result));
            $display("바이어스 합 이후 값        : %0d", $signed(u_quant.biased_acc));
            $display("양자화 이후 값             : %0d", $signed(u_quant.shifted_acc));
            if (exp_relu_en[stage_seen])
                $display("ReLU 이후 값               : %0d (사용)", actual_relu);
            else
                $display("ReLU 이후 값               : %0d (미사용)", actual_relu);
            $display("포화 처리 후 최종 INT8 값 : %0d", $signed(u_quant.saturated_acc));

            if ($signed(mac_result) !== exp_accum[stage_seen]) begin
                $display("ERROR: MAC result mismatch.");
                errors = errors + 1;
            end
            if (mac_result_batch_idx !== (stage_seen % 2)) begin
                $display("ERROR: MAC batch-index mismatch.");
                errors = errors + 1;
            end
            if ($signed(u_quant.biased_acc) !== exp_biased[stage_seen]) begin
                $display("ERROR: bias addition mismatch.");
                errors = errors + 1;
            end
            if ($signed(u_quant.shifted_acc) !== exp_quant[stage_seen]) begin
                $display("ERROR: requantization mismatch.");
                errors = errors + 1;
            end
            if (actual_relu !== exp_relu[stage_seen]) begin
                $display("ERROR: ReLU mismatch.");
                errors = errors + 1;
            end
            if ($signed(u_quant.saturated_acc) !== exp_final[stage_seen]) begin
                $display("ERROR: saturation mismatch.");
                errors = errors + 1;
            end

            stage_seen = stage_seen + 1;
        end
    end

    // activation 버퍼로 나가는 값 확인
    always @(posedge i_clk) begin
        #1;
        if (quant_valid) begin
            $display("버퍼 기록: out_idx=%0d, batch_idx=%0d, data=%0d",
                     quant_out_idx, quant_batch_idx, $signed(quant_data));
            if ($signed(quant_data) !== exp_final[output_seen]) begin
                $display("ERROR: registered quant output mismatch.");
                errors = errors + 1;
            end
            if (quant_batch_idx !== (output_seen % 2)) begin
                $display("ERROR: quant batch-index mismatch.");
                errors = errors + 1;
            end
            if (quant_out_idx !== (output_seen / 2)) begin
                $display("ERROR: quant output-index mismatch.");
                errors = errors + 1;
            end
            output_seen = output_seen + 1;
        end
    end

    initial begin
        // 기대값. 세트 1 batch 0, 1 -> 세트 2 batch 0, 1 -> 세트 3 batch 0, 1
        exp_accum[0]    = -32'sd16;
        exp_biased[0]   = -32'sd36;
        exp_quant[0]    = -32'sd18;
        exp_relu[0]     =  32'sd0;
        exp_final[0]    =  32'sd0;
        exp_relu_en[0]  = 1'b1;

        exp_accum[1]    = -32'sd320;
        exp_biased[1]   = -32'sd340;
        exp_quant[1]    = -32'sd170;
        exp_relu[1]     = -32'sd170;
        exp_final[1]    = -32'sd128;
        exp_relu_en[1]  = 1'b0;

        exp_accum[2]    =  32'sd320;
        exp_biased[2]   =  32'sd340;
        exp_quant[2]    =  32'sd170;
        exp_relu[2]     =  32'sd170;
        exp_final[2]    =  32'sd127;
        exp_relu_en[2]  = 1'b1;

        exp_accum[3]    =  32'sd480;
        exp_biased[3]   =  32'sd500;
        exp_quant[3]    =  32'sd250;
        exp_relu[3]     =  32'sd250;
        exp_final[3]    =  32'sd127;
        exp_relu_en[3]  = 1'b0;

        exp_accum[4]    =  32'sd80;
        exp_biased[4]   =  32'sd80;
        exp_quant[4]    =  32'sd80;
        exp_relu[4]     =  32'sd80;
        exp_final[4]    =  32'sd80;
        exp_relu_en[4]  = 1'b1;

        exp_accum[5]    = -32'sd80;
        exp_biased[5]   = -32'sd80;
        exp_quant[5]    = -32'sd80;
        exp_relu[5]     = -32'sd80;
        exp_final[5]    = -32'sd80;
        exp_relu_en[5]  = 1'b0;

        i_clk           = 1'b0;
        i_rstn          = 1'b0;
        i_weight_valid  = 1'b0;
        i_weight        = 'd0;
        i_act_valid     = 1'b0;
        i_batch_idx     = 'd0;
        i_first_tile    = 1'b0;
        i_last_tile     = 1'b0;
        i_activation    = 'd0;
        current_set     = 2'd0;
        stage_seen      = 0;
        output_seen     = 0;
        errors          = 0;

        repeat (2) @(posedge i_clk);
        @(negedge i_clk);
        i_rstn = 1'b1;

        // 세트 1: 같은 가중치를 두 batch에 쓴다
        current_set = 2'd0;
        send_one_tile(1'b0, {P{8'sd1}}, {P{8'hFF}},  1'b1, 1'b1);
        send_one_tile(1'b1, {P{8'sd1}}, {P{8'hEC}}, 1'b1, 1'b1);
        idle_inputs;
        repeat (3) @(posedge i_clk);

        // 세트 2
        current_set = 2'd1;
        send_one_tile(1'b0, {P{8'hFF}}, {P{8'hEC}}, 1'b1, 1'b1);
        send_one_tile(1'b1, {P{8'hFF}}, {P{8'hE2}}, 1'b1, 1'b1);
        idle_inputs;
        repeat (4) @(posedge i_clk);

        // 세트 3: tile 0이 누산기를 초기화하고 tile 1이 더한 뒤 결과를 낸다
        current_set = 2'd2;
        send_one_tile(1'b0, {P{8'sd1}}, {P{8'sd1}},   1'b1, 1'b0);
        send_one_tile(1'b1, {P{8'sd1}}, {P{8'hFF}},  1'b1, 1'b0);
        check_set3_partial_sums;
        send_one_tile(1'b0, {P{8'sd2}}, {P{8'sd2}},   1'b0, 1'b1);
        send_one_tile(1'b1, {P{8'sd2}}, {P{8'hFE}},  1'b0, 1'b1);
        idle_inputs;
        repeat (4) @(posedge i_clk);

        if ((stage_seen == 6) && (output_seen == 6) && (errors == 0))
            $display("\nPASS: all MAC, batch, bias, requantization, ReLU, and saturation checks passed.");
        else begin
            $display("\nFAIL: stage_seen=%0d, output_seen=%0d, errors=%0d",
                     stage_seen, output_seen, errors);
        end

        $finish;
    end

endmodule
