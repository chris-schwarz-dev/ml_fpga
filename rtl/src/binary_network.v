// binary_network.v
//
// v3 "maximum throughput" fork of network.v (docs/design.md §15): same
// 196->64->32->10 geometry, but every weight is +-1 and every layer is
// one unrolled combinational block (binary_layer.v) instead of a
// wave-serial loop of real multiplies. Three layers chained, each with
// a one-cycle output register, form a pipeline: a new image's x_in1 can
// be applied every clock, and label reflects that image 2 clocks later
// (see binary_network_tb.v's header for why it's 2, not 3, despite 3
// register stages) -- compare network.v's ~(196+64+32+overhead) clocks
// per image.
//
// Not wired into mnist_accelerator.v / the UART command path -- this is
// the standalone core only, for simulation and synthesis-resource
// measurement (docs/build_log.md). No runtime weight reload exists or
// is planned for this fork (docs/design.md §15.2, path B).

module binary_network #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter WEIGHT_FILE1 = "", parameter BIAS_FILE1 = "",
    parameter WEIGHT_FILE2 = "", parameter BIAS_FILE2 = "",
    parameter WEIGHT_FILE3 = "", parameter BIAS_FILE3 = "",
    parameter SHIFT1 = 12, parameter SHIFT2 = 12, parameter SHIFT3 = 12
) (
    input wire clk,
    input wire rst,
    input wire signed [DATA_WIDTH*196-1:0] x_in1,
    output wire [3:0] label
);
    wire [64*DATA_WIDTH-1:0] l1_out;
    wire [32*DATA_WIDTH-1:0] l2_out;
    wire [10*DATA_WIDTH-1:0] l3_out;

    binary_layer #(
        .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH),
        .NUM_INPUTS(196), .NUM_NEURONS(64), .SHIFT_AMOUNT(SHIFT1), .RELU_EN(1),
        .WEIGHT_FILE(WEIGHT_FILE1), .BIAS_FILE(BIAS_FILE1)
    ) u_l1 (.clk(clk), .rst(rst), .x_in(x_in1), .out(l1_out));

    binary_layer #(
        .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH),
        .NUM_INPUTS(64), .NUM_NEURONS(32), .SHIFT_AMOUNT(SHIFT2), .RELU_EN(1),
        .WEIGHT_FILE(WEIGHT_FILE2), .BIAS_FILE(BIAS_FILE2)
    ) u_l2 (.clk(clk), .rst(rst), .x_in(l1_out), .out(l2_out));

    binary_layer #(
        .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH),
        .NUM_INPUTS(32), .NUM_NEURONS(10), .SHIFT_AMOUNT(SHIFT3), .RELU_EN(0),
        .WEIGHT_FILE(WEIGHT_FILE3), .BIAS_FILE(BIAS_FILE3)
    ) u_l3 (.clk(clk), .rst(rst), .x_in(l2_out), .out(l3_out));

    argmax_comb #(.NUM_CLASSES(10), .DATA_WIDTH(DATA_WIDTH)) u_am (.logits(l3_out), .label(label), .max_val());
endmodule
