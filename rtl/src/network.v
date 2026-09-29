


module network #(
    parameter DATA_WIDTH = 8,
    parameter WEIGHT_FILE1 = "",
    parameter WEIGHT_FILE2 = "",
    parameter WEIGHT_FILE3 = "",
    parameter BIAS_FILE1 = "",
    parameter BIAS_FILE2 = "",
    parameter BIAS_FILE3 = "",
    // per-layer requantization shift (neuron.v: out = clamp(acc >>> SHIFT)),
    // chosen by python/src/mnist_fpga/quantize.py
    parameter SHIFT1 = 12,
    parameter SHIFT2 = 12,
    parameter SHIFT3 = 12
)
(
    input wire clk,
    input wire rst,
    // layer that owns pool B (1 or 2; sequencer.v). Layer 1 has pool A to
    // itself and needs no select.
    input wire [1:0] active_layer,
    // layer-1 output ping-pong bank: layer 1 latches into wr_bank, layer
    // 2 reads rd_bank (sequencer.v `bank`); each must be stable while its
    // layer runs
    input wire wr_bank,
    input wire rd_bank,
    input wire [2:0] l_start,
    input wire [DATA_WIDTH-1:0] x_in1,
    output wire [$clog2(196+1)-1:0] x_addr1,
    output wire [2:0] l_done,
    output wire [3:0] label,
    output wire [DATA_WIDTH-1:0] stage_data1,
    output wire [DATA_WIDTH-1:0] stage_data2

);

    wire [2*64*8-1:0] l1_out;   // 2 banks
    wire [64*8-1:0] l1_rd = rd_bank ? l1_out[64*8 +: 64*8] : l1_out[0 +: 64*8];
    wire [32*8-1:0] l2_out;
    wire [10*8-1:0] l3_out;
    wire [$clog2(65)-1:0] x_addr2;   
    wire [$clog2(33)-1:0] x_addr3;
    reg  [DATA_WIDTH-1:0] x_in2, x_in3;
    assign stage_data1 = l1_rd[0 +: DATA_WIDTH];
    assign stage_data2 = l2_out[0 +: DATA_WIDTH];

    wire [2:0] start_n;
    wire [64*DATA_WIDTH-1:0] pool_out1;
    wire [16*DATA_WIDTH-1:0] pool_out23;
    wire pool_done1, pool_done23;
    wire [64*DATA_WIDTH-1:0] w_word1;
    wire [16*DATA_WIDTH-1:0] w_word2;
    wire [10*DATA_WIDTH-1:0] w_word3;
    wire [64*24-1:0] b_word1;
    wire [16*24-1:0] b_word2;
    wire [10*24-1:0] b_word3;

    layer_ctrl #(.DATA_WIDTH(DATA_WIDTH), .NUM_INPUTS(196), .NUM_NEURONS(64), .WAVE_SIZE(64), .POOL_LANES(64), .BANKS(2), .WEIGHT_FILE(WEIGHT_FILE1), .BIAS_FILE(BIAS_FILE1))
        u_l1  (.clk(clk), .rst(rst), .start_layer(l_start[0]), .active(1'b1), .wr_bank(wr_bank), .x_addr(x_addr1), .pool_done(pool_done1), .pool_out(pool_out1), .w_word(w_word1), .b_word(b_word1), .start_n(start_n[0]), .layer_done(l_done[0]), .layer_out(l1_out));
    layer_ctrl #(.DATA_WIDTH(DATA_WIDTH), .NUM_INPUTS(64), .NUM_NEURONS(32), .WAVE_SIZE(16), .POOL_LANES(16), .WEIGHT_FILE(WEIGHT_FILE2), .BIAS_FILE(BIAS_FILE2))
        u_l2  (.clk(clk), .rst(rst), .start_layer(l_start[1]), .active(active_layer == 1), .wr_bank(1'b0), .x_addr(x_addr2), .pool_done(pool_done23), .pool_out(pool_out23), .w_word(w_word2), .b_word(b_word2), .start_n(start_n[1]), .layer_done(l_done[1]), .layer_out(l2_out));
    layer_ctrl #(.DATA_WIDTH(DATA_WIDTH), .NUM_INPUTS(32), .NUM_NEURONS(10), .WAVE_SIZE(10), .POOL_LANES(16), .WEIGHT_FILE(WEIGHT_FILE3), .BIAS_FILE(BIAS_FILE3))
        u_l3  (.clk(clk), .rst(rst), .start_layer(l_start[2]), .active(active_layer == 2), .wr_bank(1'b0), .x_addr(x_addr3), .pool_done(pool_done23), .pool_out(pool_out23), .w_word(w_word3), .b_word(b_word3), .start_n(start_n[2]), .layer_done(l_done[2]), .layer_out(l3_out));

    // pool A: layer 1 only, 64 lanes (one wave). Pool B: layers 2 and 3, 16 lanes
    // (layer 2's wave), muxed by active_layer. Unused inputs tied to 0.
    neuron_pool #(.DATA_WIDTH(DATA_WIDTH), .LANES(64), .LANES1(64), .SHIFT1(SHIFT1), .EN2(0), .EN3(0)) u_poolA (
        .clk(clk), .rst(rst), .active_layer(2'd0), .start_n({2'b00, start_n[0]}),
        .x_in1(x_in1), .x_in2({DATA_WIDTH{1'b0}}), .x_in3({DATA_WIDTH{1'b0}}),
        .w_word1(w_word1), .w_word2({32*DATA_WIDTH{1'b0}}), .w_word3({10*DATA_WIDTH{1'b0}}),
        .b_word1(b_word1), .b_word2({32*24{1'b0}}), .b_word3({10*24{1'b0}}),
        .wave_done(pool_done1), .stage_out(pool_out1));

    neuron_pool #(.DATA_WIDTH(DATA_WIDTH), .LANES(16), .LANES2(16), .SHIFT2(SHIFT2), .SHIFT3(SHIFT3), .EN1(0)) u_poolB (
        .clk(clk), .rst(rst), .active_layer(active_layer), .start_n({start_n[2:1], 1'b0}),
        .x_in1({DATA_WIDTH{1'b0}}), .x_in2(x_in2), .x_in3(x_in3),
        .w_word1({48*DATA_WIDTH{1'b0}}), .w_word2(w_word2), .w_word3(w_word3),
        .b_word1({48*24{1'b0}}), .b_word2(b_word2), .b_word3(b_word3),
        .wave_done(pool_done23), .stage_out(pool_out23));

    always @(posedge clk) begin

        x_in2 <= (x_addr2 < 64) ? l1_rd[x_addr2*DATA_WIDTH +: DATA_WIDTH] : 0;
        x_in3 <= (x_addr3 < 32) ? l2_out[x_addr3*DATA_WIDTH +: DATA_WIDTH] : 0;
    end
    argmax_comb #(.NUM_CLASSES(10), .DATA_WIDTH(DATA_WIDTH)) u_am (.logits(l3_out), .label(label), .max_val());


endmodule
