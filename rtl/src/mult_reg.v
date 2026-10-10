// mult_reg.v
//
// Signed 8x8 multiplier with registered inputs and a registered output:
// p appears two clock edges after a/b (a, b sampled at edge N, p valid after
// edge N+1). On the GW2A it is one MULT9X9 with AREG/BREG/OUT_REG on, so
// BSRAM/fabric -> multiplier -> adder is split into three short paths; the
// combinational multiplier delay is not in nextpnr's timing model and was
// what failed on hardware above ~95 MHz (docs/build_log.md).
// Sign inputs stay constant and unregistered (ASIGN_REG=0): that is the
// configuration tools/patch_gowin_pack.sh fixes (apicula#544).
// Without SYNTHESIS (simulation) a behavioural model with identical latency.

module mult_reg #(
    parameter DATA_WIDTH = 8
) (
    input wire clk,
    input wire signed [DATA_WIDTH-1:0] a,
    input wire signed [DATA_WIDTH-1:0] b,
    output wire signed [2*DATA_WIDTH-1:0] p
);
`ifdef SYNTHESIS
    // DATA_WIDTH <= 9 so the operands fit one MULT9X9
    wire [17:0] dout;
    MULT9X9 #(
        .AREG(1'b1), .BREG(1'b1), .OUT_REG(1'b1), .PIPE_REG(1'b0),
        .ASIGN_REG(1'b0), .BSIGN_REG(1'b0), .SOA_REG(1'b0),
        .MULT_RESET_MODE("SYNC")
    ) m (
        .CLK(clk), .CE(1'b1), .RESET(1'b0),
        .A({{(9-DATA_WIDTH){a[DATA_WIDTH-1]}}, a}), .SIA(9'b0), .ASEL(1'b0), .ASIGN(1'b1),
        .B({{(9-DATA_WIDTH){b[DATA_WIDTH-1]}}, b}), .SIB(9'b0), .BSEL(1'b0), .BSIGN(1'b1),
        .DOUT(dout), .SOA(), .SOB()
    );
    assign p = dout[2*DATA_WIDTH-1:0];
`else
    reg signed [DATA_WIDTH-1:0] ar, br;
    reg signed [2*DATA_WIDTH-1:0] pr;
    always @(posedge clk) begin
        ar <= a;
        br <= b;
        pr <= ar * br;
    end
    assign p = pr;
`endif
endmodule
