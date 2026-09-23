// image_bram.v
//
// $readmemh-initialized memory holding the preloaded test-image batch
// (10-100 downsampled images, exported by the compiler), also writable
// (we/wr_addr/wr_data) so an image can be streamed in over UART instead.
// One pixel per word: layer 1 consumes one broadcast x_in per cycle.
//
// Contracts:
// - x_in is mem[image_base + x_addr] with 1-cycle registered-read latency,
//   exactly what layer.v's x_addr requires. Read address is forced to 0
//   during rst, since layer 1 consumes pixel 0 on the first edge after rst
//   (image_base is still X/stale on the reset edge itself).
// - next_image advances to the next image (wrapping after the last one).
//   Only pulse it while layer 1 is idle -- changing image_base mid-image
//   would mix pixels from two images.
// - wr_addr is a raw address into the whole memory (all NUM_IMAGES
//   images), not an in-image pixel index.

`default_nettype none

module image_bram #(
    parameter DATA_WIDTH = 8,
    parameter NUM_INPUTS = 196,
    parameter NUM_IMAGES = 50,
    parameter INIT_FILE = "",
    // derived, don't override -- header parameter rather than localparam
    // because wr_addr's width needs it (same as weight_bram.v)
    parameter ADDR_WIDTH = (NUM_INPUTS * NUM_IMAGES > 1) ? $clog2(NUM_INPUTS * NUM_IMAGES) : 1
) (
    input wire clk,
    input wire rst,
    input wire next_image,
    input wire we,
    input wire [$clog2(NUM_INPUTS+1)-1:0] x_addr,
    input wire [ADDR_WIDTH-1:0] wr_addr,
    input wire [DATA_WIDTH-1:0] wr_data,
    output wire [DATA_WIDTH-1:0] x_in
);

    localparam DEPTH = NUM_INPUTS * NUM_IMAGES;

    reg [ADDR_WIDTH-1:0] image_base;
    wire [ADDR_WIDTH-1:0] rd_addr = (rst == 1) ? 0 : image_base + x_addr;

    weight_bram #(.WIDTH(DATA_WIDTH), .DEPTH(DEPTH), .INIT_FILE(INIT_FILE)) mem_inst (.clk(clk), .we(we), .wr_addr(wr_addr), .wr_data(wr_data), .rd_addr(rd_addr), .rd_data(x_in));

    always @(posedge clk) begin

        if (rst==1) begin

            image_base <=0;
        end
        else begin
            if (next_image==1) begin
                if (image_base == DEPTH - NUM_INPUTS) image_base <= 0;
                else image_base <= image_base + NUM_INPUTS;
            end

        end
    end

endmodule

`default_nettype wire
