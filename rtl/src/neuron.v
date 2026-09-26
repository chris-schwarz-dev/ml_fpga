// neuron.v
//
// Serial MAC: one x_in*w_in product per clock (one MULT9X9) for NUM_INPUTS
// cycles, accumulating into a wrapping ACC_WIDTH-bit register. Ports: clk,
// rst, start, x_in, w_in, b_in (ACC_WIDTH bias), out (DATA_WIDTH), done.
// The bias is added after the last product, then sat_shift.v shifts and
// saturates to DATA_WIDTH. No activation logic here; ReLU lives in layer.v.

module neuron #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter SHIFT_AMOUNT = 12,
    parameter NUM_INPUTS = 196
) (
    input wire signed [DATA_WIDTH-1:0] x_in,
    input wire signed [DATA_WIDTH-1:0] w_in,
    input wire signed [ACC_WIDTH-1:0] b_in,
    input wire clk,
    input wire rst,
    input wire start,
    output wire [DATA_WIDTH-1:0] out,
    output reg done
);
    reg signed [ACC_WIDTH-1:0] acc;
    reg signed [ACC_WIDTH-1:0] acc_b; 
    reg [$clog2(NUM_INPUTS+1)-1:0] counter;
    sat_shift #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SHIFT_AMOUNT(SHIFT_AMOUNT)) sat_shift_a (.in(acc_b), .out(out));

    // next-state values computed with blocking assignments into temporaries,
    // registers themselves only updated with <= (no race with layer.v
    // reading done on the same edge). Cycle timing is unchanged.
    reg signed [ACC_WIDTH-1:0] acc_n;
    reg [$clog2(NUM_INPUTS+1)-1:0] counter_n;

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
                    if (counter_n == NUM_INPUTS) done <= 1;
                end
            end
        end
    end
endmodule