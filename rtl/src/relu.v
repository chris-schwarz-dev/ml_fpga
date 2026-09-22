// relu.v
//
// max(x, 0) on a signed two's-complement value -- sign-bit mux, no
// comparator needed. Instantiated as a stage inside layer.v (gated by


module relu #(
    parameter DATA_WIDTH = 8
) (
    input wire [DATA_WIDTH-1:0] in,
    output wire [DATA_WIDTH-1:0] out
);
    assign out = in[DATA_WIDTH-1] ? {DATA_WIDTH{1'b0}} : in;
endmodule