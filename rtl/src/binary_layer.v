// binary_layer.v
//
// One fully-unrolled, combinational layer of the v3 binary-weight
// network (docs/design.md §15.2.B/§15.3/§15.4): NUM_NEURONS
// binary_neuron.v instances in parallel, each reading its own row of a
// compile-time weight ROM, requantized (sat_shift.v) and ReLU'd the same
// way as neuron_pool.v, then registered once. Three of these chained
// (binary_network.v) form a pipeline: a new image's x_in can be applied
// every clock, and that image's contribution to the final label is
// ready 2 clocks later -- 1 image/clock steady-state throughput, vs.
// network.v's ~1 image per (196+64+32+overhead) clocks.
//
// Weight/bias ROMs: $readmemb/$readmemh at elaboration time, addressed
// only by the constant genvar loop index below -- never written, never
// addressed by a runtime signal -- so synthesis can constant-fold each
// weight into the binary_neuron.v logic that uses it, instead of
// inferring a real, addressable BSRAM (docs/design.md §15.2.B). Whether
// Yosys actually does this folding at every layer size is checked by an
// actual synthesis run, not assumed -- see docs/build_log.md.
//
// No runtime weight-reload port at all (contrast weight_bram.v's tied-
// off write port) -- changing a weight here means regenerating
// WEIGHT_FILE/BIAS_FILE and re-synthesizing. That is the deliberate
// trade this fork makes (docs/design.md §15.2, path B).
//
// WEIGHT_FILE format (.bw, one line per neuron): NUM_INPUTS characters
// of '0'/'1'. $readmemb makes the LEFTMOST character bit NUM_INPUTS-1,
// so input j's weight sign ends up at bit j only if the file stores
// input NUM_INPUTS-1 first and input 0 last (reversed order) -- see
// rtl/sim/gen_binary_network_tb_hex.py. bit=1 means weight -1, bit=0
// means weight +1.
// BIAS_FILE format (.hex, one line per neuron): ACC_WIDTH-bit hex value,
// no wave packing (unlike rtl_hex.py's per-wave bias words).

module binary_layer #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter NUM_INPUTS = 196,
    parameter NUM_NEURONS = 64,
    parameter SHIFT_AMOUNT = 12,
    parameter RELU_EN = 1,
    parameter WEIGHT_FILE = "",
    parameter BIAS_FILE = ""
) (
    input wire clk,
    input wire rst,
    input wire signed [NUM_INPUTS*DATA_WIDTH-1:0] x_in,
    output reg [NUM_NEURONS*DATA_WIDTH-1:0] out
);
    reg [NUM_INPUTS-1:0] w_rom [0:NUM_NEURONS-1];
    reg [ACC_WIDTH-1:0] b_rom [0:NUM_NEURONS-1];

    // paths resolved relative to the directory vvp / yosys is run from,
    // same contract as weight_bram.v
    initial begin
        if (WEIGHT_FILE != "") $readmemb(WEIGHT_FILE, w_rom);
        if (BIAS_FILE != "") $readmemh(BIAS_FILE, b_rom);
    end

    wire [NUM_NEURONS*DATA_WIDTH-1:0] stage;

    genvar n;
    generate
        for (n = 0; n < NUM_NEURONS; n = n + 1) begin : neuron
            wire signed [ACC_WIDTH-1:0] acc;
            wire [DATA_WIDTH-1:0] q;

            binary_neuron #(
                .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .NUM_INPUTS(NUM_INPUTS)
            ) u_neuron (
                .x_in(x_in), .w_in(w_rom[n]), .b_in(b_rom[n]), .acc_out(acc)
            );

            sat_shift #(
                .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT_AMOUNT)
            ) u_shift (.in(acc), .out(q));

            // same relu_en/sign-bit-mux idiom as neuron_pool.v
            assign stage[n*DATA_WIDTH +: DATA_WIDTH] =
                (RELU_EN && q[DATA_WIDTH-1]) ? {DATA_WIDTH{1'b0}} : q;
        end
    endgenerate

    always @(posedge clk) begin
        if (rst) out <= 0;
        else out <= stage;
    end
endmodule
