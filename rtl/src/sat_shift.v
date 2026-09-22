// sat_shift.v
//
// Requantize: arithmetic right-shift renormalize (Q(2m).(2n) -> Qm.n),
// saturate on overflow rather than truncate/wrap. One instance per
// neuron.v, right after bias is added into the wide accumulator.
// Shift amount is one constant per layer (forced per-tensor, not
// per-channel) -- a parameter, not a runtime input.



module sat_shift #(
    parameter DATA_WIDTH=8,
    parameter ACC_WIDTH=24,
    parameter SHIFT_AMOUNT=12
)
(
    input wire signed [ACC_WIDTH-1:0] in,
    output reg signed [DATA_WIDTH-1:0] out
);
    reg signed [ACC_WIDTH-1:0] temp;
    always @(*) begin
        temp = in >>> SHIFT_AMOUNT;
        if (temp>2**(DATA_WIDTH-1) - 1) temp=2**(DATA_WIDTH-1) - 1;
        if (temp<-(2**(DATA_WIDTH-1))) temp=-(2**(DATA_WIDTH-1));
        out = temp[DATA_WIDTH-1:0];
    end

endmodule


