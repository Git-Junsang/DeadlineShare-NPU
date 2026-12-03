`timescale 1ns / 1ps

// tb_fc_engine_stream - fc_engine_stream 통합 시험
// 레이어 2개 x 2행 x tile 3개를 B=2로 돌린 뒤 B=1로 한 번 더 돌린다
// 버퍼 모델은 요청 다음 사이클에 응답한다
module tb_fc_engine_stream;

    localparam DATA_W      = 8;
    localparam P           = 4;
    localparam ACC_W       = 32;
    localparam OUT_W       = 8;
    localparam MAX_BATCH   = 2;
    localparam BATCH_IDX_W = 1;
    localparam BATCH_CNT_W = 2;
    localparam LAYER_W     = 2;
    localparam OUT_IDX_W   = 2;
    localparam OUT_CNT_W   = 2;
    localparam TILE_IDX_W  = 2;
    localparam LANE_CNT_W  = 3;
    localparam SHIFT_W     = 6;

    // 명령
    reg                         i_clk;
    reg                         i_rstn;
    reg                         i_start;
    reg [LAYER_W-1:0]           i_layer_id;
    reg [OUT_CNT_W-1:0]         i_n_out;
    reg [TILE_IDX_W-1:0]        i_num_tiles;
    reg [LANE_CNT_W-1:0]        i_last_valid_lanes;
    reg [BATCH_CNT_W-1:0]       i_batch_count;
    reg                         i_relu_enable;

    // 가중치 버퍼 2개. 버퍼 0 = 뉴런 0, 버퍼 1 = 뉴런 1
    reg                         i_wbuf0_row_ready;
    reg [LAYER_W-1:0]           i_wbuf0_layer_id;
    reg [OUT_IDX_W-1:0]         i_wbuf0_out_idx;
    reg signed [ACC_W-1:0]      i_wbuf0_bias;
    reg [SHIFT_W-1:0]           i_wbuf0_shift;
    reg                         i_wbuf0_tile_valid;
    reg [LAYER_W-1:0]           i_wbuf0_tile_layer_id;
    reg [OUT_IDX_W-1:0]         i_wbuf0_tile_out_idx;
    reg [TILE_IDX_W-1:0]        i_wbuf0_tile_idx;
    reg [P*DATA_W-1:0]          i_wbuf0_tile_data;
    reg [P-1:0]                 i_wbuf0_lane_valid;

    reg                         i_wbuf1_row_ready;
    reg [LAYER_W-1:0]           i_wbuf1_layer_id;
    reg [OUT_IDX_W-1:0]         i_wbuf1_out_idx;
    reg signed [ACC_W-1:0]      i_wbuf1_bias;
    reg [SHIFT_W-1:0]           i_wbuf1_shift;
    reg                         i_wbuf1_tile_valid;
    reg [LAYER_W-1:0]           i_wbuf1_tile_layer_id;
    reg [OUT_IDX_W-1:0]         i_wbuf1_tile_out_idx;
    reg [TILE_IDX_W-1:0]        i_wbuf1_tile_idx;
    reg [P*DATA_W-1:0]          i_wbuf1_tile_data;
    reg [P-1:0]                 i_wbuf1_lane_valid;

    // activation 버퍼 응답
    reg                         i_act_tile_valid;
    reg [LAYER_W-1:0]           i_act_layer_id;
    reg [BATCH_IDX_W-1:0]       i_act_batch_idx;
    reg [TILE_IDX_W-1:0]        i_act_tile_idx;
    reg [P*DATA_W-1:0]          i_act_tile_data;
    reg [P-1:0]                 i_act_lane_valid;

    // DUT 출력
    wire [1:0]                  o_wbuf_use;
    wire [1:0]                  o_wbuf_release;
    wire                        o_row_done;
    wire                        o_wbuf_tile_advance;
    wire                        o_wbuf_tile_target_buf;
    wire [TILE_IDX_W-1:0]       o_wbuf_tile_idx;
    wire                        o_wbuf_tile_hold;
    wire                        o_act_tile_advance;
    wire [LAYER_W-1:0]          o_act_req_layer_id;
    wire [BATCH_IDX_W-1:0]      o_act_req_batch_idx;
    wire [TILE_IDX_W-1:0]       o_act_req_tile_idx;
    wire                        o_result_valid;
    wire [LAYER_W-1:0]          o_result_layer_id;
    wire [LAYER_W-1:0]          o_result_dst_act_buf_id;
    wire [BATCH_IDX_W-1:0]      o_result_batch_idx;
    wire [OUT_IDX_W-1:0]        o_result_out_idx;
    wire signed [OUT_W-1:0]     o_result_data;
    wire                        o_class_valid;
    wire [BATCH_IDX_W-1:0]      o_class_batch_idx;
    wire [3:0]                  o_class_idx;
    wire signed [OUT_W-1:0]     o_class_max_logit;
    wire                        o_busy;
    wire                        o_done;
    wire [3:0]                  o_state;
    wire [LAYER_W-1:0]          o_compute_layer_id;
    wire [OUT_IDX_W-1:0]        o_compute_out_idx;
    wire [TILE_IDX_W-1:0]       o_compute_tile_idx;
    wire [BATCH_IDX_W-1:0]      o_compute_batch_idx;
    wire                        o_first_tile;
    wire                        o_middle_tile;
    wire                        o_last_tile;
    wire                        o_mac_fire;
    wire signed [ACC_W-1:0]     o_mac_tile_sum;

    fc_engine_stream #(
        .DATA_W      (DATA_W),
        .P           (P),
        .ACC_W       (ACC_W),
        .OUT_W       (OUT_W),
        .MAX_BATCH   (MAX_BATCH),
        .BATCH_IDX_W (BATCH_IDX_W),
        .BATCH_CNT_W (BATCH_CNT_W),
        .LAYER_W     (LAYER_W),
        .OUT_IDX_W   (OUT_IDX_W),
        .OUT_CNT_W   (OUT_CNT_W),
        .TILE_IDX_W  (TILE_IDX_W),
        .LANE_CNT_W  (LANE_CNT_W),
        .SHIFT_W     (SHIFT_W),
        .TILE_SUM_DEBUG (1)
    ) dut (
        .i_clk                 (i_clk),
        .i_rstn                (i_rstn),
        .i_start               (i_start),
        .i_layer_id            (i_layer_id),
        .i_n_out               (i_n_out),
        .i_num_tiles           (i_num_tiles),
        .i_last_valid_lanes    (i_last_valid_lanes),
        .i_batch_count         (i_batch_count),
        .i_relu_enable         (i_relu_enable),
        .i_wbuf0_row_ready     (i_wbuf0_row_ready),
        .i_wbuf0_layer_id      (i_wbuf0_layer_id),
        .i_wbuf0_out_idx       (i_wbuf0_out_idx),
        .i_wbuf0_bias          (i_wbuf0_bias),
        .i_wbuf0_shift         (i_wbuf0_shift),
        .i_wbuf1_row_ready     (i_wbuf1_row_ready),
        .i_wbuf1_layer_id      (i_wbuf1_layer_id),
        .i_wbuf1_out_idx       (i_wbuf1_out_idx),
        .i_wbuf1_bias          (i_wbuf1_bias),
        .i_wbuf1_shift         (i_wbuf1_shift),
        .i_wbuf0_tile_valid    (i_wbuf0_tile_valid),
        .i_wbuf0_tile_layer_id (i_wbuf0_tile_layer_id),
        .i_wbuf0_tile_out_idx  (i_wbuf0_tile_out_idx),
        .i_wbuf0_tile_idx      (i_wbuf0_tile_idx),
        .i_wbuf0_tile_data     (i_wbuf0_tile_data),
        .i_wbuf0_lane_valid    (i_wbuf0_lane_valid),
        .i_wbuf1_tile_valid    (i_wbuf1_tile_valid),
        .i_wbuf1_tile_layer_id (i_wbuf1_tile_layer_id),
        .i_wbuf1_tile_out_idx  (i_wbuf1_tile_out_idx),
        .i_wbuf1_tile_idx      (i_wbuf1_tile_idx),
        .i_wbuf1_tile_data     (i_wbuf1_tile_data),
        .i_wbuf1_lane_valid    (i_wbuf1_lane_valid),
        .i_act_tile_valid      (i_act_tile_valid),
        .i_act_layer_id        (i_act_layer_id),
        .i_act_batch_idx       (i_act_batch_idx),
        .i_act_tile_idx        (i_act_tile_idx),
        .i_act_tile_data       (i_act_tile_data),
        .i_act_lane_valid      (i_act_lane_valid),
        .o_wbuf_use            (o_wbuf_use),
        .o_wbuf_release        (o_wbuf_release),
        .o_row_done            (o_row_done),
        .o_wbuf_tile_advance   (o_wbuf_tile_advance),
        .o_wbuf_tile_target_buf (o_wbuf_tile_target_buf),
        .o_wbuf_tile_idx       (o_wbuf_tile_idx),
        .o_wbuf_tile_hold      (o_wbuf_tile_hold),
        .o_act_tile_advance    (o_act_tile_advance),
        .o_act_req_layer_id    (o_act_req_layer_id),
        .o_act_req_batch_idx   (o_act_req_batch_idx),
        .o_act_req_tile_idx    (o_act_req_tile_idx),
        .o_result_valid        (o_result_valid),
        .o_result_layer_id     (o_result_layer_id),
        .o_result_dst_act_buf_id (o_result_dst_act_buf_id),
        .o_result_batch_idx    (o_result_batch_idx),
        .o_result_out_idx      (o_result_out_idx),
        .o_result_data         (o_result_data),
        .o_class_valid         (o_class_valid),
        .o_class_batch_idx     (o_class_batch_idx),
        .o_class_idx           (o_class_idx),
        .o_class_max_logit     (o_class_max_logit),
        .o_busy                (o_busy),
        .o_done                (o_done),
        .o_state               (o_state),
        .o_compute_layer_id    (o_compute_layer_id),
        .o_compute_out_idx     (o_compute_out_idx),
        .o_compute_tile_idx    (o_compute_tile_idx),
        .o_compute_batch_idx   (o_compute_batch_idx),
        .o_first_tile          (o_first_tile),
        .o_middle_tile         (o_middle_tile),
        .o_last_tile           (o_last_tile),
        .o_mac_fire            (o_mac_fire),
        .o_mac_tile_sum        (o_mac_tile_sum)
    );

    always #5 i_clk = ~i_clk;

    // 기대값
    function integer wval;
        input integer l, r, t;
        begin
            if (l == 0)
                if (r == 0) wval = t == 0 ? 1 : (t == 1 ? 2 : 3);
                else        wval = t == 0 ? -1 : (t == 1 ? 1 : -2);
            else
                if (r == 0) wval = t == 0 ? -3 : (t == 1 ? 2 : 4);
                else        wval = t == 0 ? 2 : (t == 1 ? -2 : -3);
        end
    endfunction
    function integer aval;
        input integer l, b;
        begin
            aval = l == 0 ? (b == 0 ? -2 : 3) : (b == 0 ? 4 : 2);
        end
    endfunction
    function integer gold_acc;
        input integer l, r, b;
        begin
            gold_acc = (4*wval(l,r,0) + 4*wval(l,r,1) +
                        2*wval(l,r,2)) * aval(l,b);
        end
    endfunction
    function integer gold_out;
        input integer l, r, b;
        integer q, bias;
        begin
            bias = l == 0 ? (r == 0 ? -20 : 8) : (r == 0 ? -6 : 3);
            q = (gold_acc(l,r,b) + bias) >>> 1;
            gold_out = (l == 0 && q < 0) ? 0 : q;
        end
    endfunction

    // 요청 다음 사이클에 응답. 연속 요청에는 tile이 바뀌어도 연속으로 응답한다
    integer k;
    always @(posedge i_clk) begin
        if (!i_rstn) begin
            i_wbuf0_tile_valid <= 0;
            i_wbuf1_tile_valid <= 0;
            i_act_tile_valid <= 0;
        end else begin
            i_act_tile_valid <= 0;
            if (o_wbuf_release[0]) begin
                i_wbuf0_row_ready <= 0;
                i_wbuf0_tile_valid <= 0;
            end
            if (o_wbuf_release[1]) begin
                i_wbuf1_row_ready <= 0;
                i_wbuf1_tile_valid <= 0;
            end
            if (o_wbuf_tile_advance) begin
                if (!o_wbuf_tile_target_buf && o_wbuf_use[0]) begin
                    i_wbuf0_tile_valid <= 1;
                    i_wbuf0_tile_layer_id <= i_wbuf0_layer_id;
                    i_wbuf0_tile_out_idx <= i_wbuf0_out_idx;
                    i_wbuf0_tile_idx <= o_wbuf_tile_idx;
                    for (k=0;k<P;k=k+1) begin
                        i_wbuf0_tile_data[k*DATA_W +: DATA_W] <=
                            o_wbuf_tile_idx == 2 && k >= 2 ? 8'sd17 :
                            wval(i_wbuf0_layer_id,i_wbuf0_out_idx,o_wbuf_tile_idx);
                        i_wbuf0_lane_valid[k] <= !(o_wbuf_tile_idx == 2 && k >= 2);
                    end
                end else if (o_wbuf_tile_target_buf && o_wbuf_use[1]) begin
                    i_wbuf1_tile_valid <= 1;
                    i_wbuf1_tile_layer_id <= i_wbuf1_layer_id;
                    i_wbuf1_tile_out_idx <= i_wbuf1_out_idx;
                    i_wbuf1_tile_idx <= o_wbuf_tile_idx;
                    for (k=0;k<P;k=k+1) begin
                        i_wbuf1_tile_data[k*DATA_W +: DATA_W] <=
                            o_wbuf_tile_idx == 2 && k >= 2 ? 8'sd19 :
                            wval(i_wbuf1_layer_id,i_wbuf1_out_idx,o_wbuf_tile_idx);
                        i_wbuf1_lane_valid[k] <= !(o_wbuf_tile_idx == 2 && k >= 2);
                    end
                end else begin
                    $display("[STREAM][ERROR] weight request without a buffer");
                    $stop;
                end
            end
            if (o_act_tile_advance) begin
                i_act_tile_valid <= 1;
                i_act_layer_id <= o_act_req_layer_id;
                i_act_batch_idx <= o_act_req_batch_idx;
                i_act_tile_idx <= o_act_req_tile_idx;
                for (k=0;k<P;k=k+1) begin
                    i_act_tile_data[k*DATA_W +: DATA_W] <=
                        o_act_req_tile_idx == 2 && k >= 2 ? 8'sd23 :
                        aval(o_act_req_layer_id,o_act_req_batch_idx);
                    i_act_lane_valid[k] <= !(o_act_req_tile_idx == 2 && k >= 2);
                end
            end
        end
    end

    integer errors, request_count, fire_count, accum_count, result_count;
    integer row_count, done_count, req_in_row, fire_in_row, command_batch;
    integer expected_results, tile_expected;
    integer requests_left, fires_left;
    integer command_layer, results_this_cmd, accums_this_cmd, fires_this_cmd;
    reg request_burst_started, fire_burst_started;
    always @(posedge i_clk) begin
        if (i_rstn) begin
            if (o_class_valid) begin
                $display("[STREAM][ERROR] nonfinal layer produced a class result");
                errors = errors + 1;
            end
            if (o_act_tile_advance) begin
                if (requests_left == 0) begin
                    $display("[STREAM][ERROR] extra activation request");
                    errors = errors + 1;
                end else requests_left = requests_left - 1;
                request_burst_started = 1'b1;
                if (o_act_req_batch_idx !== (req_in_row % command_batch) ||
                    o_act_req_tile_idx !== (req_in_row / command_batch) ||
                    o_wbuf_tile_advance !== (o_act_req_batch_idx == 0)) begin
                    $display("[STREAM][ERROR] wrong batch/tile request sequence");
                    errors = errors + 1;
                end
                request_count = request_count + 1;
                req_in_row = req_in_row + 1;
                if (req_in_row == command_batch*3) req_in_row = 0;
            end else if (req_in_row != 0) begin
                $display("[STREAM][ERROR] request bubble within a ready row");
                errors = errors + 1;
            end else if (request_burst_started && requests_left != 0) begin
                $display("[STREAM][ERROR] request bubble during prefetched row handoff");
                errors = errors + 1;
            end
            if (o_mac_fire) begin
                if (fires_left == 0) begin
                    $display("[STREAM][ERROR] extra MAC fire");
                    errors = errors + 1;
                end else fires_left = fires_left - 1;
                fire_burst_started = 1'b1;
                tile_expected = (o_compute_tile_idx == 2 ? 2 : 4) *
                                wval(o_compute_layer_id,o_compute_out_idx,o_compute_tile_idx) *
                                aval(o_compute_layer_id,o_compute_batch_idx);
                if ($signed(o_mac_tile_sum) !== tile_expected ||
                    o_compute_layer_id !== command_layer ||
                    o_compute_out_idx !== (fires_this_cmd / (command_batch*3)) ||
                    o_compute_batch_idx !== (fire_in_row % command_batch) ||
                    o_compute_tile_idx !== (fire_in_row / command_batch) ||
                    o_first_tile !== (o_compute_tile_idx == 0) ||
                    o_last_tile !== (o_compute_tile_idx == 2)) begin
                    $display("[STREAM][ERROR] MAC L%0d O%0d T%0d B%0d sum expected=%0d actual=%0d",
                        o_compute_layer_id,o_compute_out_idx,o_compute_tile_idx,
                        o_compute_batch_idx,tile_expected,$signed(o_mac_tile_sum));
                    errors = errors + 1;
                end
                fire_count = fire_count + 1;
                fires_this_cmd = fires_this_cmd + 1;
                fire_in_row = fire_in_row + 1;
                if (fire_in_row == command_batch*3) fire_in_row = 0;
            end else if (fire_in_row != 0) begin
                $display("[STREAM][ERROR] MAC bubble within a ready row");
                errors = errors + 1;
            end else if (fire_burst_started && fires_left != 0) begin
                $display("[STREAM][ERROR] MAC bubble during prefetched row handoff");
                errors = errors + 1;
            end
            if (dut.mac_result_valid) begin
                if ($signed(dut.mac_result) !==
                    gold_acc(dut.meta_layer[3],dut.meta_out[3],dut.mac_result_batch) ||
                    dut.meta_layer[3] !== command_layer ||
                    dut.meta_out[3] !== (accums_this_cmd / command_batch) ||
                    dut.mac_result_batch !== (accums_this_cmd % command_batch)) begin
                    $display("[STREAM][ERROR] accumulator bank result");
                    errors = errors + 1;
                end
                accum_count = accum_count + 1;
                accums_this_cmd = accums_this_cmd + 1;
            end
            if (o_result_valid) begin
                $display("[STREAM][RESULT] L%0d O%0d B%0d expected=%0d actual=%0d",
                    o_result_layer_id,o_result_out_idx,o_result_batch_idx,
                    gold_out(o_result_layer_id,o_result_out_idx,o_result_batch_idx),
                    $signed(o_result_data));
                if ($signed(o_result_data) !==
                        gold_out(o_result_layer_id,o_result_out_idx,o_result_batch_idx) ||
                    o_result_layer_id !== command_layer ||
                    o_result_out_idx !== (results_this_cmd / command_batch) ||
                    o_result_batch_idx !== (results_this_cmd % command_batch) ||
                    o_result_dst_act_buf_id !== (o_result_layer_id + 1'b1)) begin
                    $display("[STREAM][ERROR] wrong quantized value or result tags");
                    errors = errors + 1;
                end
                result_count = result_count + 1;
                results_this_cmd = results_this_cmd + 1;
            end
            if (o_row_done) begin
                if (o_wbuf_release == 2'b00) begin
                    $display("[STREAM][ERROR] row release missing");
                    errors = errors + 1;
                end
                row_count = row_count + 1;
            end
            if (o_done) begin
                if (o_busy || result_count != expected_results) begin
                    $display("[STREAM][ERROR] done before all output writes");
                    errors = errors + 1;
                end
                done_count = done_count + 1;
            end
        end
    end

    task start_layer;
        input [LAYER_W-1:0] layer_i;
        input integer rows_i, batch_i;
        begin
            @(negedge i_clk);
            command_batch = batch_i;
            command_layer = layer_i;
            results_this_cmd = 0;
            accums_this_cmd = 0;
            fires_this_cmd = 0;
            requests_left = rows_i*3*batch_i;
            fires_left = requests_left;
            request_burst_started = 1'b0;
            fire_burst_started = 1'b0;
            i_wbuf0_row_ready = 1;
            i_wbuf0_layer_id = layer_i;
            i_wbuf0_out_idx = 0;
            i_wbuf0_bias = layer_i == 0 ? -32'sd20 : -32'sd6;
            i_wbuf0_shift = 1;
            i_wbuf1_row_ready = rows_i == 2;
            i_wbuf1_layer_id = layer_i;
            i_wbuf1_out_idx = 1;
            i_wbuf1_bias = layer_i == 0 ? 32'sd8 : 32'sd3;
            i_wbuf1_shift = 1;
            i_start = 1;
            i_layer_id = layer_i;
            i_n_out = rows_i;
            i_num_tiles = 3;
            i_last_valid_lanes = 2;
            i_batch_count = batch_i;
            i_relu_enable = layer_i == 0;
            expected_results = expected_results + rows_i*batch_i;
            @(negedge i_clk) i_start = 0;
            wait (o_done === 1'b1);
            @(negedge i_clk);
        end
    endtask

    initial begin
        i_clk=0; i_rstn=0; i_start=0;
        i_layer_id=0; i_n_out=0; i_num_tiles=0;
        i_last_valid_lanes=0; i_batch_count=0; i_relu_enable=0;
        i_wbuf0_row_ready=0; i_wbuf1_row_ready=0;
        i_wbuf0_layer_id=0; i_wbuf1_layer_id=0;
        i_wbuf0_out_idx=0; i_wbuf1_out_idx=0;
        i_wbuf0_bias=0; i_wbuf1_bias=0;
        i_wbuf0_shift=0; i_wbuf1_shift=0;
        i_wbuf0_tile_valid=0; i_wbuf1_tile_valid=0;
        i_wbuf0_tile_layer_id=0; i_wbuf1_tile_layer_id=0;
        i_wbuf0_tile_out_idx=0; i_wbuf1_tile_out_idx=0;
        i_wbuf0_tile_idx=0; i_wbuf1_tile_idx=0;
        i_wbuf0_tile_data=0; i_wbuf1_tile_data=0;
        i_wbuf0_lane_valid=0; i_wbuf1_lane_valid=0;
        i_act_tile_valid=0; i_act_layer_id=0;
        i_act_batch_idx=0; i_act_tile_idx=0;
        i_act_tile_data=0; i_act_lane_valid=0;
        errors=0; request_count=0; fire_count=0; accum_count=0;
        result_count=0; row_count=0; done_count=0;
        req_in_row=0; fire_in_row=0; command_batch=2; expected_results=0;
        requests_left=0; fires_left=0;
        request_burst_started=0; fire_burst_started=0;
        command_layer=0; results_this_cmd=0; accums_this_cmd=0; fires_this_cmd=0;
        repeat (3) @(posedge i_clk);
        @(negedge i_clk) i_rstn=1;
        start_layer(0,2,2);
        start_layer(1,2,2);
        // B=1: 바로 앞 사이클에 갱신한 bank를 다시 읽는다
        start_layer(0,2,1);
        repeat (3) @(posedge i_clk);
        if (request_count != 30 || fire_count != 30 || accum_count != 10 ||
            result_count != 10 || row_count != 6 || done_count != 3) begin
            $display("[STREAM][ERROR] req=%0d fire=%0d acc=%0d result=%0d row=%0d done=%0d",
                request_count,fire_count,accum_count,result_count,row_count,done_count);
            errors = errors + 1;
        end
        if (errors == 0) $display("[TB][PASS] fc_engine_stream passed");
        else             $display("[TB][FAIL] fc_engine_stream: %0d errors",errors);
        $finish;
    end
    initial begin
        #50000;
        $display("[TB][TIMEOUT] fc_engine_stream did not finish");
        $finish;
    end
endmodule

