// binary_neuron.v
//
// Fully combinational, multiply-free neuron for the binary-weight,
// fully-parallelized "v3" fork (docs/design.md §15.2.B/§15.4): every
// weight is +-1 (1 bit each), so x_in*w_in degenerates to a conditional
// negate (one subtract, no MULT9X9) instead of a multiply, and all
// NUM_INPUTS terms are summed in one balanced adder tree (sum_tree.v)
// instead of neuron.v's one-MAC-per-cycle serial loop. Activations stay
// int8 -- only the weights are binarized (see docs/design.md §15.5 for
// why: XNOR+popcount needs binary activations too, which is a bigger,
// separately-unmeasured accuracy hit).
//
// w_in[j] is input j's weight sign: 1 means -1, 0 means +1. (Matches
// binary_layer.v's $readmemb convention -- see that file's header.)

module binary_neuron #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter NUM_INPUTS = 196
) (
    input wire signed [NUM_INPUTS*DATA_WIDTH-1:0] x_in,
    input wire [NUM_INPUTS-1:0] w_in,
    input wire signed [ACC_WIDTH-1:0] b_in,
    output wire signed [ACC_WIDTH-1:0] acc_out
);
    localparam TERM_WIDTH = DATA_WIDTH + 1;   // room for -(-128) = 128

    wire signed [NUM_INPUTS*TERM_WIDTH-1:0] terms;

    genvar i;
    generate
        for (i = 0; i < NUM_INPUTS; i = i + 1) begin : term
            wire signed [DATA_WIDTH-1:0] xi = x_in[i*DATA_WIDTH +: DATA_WIDTH];
            // sign-extend to TERM_WIDTH *before* negating -- negating the
            // 8-bit -128 directly would overflow back to -128
            wire signed [TERM_WIDTH-1:0] xi_ext = xi;
            assign terms[i*TERM_WIDTH +: TERM_WIDTH] = w_in[i] ? -xi_ext : xi_ext;
        end
    endgenerate

    wire signed [ACC_WIDTH-1:0] sum;
    sum_tree #(
        .N_TERMS(NUM_INPUTS),
        .TERM_WIDTH(TERM_WIDTH),
        .OUT_WIDTH(ACC_WIDTH)
    ) u_tree (.terms(terms), .sum(sum));

    assign acc_out = sum + b_in;
endmodule
