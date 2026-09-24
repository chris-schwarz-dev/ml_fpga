// result_buffer.v
//
// Per-stage timing logger for the bulk UART dump after a run. One instance
// per pipeline stage (layer 1/2/3; plus one for the UART image transfer in
// UART-streamed mode). Each instance records one word per image:
//   {data, done_ts, start_ts}   (start_ts = rightmost TS_WIDTH bits)
// data = classification label for the last layer, 0 elsewhere.
//
// Image index: each instance counts its own done pulses (idx). The pipeline
// keeps images in order, so the k-th done of every stage belongs to image
// k -- no image number has to travel with the data.
//
// Contracts:
// - start_ts/done_ts are `now` (from cycle_counter) as seen on the edge
//   that samples start/done. Every event is captured the same way, so the
//   constant offset cancels in all differences.
// - start and done on the same edge work (v2: finish image i and start
//   image i+1 together): the write uses the OLD start_ts, and start_ts
//   takes the new value on the same edge.
// - Full buffer: further done pulses are not written, overflow is set and
//   held until clear. clear wins over done in the same cycle (no write).
// - done without a preceding start after reset records start_ts = 0.
// - Read port: rd_data = mem[rd_addr] with 1-cycle latency (weight_bram).
//   count = number of valid records (0 .. count-1). Read only after the
//   run -- same-address read/write in one cycle is undefined.

`default_nettype none

module result_buffer #(
    parameter NUM_IMAGES = 50,
    parameter TS_WIDTH = 32,
    parameter DATA_WIDTH = 8,
    // derived, don't override -- header parameter rather than localparam
    // because rd_addr's width needs it (same as weight_bram.v)
    parameter ADDR_WIDTH = (NUM_IMAGES > 1) ? $clog2(NUM_IMAGES) : 1
)
(
    input wire clk,
    input wire rst,
    input wire clear,
    input wire [TS_WIDTH-1:0] now,
    input wire start,
    input wire done,
    input wire [DATA_WIDTH-1:0] data,
    input wire [ADDR_WIDTH-1:0] rd_addr,
    output wire [DATA_WIDTH + 2*TS_WIDTH - 1:0] rd_data,
    output wire [$clog2(NUM_IMAGES+1)-1:0] count,
    output reg overflow
);

    // idx must be able to hold NUM_IMAGES itself (the "full" value),
    // hence NUM_IMAGES+1 -- same reasoning as x_addr in image_bram.v
    reg [$clog2(NUM_IMAGES+1)-1:0] idx;
    reg [TS_WIDTH-1:0] start_ts;

    wire full = (idx == NUM_IMAGES);

    // write path is combinational -- weight_bram registers the write itself.
    // wr_data reads the CURRENT start_ts, i.e. the value from before this
    // edge, which is what makes start + done on the same edge work
    wire we = done && !full && !clear;
    wire [ADDR_WIDTH-1:0] wr_addr = idx[ADDR_WIDTH-1:0];
    wire [DATA_WIDTH + 2*TS_WIDTH - 1:0] wr_data = {data, now, start_ts};

    assign count = idx;

    weight_bram #(.WIDTH(DATA_WIDTH + 2*TS_WIDTH), .DEPTH(NUM_IMAGES)) mem_inst (.clk(clk), .we(we), .wr_addr(wr_addr), .wr_data(wr_data), .rd_addr(rd_addr), .rd_data(rd_data));

    always @(posedge clk) begin
        if (rst==1) begin
            idx <= 0;
            overflow <= 0;
            start_ts <= 0;
        end
        else begin
            if (clear==1) begin
                idx <= 0;
                overflow <= 0;
            end
            else begin
                if (done==1) begin
                    if (full==1) begin
                        overflow <= 1;
                    end
                    else begin
                        idx <= idx + 1;
                    end
                end
            end

            // separate if, not else-if: start and done may share an edge
            if (start==1) begin
                start_ts <= now;
            end
        end
    end

endmodule

`default_nettype wire
