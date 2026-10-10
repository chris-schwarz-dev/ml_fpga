// neuron.v
//
// Serial MAC: one x_in*w_in product per clock (one MULT9X9, pipelined) for num_inputs
// cycles, accumulating into a wrapping ACC_WIDTH-bit register. Ports: clk,
// rst, start, x_in, w_in, b_in (ACC_WIDTH bias), num_inputs (runtime, sampled
// every cycle, must be stable for the whole computation; <= MAX_INPUTS),
// acc_out (ACC_WIDTH, acc + bias), done.
// The bias is added with the first product. Requantization (sat_shift.v) and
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
    reg [$clog2(MAX_INPUTS+1)-1:0] counter;
    assign acc_out = acc;

    // Pipelined MAC: operands -> mult_reg.v (registered inputs and output,
    // 2 cycles) -> accumulate. The multiplier and the 24-bit adder each get
    // a full clock, and the BSRAM/fabric -> multiplier path ends at the
    // multiplier's own input register (unpipelined, BRAM -> MULT9X9 -> adder
    // failed on hardware above ~72 MHz, then the registered-output form above
    // ~95 MHz, docs/build_log.md). done rises 3 cycles after the last
    // product is issued, i.e. num_inputs + 2 cycles after start. The bias is
    // folded into the accumulator: the first product is added to b_in instead
    // of the old acc (no second adder behind the multiplier). acc holds its
    // old value from start until the first product.
    wire signed [2*DATA_WIDTH-1:0] prod;
    mult_reg #(.DATA_WIDTH(DATA_WIDTH)) mult (.clk(clk), .a(x_in), .b(w_in), .p(prod));
    reg issuing;                        // products still being issued
    reg iv, ifirst, ilast;              // issued product in the multiplier's input stage
    reg pv;                             // prod holds a product to accumulate
    reg pfirst;                         // ... and it is the first one
    reg plast;                          // ... and it is the last one
    reg [$clog2(MAX_INPUTS+1)-1:0] counter_n;

    always @(posedge clk) begin
        if (rst==1) begin
            acc <= 0;
            done <= 1;
            counter <= 0;
            issuing <= 0;
            iv <= 0;
            ifirst <= 0;
            ilast <= 0;
            pv <= 0;
            pfirst <= 0;
            plast <= 0;
        end
        else begin
            iv <= 0;
            pv <= iv;
            pfirst <= ifirst;
            plast <= ilast;
            if (start==1) begin
                done <= 0;
                counter <= 0;
                issuing <= 1;
            end
            else begin
                if (issuing==1) begin
                    counter_n = counter + 1;
                    counter <= counter_n;
                    iv <= 1;
                    ifirst <= (counter == 0);
                    ilast <= (counter_n == num_inputs);
                    if (counter_n == num_inputs) issuing <= 0;
                end
                if (pv==1) begin
                    acc <= (pfirst ? b_in : acc) + prod;
                    if (plast==1) done <= 1;
                end
            end
        end
    end
endmodule
