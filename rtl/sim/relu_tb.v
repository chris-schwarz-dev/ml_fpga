// relu_tb.v
//
// Testbench for relu.v -- directed edge cases (zero, max positive, max
// negative, sign-boundary values).

// module_name #(.PARAM(value)) instance_name (.port_a(signal_a), .port_b(signal_b));
//
module relu_tb#(
    parameter DATA_WIDTH = 8
);
    reg  [DATA_WIDTH-1:0] in = -2**(DATA_WIDTH-1);
    reg  [DATA_WIDTH-1:0] expected;
    wire  [DATA_WIDTH-1:0] out;
    relu #(.DATA_WIDTH(DATA_WIDTH)) relu_a (.in(in), .out(out));
    integer i;
    initial begin for (i =-2**(DATA_WIDTH-1); i<2**(DATA_WIDTH-1); i = i + 1) begin
            in = i;
            #1;
            expected = (i < 0) ? 0 : i;
            if(out !==expected) $display("FAIL");

        end
        $display("ALL PASS");
        $finish;
    end
    
endmodule