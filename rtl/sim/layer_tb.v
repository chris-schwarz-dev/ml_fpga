// layer_tb.v
//
// Testbench for layer_ctrl.v + neuron_pool.v (through layer_dut below) with its internal weight/bias BRAMs. Every neuron
// has its own weights and bias (layer_tb_weights.hex / layer_tb_biases.hex,
// mirrored in the w[]/b[] arrays below for the expected-value model), so
// a weight fed to the wrong neuron slot or one cycle early/late gives a
// wrong result instead of passing by accident.
//
// NUM_NEURONS=5, WAVE_SIZE=3 forces the uneven 3+2 wave split (final
// wave's slot 2 is padding and must not be latched anywhere).
//
// Two DUTs share the same x_in: layer_lin (HAS_ACTIVATION=0) and
// layer_relu (HAS_ACTIVATION=1). Identical timing, so x_in is driven from
// layer_lin's x_addr only.
//
// x_in source is modeled as a 1-cycle registered read (x_in <=
// x_mem[x_addr] on posedge) -- the contract layer.v's x_addr requires,
// same as a real image BRAM or a registered read of the previous layer's
// layer_out.
//
// Two images:
//   A: first inference after reset, started with a start_layer pulse
//      (neurons and layer come out of reset idle, done=1, and only run on
//      start_layer -- the sequencer never relies on an auto-start).
//   B: next inference without reset -- start_layer pulse only. Checks
//      that wave_counter/w_base/in_idx all restart correctly.
//
// Expected outputs: sum(x*w) + b, then sat_shift (>>> SHIFT_AMOUNT,
// saturate to int8), then relu for layer_relu. Neuron 2's bias saturates
// high on image A, neuron 4's saturates low.
//
// $readmemh resolves the .hex paths relative to where vvp is run, so run
// from rtl/sim:
//   iverilog -o layer_tb.vvp layer_tb.v ../src/layer_ctrl.v ../src/neuron_pool.v ../src/neuron.v ../src/sat_shift.v ../src/relu.v ../src/weight_bram.v
//   vvp layer_tb.vvp

// One layer_ctrl driving a neuron_pool sized for it. The pool applies ReLU
// to layers 1/2 and not to layer 3, so HAS_ACTIVATION picks the slot:
// 1 -> slot 1 (active_layer 0, ReLU), 0 -> slot 3 (active_layer 2, linear).
// The other two slots are tied off (never selected).
module layer_dut #(
    parameter DATA_WIDTH = 8, parameter ACC_WIDTH = 24, parameter SHIFT_AMOUNT = 12,
    parameter NUM_INPUTS = 196, parameter NUM_NEURONS = 64, parameter HAS_ACTIVATION = 1,
    parameter WAVE_SIZE = 48, parameter WEIGHT_FILE = "", parameter BIAS_FILE = ""
) (
    input wire rst, input wire start_layer, input wire clk,
    input wire [DATA_WIDTH-1:0] x_in,
    output wire [$clog2(NUM_INPUTS+1)-1:0] x_addr,
    output wire layer_done,
    output wire [NUM_NEURONS*DATA_WIDTH-1:0] layer_out
);
    localparam [1:0] SLOT = (HAS_ACTIVATION == 1) ? 2'd0 : 2'd2;
    wire pool_done, start_n;
    wire [WAVE_SIZE*DATA_WIDTH-1:0] pool_out, w_word;
    wire [WAVE_SIZE*ACC_WIDTH-1:0] b_word;
    wire [WAVE_SIZE*DATA_WIDTH-1:0] zw = 0;
    wire [WAVE_SIZE*ACC_WIDTH-1:0] zb = 0;

    layer_ctrl #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .NUM_INPUTS(NUM_INPUTS),
                 .NUM_NEURONS(NUM_NEURONS), .WAVE_SIZE(WAVE_SIZE), .POOL_LANES(WAVE_SIZE),
                 .WEIGHT_FILE(WEIGHT_FILE), .BIAS_FILE(BIAS_FILE)) ctrl (
        .rst(rst), .start_layer(start_layer), .clk(clk), .active(1'b1),
        .x_addr(x_addr), .pool_done(pool_done), .pool_out(pool_out),
        .w_word(w_word), .b_word(b_word), .start_n(start_n),
        .layer_done(layer_done), .layer_out(layer_out));

    neuron_pool #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .LANES(WAVE_SIZE),
                  .LANES1(WAVE_SIZE), .LANES2(WAVE_SIZE), .LANES3(WAVE_SIZE),
                  .NUM_INPUTS1(NUM_INPUTS), .NUM_INPUTS2(NUM_INPUTS), .NUM_INPUTS3(NUM_INPUTS),
                  .SHIFT1(SHIFT_AMOUNT), .SHIFT2(SHIFT_AMOUNT), .SHIFT3(SHIFT_AMOUNT)) pool (
        .clk(clk), .rst(rst), .active_layer(SLOT),
        .start_n(SLOT == 0 ? {2'b00, start_n} : {start_n, 2'b00}),
        .x_in1(x_in), .x_in2(x_in), .x_in3(x_in),
        .w_word1(SLOT == 0 ? w_word : zw), .w_word2(zw), .w_word3(SLOT == 2 ? w_word : zw),
        .b_word1(SLOT == 0 ? b_word : zb), .b_word2(zb), .b_word3(SLOT == 2 ? b_word : zb),
        .wave_done(pool_done), .stage_out(pool_out));
endmodule

module layer_tb;

    localparam DATA_WIDTH = 8;
    localparam ACC_WIDTH = 16;
    localparam SHIFT_AMOUNT = 2;
    localparam NUM_INPUTS = 4;
    localparam NUM_NEURONS = 5;
    localparam WAVE_SIZE = 3;

    reg clk;
    reg rst;
    reg start_layer;
    reg [DATA_WIDTH-1:0] x_in;

    wire [$clog2(NUM_INPUTS+1)-1:0] x_addr;
    wire layer_done;
    wire relu_done;
    wire [NUM_NEURONS*DATA_WIDTH-1:0] lin_out;
    wire [NUM_NEURONS*DATA_WIDTH-1:0] relu_out;

    // must match the .hex files
    reg signed [DATA_WIDTH-1:0] w [0:NUM_NEURONS*NUM_INPUTS-1];   // w[n*NUM_INPUTS + j]
    reg signed [ACC_WIDTH-1:0] b [0:NUM_NEURONS-1];

    reg signed [DATA_WIDTH-1:0] x_mem [0:NUM_INPUTS-1];

    integer n;
    integer fail_count;

    layer_dut #(
        .DATA_WIDTH(DATA_WIDTH),
        .ACC_WIDTH(ACC_WIDTH),
        .SHIFT_AMOUNT(SHIFT_AMOUNT),
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_NEURONS(NUM_NEURONS),
        .HAS_ACTIVATION(0),
        .WAVE_SIZE(WAVE_SIZE),
        .WEIGHT_FILE("layer_tb_weights.hex"),
        .BIAS_FILE("layer_tb_biases.hex")
    ) layer_lin (
        .rst(rst),
        .start_layer(start_layer),
        .clk(clk),
        .x_in(x_in),
        .x_addr(x_addr),
        .layer_done(layer_done),
        .layer_out(lin_out)
    );

    layer_dut #(
        .DATA_WIDTH(DATA_WIDTH),
        .ACC_WIDTH(ACC_WIDTH),
        .SHIFT_AMOUNT(SHIFT_AMOUNT),
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_NEURONS(NUM_NEURONS),
        .HAS_ACTIVATION(1),
        .WAVE_SIZE(WAVE_SIZE),
        .WEIGHT_FILE("layer_tb_weights.hex"),
        .BIAS_FILE("layer_tb_biases.hex")
    ) layer_relu (
        .rst(rst),
        .start_layer(start_layer),
        .clk(clk),
        .x_in(x_in),
        .x_addr(),
        .layer_done(relu_done),
        .layer_out(relu_out)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // 1-cycle registered-read x source (x_addr contract). x_addr is
    // out of range while idle -> x_in goes X, which the neurons ignore
    always @(posedge clk) x_in <= x_mem[x_addr];

    // safety net -- fails loudly instead of hanging forever if something
    // regresses and the design never asserts layer_done
    initial begin
        #400;
        $display("FAIL: timed out waiting for layer_done (wave_counter=%0d)", layer_lin.ctrl.wave_counter);
        $finish;
    end

    // reference model: dot product + bias, then sat_shift, then optional relu
    function signed [DATA_WIDTH-1:0] expected;
        input integer n;
        input integer use_relu;
        integer j;
        integer acc;
        begin
            acc = b[n];
            for (j = 0; j < NUM_INPUTS; j = j + 1)
                acc = acc + x_mem[j] * w[n*NUM_INPUTS + j];
            acc = acc >>> SHIFT_AMOUNT;
            if (acc > 127) acc = 127;
            if (acc < -128) acc = -128;
            if (use_relu == 1 && acc < 0) acc = 0;
            expected = acc;
        end
    endfunction

    task check_outputs;
        input [8*8-1:0] label;
        begin
            for (n = 0; n < NUM_NEURONS; n = n + 1) begin
                if (lin_out[n*DATA_WIDTH +: DATA_WIDTH] !== expected(n, 0)) begin
                    $display("FAIL: image %0s linear neuron %0d = %0d, expected %0d", label, n,
                             $signed(lin_out[n*DATA_WIDTH +: DATA_WIDTH]), expected(n, 0));
                    fail_count = fail_count + 1;
                end
                if (relu_out[n*DATA_WIDTH +: DATA_WIDTH] !== expected(n, 1)) begin
                    $display("FAIL: image %0s relu neuron %0d = %0d, expected %0d", label, n,
                             $signed(relu_out[n*DATA_WIDTH +: DATA_WIDTH]), expected(n, 1));
                    fail_count = fail_count + 1;
                end
            end
        end
    endtask

    // after reset the layer must sit idle until start_layer: no wave
    // advance, no address movement, no done
    reg idle_chk = 0;
    always @(negedge clk) begin
        if (idle_chk && (layer_done !== 0 || x_addr !== 0 || layer_lin.ctrl.wave_counter !== 0)) begin
            $display("FAIL: layer not idle after reset (done=%b x_addr=%0d wave=%0d)",
                     layer_done, x_addr, layer_lin.ctrl.wave_counter);
            fail_count = fail_count + 1;
        end
    end

    initial begin
        w[ 0] =  2; w[ 1] = -1; w[ 2] =  4; w[ 3] =  5;   // n0
        w[ 4] = -3; w[ 5] =  7; w[ 6] =  1; w[ 7] = -2;   // n1
        w[ 8] = 10; w[ 9] =  0; w[10] = -6; w[11] =  3;   // n2
        w[12] =  1; w[13] =  1; w[14] =  1; w[15] =  1;   // n3
        w[16] = -8; w[17] =  4; w[18] =  2; w[19] = -1;   // n4
        b[0] = 10; b[1] = -20; b[2] = 600; b[3] = 7; b[4] = -700;
        fail_count = 0;
        start_layer = 0;

        // --- image A: reset, then start_layer
        x_mem[0] = 10; x_mem[1] = 20; x_mem[2] = -5; x_mem[3] = 3;

        rst <= 1;
        @(posedge clk);
        rst <= 0;
        idle_chk = 1;
        repeat (4) @(posedge clk);      // idle after reset: must not run
        idle_chk = 0;
        start_layer <= 1;
        @(posedge clk);
        start_layer <= 0;

        wait (layer_done == 1);
        @(negedge clk);
        if (relu_done !== 1) begin
            $display("FAIL: relu instance not done together with linear instance");
            fail_count = fail_count + 1;
        end
        check_outputs("A");

        // --- image B: no reset, start_layer pulse only
        x_mem[0] = -7; x_mem[1] = 12; x_mem[2] = 30; x_mem[3] = -1;

        @(posedge clk);
        start_layer <= 1;
        @(posedge clk);
        start_layer <= 0;

        wait (layer_done == 0);
        wait (layer_done == 1);
        @(negedge clk);
        check_outputs("B");

        if (fail_count == 0)
            $display("ALL PASS");

        $finish;
    end

endmodule
