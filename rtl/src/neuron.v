// neuron.v
//
// Parameterized MAC: NUM_INPUTS, DATA_WIDTH, ACC_WIDTH (sized per layer --
// 24/22/21 bits for layers 1/2/3, see docs). Flattened-bus in (x_flat,
// w_flat), wide (ACC_WIDTH) bias in, DATA_WIDTH out. Instantiates
// sat_shift.v internally as the final step. Always identical -- no
// activation logic, ever; ReLU lives in layer.v.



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