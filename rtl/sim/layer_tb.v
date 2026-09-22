// layer_tb.v
//
// Testbench for layer.v -- verifies the wave-sequencing/addressing logic
// specifically (edge detection, wave_counter-driven layer_out slotting,
// the partial-final-wave bounds guard). NUM_NEURONS=5, WAVE_SIZE=3 forces
// exactly the uneven 3+2 wave split this test is targeting.
//
// w_in/b_in are still layer.v's placeholder shared ports (weight_bram.v
// not written yet), so every neuron computes the identical dot product --
// this checks that the SEQUENCING correctly places that one value into
// every one of the 5 layer_out slots across both waves, not per-neuron
// weight differentiation.
//
// Timing note: rather than hand-predicting the exact cycle offset through
// layer's start_layer -> start_n -> neuron's own start -> first real
// accumulate delay chain (and the same chain again for the wave 2
// re-trigger), this uses a free-running clock plus wait() on the
// representative neuron's own internal counter, peeked via hierarchical
// reference -- correct regardless of the exact intermediate timing,
// rather than risking a hand-traced cycle count being off by one.
//
// Discovered empirically while debugging this testbench: no start_layer
// pulse is used for wave 1 here, deliberately. neuron.v's own done==0
// fallthrough means every neuron auto-starts as soon as shared rst
// deasserts -- pulsing start_layer immediately after reset arrives
// several edges later (via the start_layer -> start_n -> neuron's own
// start chain) and forces an unwanted restart mid-accumulation, corrupting
// the whole computation. start_layer is for starting a fresh computation
// WITHOUT a preceding reset (e.g. the next image) -- not needed here.

module layer_tb;

    localparam DATA_WIDTH = 8;
    localparam ACC_WIDTH = 16;
    localparam SHIFT_AMOUNT = 2;
    localparam NUM_INPUTS = 4;
    localparam NUM_NEURONS = 5;
    localparam WAVE_SIZE = 3;
    localparam HAS_ACTIVATION = 0;
    localparam TOTAL_WAVES = (NUM_NEURONS + WAVE_SIZE - 1) / WAVE_SIZE;

    reg clk;
    reg rst;
    reg start_layer;
    reg signed [DATA_WIDTH-1:0] x_in;
    reg signed [DATA_WIDTH-1:0] w_in;
    reg signed [ACC_WIDTH-1:0] b_in;

    wire layer_done;
    wire [NUM_NEURONS*DATA_WIDTH-1:0] layer_out;

    reg signed [DATA_WIDTH-1:0] test_x [0:NUM_INPUTS-1];
    reg signed [DATA_WIDTH-1:0] test_w [0:NUM_INPUTS-1];
    reg signed [DATA_WIDTH-1:0] expected;

    integer wave;
    integer k;
    integer n;
    integer fail_count;

    layer #(
        .DATA_WIDTH(DATA_WIDTH),
        .ACC_WIDTH(ACC_WIDTH),
        .SHIFT_AMOUNT(SHIFT_AMOUNT),
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_NEURONS(NUM_NEURONS),
        .HAS_ACTIVATION(HAS_ACTIVATION),
        .WAVE_SIZE(WAVE_SIZE)
    ) layer_inst (
        .rst(rst),
        .start_layer(start_layer),
        .clk(clk),
        .x_in(x_in),
        .w_in(w_in),
        .b_in(b_in),
        .layer_done(layer_done),
        .layer_out(layer_out)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // safety net -- fails loudly instead of hanging forever if something
    // regresses and the design never asserts layer_done
    initial begin
        #400;
        $display("FAIL: timed out waiting for layer_done (wave_counter=%0d)", layer_inst.wave_counter);
        $finish;
    end

    initial begin
        test_x[0] = 10; test_w[0] =  2;
        test_x[1] = 20; test_w[1] = -1;
        test_x[2] = -5; test_w[2] =  4;
        test_x[3] =  3; test_w[3] =  5;
        b_in = 10;
        expected = 1;
        fail_count = 0;

        x_in = test_x[0];
        w_in = test_w[0];
        start_layer = 0;

        rst <= 1;
        @(posedge clk);
        rst <= 0;
        @(posedge clk);

        for (wave = 0; wave < TOTAL_WAVES; wave = wave + 1) begin
            for (k = 1; k < NUM_INPUTS; k = k + 1) begin
                wait (layer_inst.neuron_gen[0].neuron_inst.counter == k);
                x_in <= test_x[k];
                w_in <= test_w[k];
            end
            if (wave < TOTAL_WAVES - 1) begin
                wait (layer_inst.neuron_gen[0].neuron_inst.counter == NUM_INPUTS);
                x_in <= test_x[0];
                w_in <= test_w[0];
            end
        end

        wait (layer_done == 1);
        @(posedge clk);

        for (n = 0; n < NUM_NEURONS; n = n + 1) begin
            if (layer_out[n*DATA_WIDTH +: DATA_WIDTH] !== expected) begin
                $display("FAIL: neuron %0d slot = %0d, expected %0d", n, $signed(layer_out[n*DATA_WIDTH +: DATA_WIDTH]), expected);
                fail_count = fail_count + 1;
            end
        end

        if (fail_count == 0)
            $display("ALL PASS");

        $finish;
    end

endmodule
