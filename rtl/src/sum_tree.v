// sum_tree.v
//
// Combinational balanced adder tree: sums N_TERMS signed TERM_WIDTH-bit
// values (packed, slot i = terms[i*TERM_WIDTH +: TERM_WIDTH], slot 0
// rightmost -- same packing convention as weight_bram.v) into one signed
// OUT_WIDTH-bit result. log2(N_TERMS) levels deep, instead of a serial
// accumulate -- this is the piece that lets binary_neuron.v be a single
// combinational block instead of neuron.v's num_inputs-cycle loop.
//
// Recurses on itself: pairs terms level by level, widening by one bit
// per level (room for the carry). An odd leftover term at a level is
// sign-extended and carried to the next level unpaired. Base case is one
// term, sign-extended to OUT_WIDTH.

module sum_tree #(
    parameter N_TERMS = 196,
    parameter TERM_WIDTH = 9,
    parameter OUT_WIDTH = 24
) (
    input wire signed [N_TERMS*TERM_WIDTH-1:0] terms,
    output wire signed [OUT_WIDTH-1:0] sum
);
    generate
        if (N_TERMS == 1) begin : base
            assign sum = $signed(terms[TERM_WIDTH-1:0]);
        end
        else begin : reduce
            localparam HALF = N_TERMS / 2;
            localparam ODD = N_TERMS - 2 * HALF;        // 0 or 1
            localparam NEXT_WIDTH = TERM_WIDTH + 1;
            localparam NEXT_TERMS = HALF + ODD;

            wire signed [NEXT_TERMS*NEXT_WIDTH-1:0] next_terms;

            genvar i;
            for (i = 0; i < HALF; i = i + 1) begin : pair
                wire signed [TERM_WIDTH-1:0] a = terms[(2*i)*TERM_WIDTH +: TERM_WIDTH];
                wire signed [TERM_WIDTH-1:0] b = terms[(2*i+1)*TERM_WIDTH +: TERM_WIDTH];
                assign next_terms[i*NEXT_WIDTH +: NEXT_WIDTH] = a + b;
            end
            if (ODD == 1) begin : odd
                wire signed [TERM_WIDTH-1:0] last = terms[(N_TERMS-1)*TERM_WIDTH +: TERM_WIDTH];
                assign next_terms[HALF*NEXT_WIDTH +: NEXT_WIDTH] = $signed(last);
            end

            sum_tree #(
                .N_TERMS(NEXT_TERMS),
                .TERM_WIDTH(NEXT_WIDTH),
                .OUT_WIDTH(OUT_WIDTH)
            ) rec (.terms(next_terms), .sum(sum));
        end
    endgenerate
endmodule
