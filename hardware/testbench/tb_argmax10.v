`timescale 1ns / 1ps

// tb_argmax10 - argmax10 시험
// 엔진이 결과를 내는 순서대로 넣는다: class 0의 batch 0, 1 -> class 1의 batch 0, 1 -> ...
// 기대값: batch 0 = class 7 (63), batch 1 = class 3 (77)
module tb_argmax10;

    localparam LOGIT_W      = 8;
    localparam MAX_BATCH    = 2;
    localparam BATCH_IDX_W  = 1;
    localparam LAYER_W      = 2;
    localparam OUT_IDX_W    = 4;
    localparam NUM_CLASSES  = 10;
    localparam CLASS_IDX_W  = 4;
    localparam LAST_LAYER_ID = 2;

    reg                         i_clk;
    reg                         i_rstn;
    reg                         i_valid;
    reg [LAYER_W-1:0]           i_layer_id;
    reg [BATCH_IDX_W-1:0]       i_batch_idx;
    reg [OUT_IDX_W-1:0]         i_out_idx;
    reg signed [LOGIT_W-1:0]    i_logit;

    wire                        o_valid;
    wire [BATCH_IDX_W-1:0]      o_batch_idx;
    wire [CLASS_IDX_W-1:0]      o_class_idx;
    wire signed [LOGIT_W-1:0]   o_max_logit;

    integer error_count;
    integer result_count;
    integer class_idx;

    argmax10 #(
        .LOGIT_W       (LOGIT_W),
        .MAX_BATCH     (MAX_BATCH),
        .BATCH_IDX_W   (BATCH_IDX_W),
        .LAYER_W       (LAYER_W),
        .OUT_IDX_W     (OUT_IDX_W),
        .NUM_CLASSES   (NUM_CLASSES),
        .CLASS_IDX_W   (CLASS_IDX_W),
        .LAST_LAYER_ID (LAST_LAYER_ID)
    ) dut (
        .i_clk         (i_clk),
        .i_rstn        (i_rstn),
        .i_valid       (i_valid),
        .i_layer_id    (i_layer_id),
        .i_batch_idx   (i_batch_idx),
        .i_out_idx     (i_out_idx),
        .i_logit       (i_logit),
        .o_valid       (o_valid),
        .o_batch_idx   (o_batch_idx),
        .o_class_idx   (o_class_idx),
        .o_max_logit   (o_max_logit)
    );

    initial begin
        i_clk = 1'b0;
        forever #5 i_clk = ~i_clk;
    end

    // 최댓값은 class 7
    function signed [LOGIT_W-1:0] logit_batch0;
        input integer cls;
        begin
            case (cls)
                0: logit_batch0 = -12;
                1: logit_batch0 =   6;
                2: logit_batch0 =  31;
                3: logit_batch0 =  -4;
                4: logit_batch0 =  22;
                5: logit_batch0 =  15;
                6: logit_batch0 =  44;
                7: logit_batch0 =  63;
                8: logit_batch0 =  12;
                9: logit_batch0 =  20;
                default: logit_batch0 = 0;
            endcase
        end
    endfunction

    // class 3과 8이 77로 같다. 앞선 class 3을 골라야 한다
    function signed [LOGIT_W-1:0] logit_batch1;
        input integer cls;
        begin
            case (cls)
                0: logit_batch1 =  -8;
                1: logit_batch1 =  42;
                2: logit_batch1 =   0;
                3: logit_batch1 =  77;
                4: logit_batch1 =  12;
                5: logit_batch1 = -31;
                6: logit_batch1 =  60;
                7: logit_batch1 =  -1;
                8: logit_batch1 =  77;
                9: logit_batch1 =  18;
                default: logit_batch1 = 0;
            endcase
        end
    endfunction

    // 결과 하나를 한 사이클 동안 valid로 넣는다
    task send_logit;
        input [LAYER_W-1:0]        layer_id;
        input [BATCH_IDX_W-1:0]    batch_id;
        input [OUT_IDX_W-1:0]      out_idx;
        input signed [LOGIT_W-1:0] logit;
        begin
            @(negedge i_clk);
            i_valid     = 1'b1;
            i_layer_id  = layer_id;
            i_batch_idx = batch_id;
            i_out_idx   = out_idx;
            i_logit     = logit;

            @(negedge i_clk);
            i_valid = 1'b0;
        end
    endtask

    // o_valid가 뜬 다음 상승 에지에서 확인
    always @(posedge i_clk) begin
        if (i_rstn && o_valid) begin
            result_count = result_count + 1;

            case (o_batch_idx)
                0: begin
                    if ((o_class_idx !== 4'd7) || (o_max_logit !== 8'sd63)) begin
                        $display("[TB][FAIL] batch 0: expected class=7 logit=63, got class=%0d logit=%0d",
                                 o_class_idx, o_max_logit);
                        error_count = error_count + 1;
                    end else begin
                        $display("[TB][CLASS] batch 0: class=7, max_logit=63");
                    end
                end

                1: begin
                    if ((o_class_idx !== 4'd3) || (o_max_logit !== 8'sd77)) begin
                        $display("[TB][FAIL] batch 1: expected class=3 logit=77, got class=%0d logit=%0d",
                                 o_class_idx, o_max_logit);
                        error_count = error_count + 1;
                    end else begin
                        $display("[TB][CLASS] batch 1: class=3, max_logit=77 (tie with class 8 retained class 3)");
                    end
                end

                default: begin
                    $display("[TB][FAIL] unexpected batch index %0d", o_batch_idx);
                    error_count = error_count + 1;
                end
            endcase
        end
    end

    initial begin
        i_rstn      = 1'b0;
        i_valid     = 1'b0;
        i_layer_id  = 'd0;
        i_batch_idx = 'd0;
        i_out_idx   = 'd0;
        i_logit     = 'sd0;
        error_count = 0;
        result_count = 0;

        repeat (3) @(posedge i_clk);
        i_rstn = 1'b1;

        // 마지막 레이어가 아닌 결과는 무시해야 한다
        send_logit(2'd1, 1'd0, 4'd9, 8'sd127);

        // 마지막 레이어 출력. class마다 batch 0, 1 순서
        for (class_idx = 0; class_idx < NUM_CLASSES; class_idx = class_idx + 1) begin
            send_logit(LAST_LAYER_ID, 1'd0, class_idx[OUT_IDX_W-1:0],
                       logit_batch0(class_idx));
            send_logit(LAST_LAYER_ID, 1'd1, class_idx[OUT_IDX_W-1:0],
                       logit_batch1(class_idx));
        end

        // 마지막 결과가 나올 때까지 대기
        repeat (4) @(posedge i_clk);

        if ((error_count == 0) && (result_count == 2))
            $display("[TB][PASS] argmax10 test passed: both batch classifications are correct.");
        else begin
            $display("[TB][FAIL] error_count=%0d result_count=%0d (expected 2 results)",
                     error_count, result_count);
        end

        $finish;
    end

endmodule
