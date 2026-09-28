// neuron.v
//
// Serial MAC: one x_in*w_in product per clock (one MULT9X9) for num_inputs
// cycles, accumulating into a wrapping ACC_WIDTH-bit register. Ports: clk,
// rst, start, x_in, w_in, b_in (ACC_WIDTH bias), num_inputs (runtime, sampled
// every cycle, must be stable for the whole computation; <= MAX_INPUTS),
// acc_out (ACC_WIDTH, acc + bias), done.
// The bias is added after the last product. Requantization (sat_shift.v) and
// ReLU live in neuron_pool.v, since the shift is per layer.

module neuron #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter MAX_INPUTS = 196
) (
    input wire signed [DATA_WIDTH-1:0] x_in,
    input wire signed [DATA_WIDTH-1:0] w_in,
    input wire signed [ACC_WIDTH-1:0] b_in,
    input wire [$clog2(MAX_INPUTS+1)-1:0] num_inputs,
    input wire clk,
    input wire rst,
    input wire start,
    output wire signed [ACC_WIDTH-1:0] acc_out,
    output reg done
);
    reg signed [ACC_WIDTH-1:0] acc;
    reg signed [ACC_WIDTH-1:0] acc_b; 
    reg [$clog2(MAX_INPUTS+1)-1:0] counter;
    assign acc_out = acc_b;

    // next-state values computed with blocking assignments into temporaries,
    // registers themselves only updated with <= (no race with layer.v
    // reading done on the same edge). Cycle timing is unchanged.
    reg signed [ACC_WIDTH-1:0] acc_n;
    reg [$clog2(MAX_INPUTS+1)-1:0] counter_n;

    always @(posedge clk) begin
        if (rst==1) begin
            acc <= 0;
            done <= 1;
            counter <= 0;
        end
        else begin
            if (start==1) begin
                acc <= 0;
                done <= 0;
                counter <= 0;
            end
            else begin
                if (done==0) begin
                    acc_n = acc + x_in*w_in;
                    counter_n = counter + 1;
                    acc <= acc_n;
                    counter <= counter_n;
                    acc_b <= acc_n + b_in;
                    if (counter_n == num_inputs) done <= 1;
                end
            end
        end
    end
endmodule