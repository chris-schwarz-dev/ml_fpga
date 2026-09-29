// neuron_pool.v
//
// The one shared array of LANES neuron.v + requantize + ReLU lanes, driven
// by whichever of the three layer_ctrl.v instances active_layer selects
// (sequencer.v runs one layer at a time, so 90 dedicated MULT9X9 were never
// all busy). Per-layer differences that used to be elaboration-time
// parameters of each layer's neurons are selected here:
//   num_inputs   runtime port of neuron.v, from the NUM_INPUTSn table
//   shift        three fixed sat_shift.v per lane, muxed (a runtime shift
//                would be a barrel shifter per lane)
//   ReLU         layer 3 (HAS_ACT3=0) passes through
// Narrower layers' w_word/b_word are zero-extended to LANES; their unused
// lanes compute garbage-free zeros and layer_ctrl never latches them.
// All lanes are lockstep, so lane 0's done stands for the pool.

module neuron_pool #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter LANES = 48,
    parameter LANES1 = 48, parameter LANES2 = 32, parameter LANES3 = 10,
    parameter NUM_INPUTS1 = 196, parameter NUM_INPUTS2 = 64, parameter NUM_INPUTS3 = 32,
    parameter SHIFT1 = 12, parameter SHIFT2 = 12, parameter SHIFT3 = 12,
    parameter HAS_ACT3 = 0,
    // which layers this pool serves; a disabled layer's select is constant 0
    // so its mux legs and sat_shift fold away (network.v: pool A serves
    // layer 1 only, pool B layers 2 and 3). Unselected (idle) falls through
    // to layer 3's leg, as before. A pool serving exactly one layer needs
    // active_layer tied to that layer's number.
    parameter EN1 = 1, parameter EN2 = 1, parameter EN3 = 1
) (
    input wire clk,
    input wire rst,
    input wire [1:0] active_layer,

    input wire [2:0] start_n,
    input wire [DATA_WIDTH-1:0] x_in1, x_in2, x_in3,
    input wire [LANES1*DATA_WIDTH-1:0] w_word1,
    input wire [LANES2*DATA_WIDTH-1:0] w_word2,
    input wire [LANES3*DATA_WIDTH-1:0] w_word3,
    input wire [LANES1*ACC_WIDTH-1:0] b_word1,
    input wire [LANES2*ACC_WIDTH-1:0] b_word2,
    input wire [LANES3*ACC_WIDTH-1:0] b_word3,

    output wire wave_done,
    output wire [LANES*DATA_WIDTH-1:0] stage_out
);

    localparam MAX_INPUTS = 196;
    localparam IDX_W = $clog2(MAX_INPUTS+1);

    wire sel1 = (EN1 == 1) && (active_layer == 0);
    wire sel2 = (EN2 == 1) && (active_layer == 1);
    wire sel3 = (EN3 == 1) && (active_layer == 2);

    wire start = (sel1 & start_n[0]) | (sel2 & start_n[1]) | (sel3 & start_n[2]);
    wire [DATA_WIDTH-1:0] x_in = sel1 ? x_in1 : sel2 ? x_in2 : x_in3;
    wire [IDX_W-1:0] num_inputs = sel1 ? NUM_INPUTS1[IDX_W-1:0]
                                : sel2 ? NUM_INPUTS2[IDX_W-1:0]
                                :        NUM_INPUTS3[IDX_W-1:0];

    // zero-extended to LANES
    wire [LANES*DATA_WIDTH-1:0] w1 = w_word1, w2 = w_word2, w3 = w_word3;
    wire [LANES*ACC_WIDTH-1:0]  b1 = b_word1, b2 = b_word2, b3 = b_word3;
    wire [LANES*DATA_WIDTH-1:0] w_sel = sel1 ? w1 : sel2 ? w2 : w3;
    wire [LANES*ACC_WIDTH-1:0]  b_sel = sel1 ? b1 : sel2 ? b2 : b3;

    wire done_arr [0:LANES-1];
    assign wave_done = done_arr[0];

    genvar i;
    generate
        for (i = 0; i < LANES; i = i + 1) begin : lane
            wire signed [ACC_WIDTH-1:0] acc;
            wire [DATA_WIDTH-1:0] q1, q2, q3, q;

            neuron #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .MAX_INPUTS(MAX_INPUTS)) neuron_inst (
                .x_in(x_in),
                .w_in(w_sel[i*DATA_WIDTH +: DATA_WIDTH]),
                .b_in(b_sel[i*ACC_WIDTH +: ACC_WIDTH]),
                .num_inputs(num_inputs),
                .clk(clk),
                .rst(rst),
                .start(start),
                .acc_out(acc),
                .done(done_arr[i])
            );

            sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT1)) sh1 (.in(acc), .out(q1));
            sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT2)) sh2 (.in(acc), .out(q2));
            sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT3)) sh3 (.in(acc), .out(q3));
            assign q = sel1 ? q1 : sel2 ? q2 : q3;

            // layers 1 and 2 always have ReLU; layer 3 per HAS_ACT3
            wire relu_en = !sel3 || (HAS_ACT3 == 1);
            assign stage_out[i*DATA_WIDTH +: DATA_WIDTH] = (relu_en && q[DATA_WIDTH-1]) ? {DATA_WIDTH{1'b0}} : q;
        end
    endgenerate

endmodule
