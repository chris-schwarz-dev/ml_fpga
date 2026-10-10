// neuron_tb.v
//
// Testbench for neuron.v -- hand/NumPy-computed dot products, directed
// edge cases (saturation, exact zero, max negative). Every computation is
// started with a start pulse after reset (neurons come out of reset idle).
// module_name #(.PARAM(value)) instance_name (.port_a(signal_a), .port_b(signal_b));



module neuron_tb#(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 16,
    parameter SHIFT_AMOUNT = 2,
    parameter NUM_INPUTS = 4
);
    
    reg signed [DATA_WIDTH-1:0] test_x_in [0:3];
    reg signed [DATA_WIDTH-1:0] test_w_in [0:3];
//   reg signed [ACC_WIDTH-1:0] test_b_in;
    reg [DATA_WIDTH-1:0] expected;

    reg signed [DATA_WIDTH-1:0] x_in;
    reg signed [DATA_WIDTH-1:0] w_in;
    reg signed [ACC_WIDTH-1:0] b_in;
    reg clk;
    reg rst;
    reg start;

    wire signed [ACC_WIDTH-1:0] acc_out;
    wire [DATA_WIDTH-1:0] out;
    wire done;

    integer N;

    // requantize outside the neuron (neuron_pool.v does the same per layer)
    sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT_AMOUNT)) sh (.in(acc_out), .out(out));
    neuron #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .MAX_INPUTS(NUM_INPUTS)) neurons_a (.x_in(x_in), .w_in(w_in), .b_in(b_in), .num_inputs(NUM_INPUTS[$clog2(NUM_INPUTS+1)-1:0]), .acc_out(acc_out), .clk(clk), .rst(rst), .start(start), .done(done));
    integer i;
    initial begin 
        test_x_in[0] = 10; test_w_in[0] =  2;
        test_x_in[1] = 20; test_w_in[1] = -1;
        test_x_in[2] = -5; test_w_in[2] =  4;
        test_x_in[3] =  3; test_w_in[3] =  5;
        b_in = 10;
        expected = 1;

        start = 0;
        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 1");

        test_x_in[0] = -10; test_w_in[0] =  3;
        test_x_in[1] = -20; test_w_in[1] =  2;
        test_x_in[2] =  -5; test_w_in[2] =  1;
        test_x_in[3] =  -3; test_w_in[3] =  4;
        b_in = -3;
        expected = -23;

        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 2");

        test_x_in[0] = 60; test_w_in[0] = 60;
        test_x_in[1] = 60; test_w_in[1] = 60;
        test_x_in[2] = 60; test_w_in[2] = 60;
        test_x_in[3] = 60; test_w_in[3] = 60;
        // 4*60*60 + 1000 = 15400 fits in ACC_WIDTH=16 (100*100 would wrap the
        // accumulator), >>>2 = 3850 -> saturates high
        b_in = 1000;
        expected = 127;

        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 3");

        test_x_in[0] = 127; test_w_in[0] = 1;
        test_x_in[1] = 127; test_w_in[1] = 1;
        test_x_in[2] = 123; test_w_in[2] = 1;
        test_x_in[3] = 123; test_w_in[3] = 1;
        b_in = 12;
        expected = 127;

        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 4");

        test_x_in[0] = -127; test_w_in[0] = 1;
        test_x_in[1] = -127; test_w_in[1] = 1;
        test_x_in[2] = -123; test_w_in[2] = 1;
        test_x_in[3] = -123; test_w_in[3] = 1;
        b_in = -12;
        expected = -128;

        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 5");
        

        test_x_in[0] = -80; test_w_in[0] = 80;
        test_x_in[1] = -80; test_w_in[1] = 80;
        test_x_in[2] = -80; test_w_in[2] = 80;
        test_x_in[3] = -80; test_w_in[3] = 80;
        b_in = -100;
        expected = -128;

        rst = 1;
        clk = 1;
        #1;
        clk = 0;
        rst = 0;
        #1;
        // idle after reset (done=1), then a start pulse begins the computation
        if(done!==1) $display("FAIL");   // must be idle after reset
        start = 1;
        clk = 1;
        #1;
        clk = 0;
        start = 0;
        #1;
        for (i =0; i<NUM_INPUTS; i = i + 1) begin
            x_in = test_x_in[i];
            w_in = test_w_in[i];
            #1;
            clk = 1;
            #1;
            clk = 0;
            #1;
        end
        // pipelined MAC: the last product is still in the multiplier/accumulate stages
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==0) $display("FAIL");
        clk = 1;
        #1;
        clk = 0;
        #1;
        if(done!==1) $display("FAIL");
        if(out !==expected) $display("FAIL");
        else $display("PASS 6");


        $finish;
    end
    
endmodule