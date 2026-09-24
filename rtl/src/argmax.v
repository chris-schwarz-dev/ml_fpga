// Sequential argmax: one class per cycle, ~NUM_CLASSES cycles per start.
// Signed compare, strict '>' so the lowest index wins a tie (matches
// NumPy/PyTorch argmax). Latency is data-independent.
module argmax #(
    parameter NUM_CLASSES = 10,
    parameter DATA_WIDTH = 8
)
(
    input wire clk,
    input wire rst,
    input wire start,
    input wire [NUM_CLASSES*DATA_WIDTH-1:0] logits,
    output reg [$clog2(NUM_CLASSES)-1:0] label,
    output reg done
);
    localparam IDLE = 1'd0, SCAN = 1'd1;
    reg state;

    reg signed [DATA_WIDTH-1:0] best_val;
    reg [$clog2(NUM_CLASSES)-1:0] best_idx;
    reg [$clog2(NUM_CLASSES)-1:0] idx;

    wire signed [DATA_WIDTH-1:0] cur = logits[idx*DATA_WIDTH +: DATA_WIDTH];
    wire cur_greater = (cur > best_val);

    always @(posedge clk) begin
        if (rst == 1) begin
            state <= IDLE;
            done <= 0;
            idx <= 0;
            best_val <= 0;
            best_idx <= 0;
            label <= 0;
        end
        else begin
            done <= 0;
            case (state)
                IDLE: begin
                    if (start == 1) begin
                        best_val <= logits[0 +: DATA_WIDTH];   // class 0 is the initial best
                        best_idx <= 0;
                        idx <= 1;
                        state <= SCAN;
                    end
                end
                SCAN: begin
                    if (cur_greater) begin
                        best_val <= cur;
                        best_idx <= idx;
                    end

                    if (idx == NUM_CLASSES - 1) begin
                        // best_* has not seen this last compare yet -> bypass
                        label <= cur_greater ? idx : best_idx;
                        done <= 1;
                        state <= IDLE;
                    end
                    else idx <= idx + 1;
                end
            endcase
        end
    end
endmodule


// Compare-and-select node of the tournament tree. in1 must come from the
// higher class indices: it wins only if strictly greater, so ties keep the
// lower index.
module argmax_node #(
    parameter DATA_WIDTH = 8,
    parameter IDX_WIDTH = 4
)
(
    input wire signed [DATA_WIDTH-1:0] val0,
    input wire [IDX_WIDTH-1:0] idx0,
    input wire signed [DATA_WIDTH-1:0] val1,
    input wire [IDX_WIDTH-1:0] idx1,
    output wire signed [DATA_WIDTH-1:0] val,
    output wire [IDX_WIDTH-1:0] idx
);
    wire take1 = (val1 > val0);
    assign val = take1 ? val1 : val0;
    assign idx = take1 ? idx1 : idx0;
endmodule


// Combinational argmax: balanced tournament tree, $clog2(NUM_CLASSES)
// levels, NUM_CLASSES-1 real comparators, no clock, no handshake. `label`
// is valid as soon as `logits` is. The leaves are padded up to a power of
// two with the most negative value; padding sits at the highest indices, so
// with the strict '>' it can never beat a real class (not even on a tie).
// Requires NUM_CLASSES >= 2.
module argmax_comb #(
    parameter NUM_CLASSES = 10,
    parameter DATA_WIDTH = 8
)
(
    input wire [NUM_CLASSES*DATA_WIDTH-1:0] logits,
    output wire [$clog2(NUM_CLASSES)-1:0] label,
    output wire signed [DATA_WIDTH-1:0] max_val
);
    localparam IDX_WIDTH = $clog2(NUM_CLASSES);
    localparam N2 = 1 << IDX_WIDTH;                       // padded leaf count

    // heap layout: root = 0, children of n are 2n+1 (lower idx) / 2n+2,
    // leaves are N2-1 .. 2*N2-2
    wire signed [DATA_WIDTH-1:0] val [0:2*N2-2];
    wire [IDX_WIDTH-1:0] idx [0:2*N2-2];

    genvar i;
    generate
        for (i = 0; i < N2; i = i + 1) begin : leaf
            if (i < NUM_CLASSES) begin : real_leaf
                assign val[N2-1+i] = logits[i*DATA_WIDTH +: DATA_WIDTH];
            end
            else begin : pad_leaf
                assign val[N2-1+i] = {1'b1, {(DATA_WIDTH-1){1'b0}}};
            end
            assign idx[N2-1+i] = i;
        end

        for (i = 0; i < N2-1; i = i + 1) begin : node
            argmax_node #(
                .DATA_WIDTH(DATA_WIDTH),
                .IDX_WIDTH(IDX_WIDTH)
            ) u (
                .val0(val[2*i+1]), .idx0(idx[2*i+1]),
                .val1(val[2*i+2]), .idx1(idx[2*i+2]),
                .val(val[i]),      .idx(idx[i])
            );
        end
    endgenerate

    assign label = idx[0];
    assign max_val = val[0];
endmodule
