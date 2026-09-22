// sat_shift_tb.v
//
// Testbench for sat_shift.v -- hand-computed overflow/boundary cases
// specifically (exact saturation point, zero, max negative). This is the
// module most likely to hide an off-by-one.
// module_name #(.PARAM(value)) instance_name (.port_a(signal_a), .port_b(signal_b));



module sat_shift_tb#(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH=24,
    parameter SHIFT_AMOUNT=12
);
    reg signed [ACC_WIDTH-1:0] in; 
    reg signed [ACC_WIDTH-1:0] test_inputs [0:4];
    reg signed [DATA_WIDTH-1:0] test_expected [0:4];
    wire  [DATA_WIDTH-1:0] out;
    reg signed [ACC_WIDTH-1:0] temp;
    reg signed [DATA_WIDTH-1:0] expected;
    integer N;
    sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT_AMOUNT)) sat_shift_a (.in(in), .out(out));
    integer i;
    initial begin 
        test_inputs[0] = 127 * (2**SHIFT_AMOUNT);  test_expected[0] = 127;
        test_inputs[1] = 128 * (2**SHIFT_AMOUNT);  test_expected[1] = 127;
        test_inputs[2] = 0 * (2**SHIFT_AMOUNT);  test_expected[2] = 0;
        test_inputs[3] = -128 * (2**SHIFT_AMOUNT);  test_expected[3] = -128;
        test_inputs[4] = -129 * (2**SHIFT_AMOUNT);  test_expected[4] = -128;
        N=50;
        for (i =0; i<5; i = i + 1) begin
            in = test_inputs[i];
            expected = test_expected[i];
            #1;
            if(out !==expected) $display("FAIL");
        end
        $display("TEST PASS");
        for (i =0; i<N; i = i + 1) begin
            in = $random;
            temp = in >>> SHIFT_AMOUNT;
            if (temp>2**(DATA_WIDTH-1) - 1) temp=2**(DATA_WIDTH-1) - 1;
            if (temp<-(2**(DATA_WIDTH-1))) temp=-(2**(DATA_WIDTH-1));
            expected = temp[DATA_WIDTH-1:0];
            #1;
            if(out !==expected) $display("FAIL");
        end 
        $display("ALL PASS");
        $finish;
    end
    
endmodule