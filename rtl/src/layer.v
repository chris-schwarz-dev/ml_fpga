// layer.v
//
// generate-instantiates WAVE_SIZE physical neuron.v copies, reused across
// TOTAL_WAVES waves to cover all NUM_NEURONS logical neurons (wave-based
// multiplier sharing, per docs/rtl_guidelines.private.md). Applies relu.v
// per neuron (gated by HAS_ACTIVATION) before latching results into
// layer_out.
//
// NOTE: w_in/b_in are still external, single, layer-wide ports here --
// every neuron currently gets the SAME weight/bias, which is a
// placeholder, not correct for real use. Per-neuron-unique weights need
// weight_bram.v instantiated internally (not yet written) to replace
// this. x_in is correctly a single shared/broadcast port on purpose --
// all active neurons in a wave really do consume the same input value
// each cycle, only their weights should differ.

module layer #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter SHIFT_AMOUNT = 12,
    parameter NUM_INPUTS = 196,
    parameter NUM_NEURONS = 64,
    parameter HAS_ACTIVATION = 1,
    parameter WAVE_SIZE = 48
) (
    input wire rst,
    input wire start_layer,
    input wire clk,

    input wire [DATA_WIDTH-1:0] x_in,
    input wire [DATA_WIDTH-1:0] w_in,
    input wire [ACC_WIDTH-1:0] b_in,

    output reg layer_done,
    output reg [NUM_NEURONS*DATA_WIDTH-1:0] layer_out
);

    // how many waves it takes to cover all NUM_NEURONS, WAVE_SIZE at a
    // time -- elaboration-time constant (both operands are parameters),
    // computed with the standard ceiling-of-integer-division idiom since
    // Verilog has no $ceil
    localparam TOTAL_WAVES = (NUM_NEURONS + WAVE_SIZE - 1) / WAVE_SIZE;

    reg [$clog2(TOTAL_WAVES+1)-1:0] wave_counter;
    reg start_n;
    reg wave_done_prev;

    genvar i;
    integer k;

    // flat arrays (not per-instance hierarchical signals), so they can be
    // indexed with a real runtime variable from inside the always block
    // below -- this is what actually makes wave-to-wave re-routing
    // possible, a fixed generate-time `assign` per instance could not do
    // this, since which layer_out slot a physical instance's result
    // belongs to changes from wave to wave
    wire [DATA_WIDTH-1:0] stage_out [0:WAVE_SIZE-1];
    wire done_arr [0:WAVE_SIZE-1];

    // all WAVE_SIZE active neurons in a wave are lockstep (same shared
    // counter inside each, same start pulse, same NUM_INPUTS cycle
    // count), so checking one representative instance's done is enough
    wire wave_done = done_arr[0];

    generate
        for (i = 0; i < WAVE_SIZE; i = i + 1) begin : neuron_gen
            wire [DATA_WIDTH-1:0] neuron_out;
            wire neuron_done;

            neuron #(
                .DATA_WIDTH(DATA_WIDTH),
                .ACC_WIDTH(ACC_WIDTH),
                .SHIFT_AMOUNT(SHIFT_AMOUNT),
                .NUM_INPUTS(NUM_INPUTS)
            ) neuron_inst (
                .x_in(x_in),
                .w_in(w_in),
                .b_in(b_in),
                .clk(clk),
                .rst(rst),
                .start(start_n),
                .out(neuron_out),
                .done(neuron_done)
            );

            assign done_arr[i] = neuron_done;

            if (HAS_ACTIVATION == 1) begin : gen_relu
                relu #(.DATA_WIDTH(DATA_WIDTH)) relu_inst (
                    .in(neuron_out),
                    .out(stage_out[i])
                );
            end
            else begin : gen_passthrough
                assign stage_out[i] = neuron_out;
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (rst == 1) begin
            layer_done     <= 0;
            wave_counter   <= 0;
            start_n        <= 0;
            wave_done_prev <= 0;
        end
        else if (start_layer == 1) begin
            // begin the first wave: neurons see start=1 next edge, real
            // accumulation begins the edge after that (same start/done
            // timing contract as neuron.v itself)
            layer_done     <= 0;
            wave_counter   <= 0;
            start_n        <= 1;
            wave_done_prev <= 0;
        end
        else begin
            // default: start_n stays low unless a wave transition below
            // overrides it later in this same block (last non-blocking
            // assignment to a signal within one always-block invocation
            // is the one that takes effect)
            start_n        <= 0;
            wave_done_prev <= wave_done;

            // rising-edge detection: done/wave_done are level signals
            // that stay high until the next start, so this must react
            // to the 0->1 transition, not the level being 1, or this
            // block would re-fire every single cycle wave_done stays high
            if (wave_done && !wave_done_prev) begin
                for (k = 0; k < WAVE_SIZE; k = k + 1) begin
                    // guard against the final, partial wave: when
                    // NUM_NEURONS isn't an exact multiple of WAVE_SIZE,
                    // some physical instances in the last wave don't
                    // correspond to any real logical neuron -- their
                    // results must not be latched anywhere
                    if ((wave_counter * WAVE_SIZE + k) < NUM_NEURONS) begin
                        layer_out[(wave_counter * WAVE_SIZE + k) * DATA_WIDTH +: DATA_WIDTH] <= stage_out[k];
                    end
                end

                if (wave_counter == TOTAL_WAVES - 1) begin
                    // that was the last wave
                    layer_done <= 1;
                end
                else begin
                    // more waves remain: advance and re-trigger the same
                    // WAVE_SIZE physical instances for the next wave
                    wave_counter <= wave_counter + 1;
                    start_n      <= 1;
                end
            end
        end
    end

endmodule
