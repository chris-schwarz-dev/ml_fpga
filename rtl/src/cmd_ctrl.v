// cmd_ctrl.v
//
// Host command decoder on the uart_rx byte stream (design.md §12: BRAM-loop
// vs UART-streamed benchmark).
//
//   'R' (0x52)                 batch run: run the NUM_IMAGES preloaded images
//                              (single = 0, stream_sel = 0)
//   'I' (0x49) + NUM_INPUTS    streamed run: the pixel bytes (signed int8,
//     pixel bytes              raw) are written to image_bram's stream slot
//                              (STREAM_BASE + i), then one image is run from
//                              it (single = 1, stream_sel = 1)
//   anything else              ignored
//
// Commands are only accepted while busy is low (busy = sequencer busy, dump
// busy, or the run_done cycle between them). Pixel bytes are data, never
// commands, so 'R' inside an image is just pixel value 0x52.
//
// single / stream_sel are levels: set with the run pulse and held until the
// next accepted command, so the sequencer, image_bram and the dump (count 1
// vs NUM_IMAGES) all see the mode of the run in progress.
//
// Timeout: if the host stops sending mid-image, no pixel byte for
// TIMEOUT_CYCLES cycles returns to idle without running (the partial image
// stays in the stream slot, harmless). Default: 20 byte times.
//
// The run pulse comes one cycle after the last pixel write, so that write
// has reached the memory before layer 1 reads anything.

`default_nettype none

module cmd_ctrl #(
    parameter NUM_INPUTS = 196,
    parameter STREAM_BASE = 196 * 50,
    parameter ADDR_WIDTH = 14,              // image_bram's wr_addr width
    parameter TIMEOUT_CYCLES = 234 * 10 * 20
)
(
    input wire clk,
    input wire rst,
    input wire [7:0] rx_data,
    input wire rx_valid,
    input wire busy,

    output reg run,
    output reg single,
    output reg stream_sel,
    output reg img_we,
    output reg [ADDR_WIDTH-1:0] img_wr_addr,
    output reg [7:0] img_wr_data
);

    localparam CMD_RUN = 8'h52;             // 'R'
    localparam CMD_IMAGE = 8'h49;           // 'I'

    localparam IDLE = 2'd0, LOAD = 2'd1, GO = 2'd2;

    reg [1:0] state;
    reg [$clog2(NUM_INPUTS+1)-1:0] pix;
    reg [$clog2(TIMEOUT_CYCLES)-1:0] tmo;

    always @(posedge clk) begin
        if (rst == 1) begin
            state <= IDLE;
            run <= 0;
            single <= 0;
            stream_sel <= 0;
            img_we <= 0;
            img_wr_addr <= 0;
            img_wr_data <= 0;
            pix <= 0;
            tmo <= 0;
        end
        else begin
            run <= 0;
            img_we <= 0;

            case (state)
                IDLE: begin
                    if (rx_valid == 1 && busy == 0) begin
                        if (rx_data == CMD_RUN) begin
                            single <= 0;
                            stream_sel <= 0;
                            run <= 1;
                        end
                        else if (rx_data == CMD_IMAGE) begin
                            pix <= 0;
                            tmo <= 0;
                            state <= LOAD;
                        end
                    end
                end

                LOAD: begin
                    if (rx_valid == 1) begin
                        img_we <= 1;
                        img_wr_addr <= STREAM_BASE + pix;
                        img_wr_data <= rx_data;
                        tmo <= 0;
                        if (pix == NUM_INPUTS - 1) state <= GO;
                        else pix <= pix + 1;
                    end
                    else if (tmo == TIMEOUT_CYCLES - 1) begin
                        state <= IDLE;
                    end
                    else begin
                        tmo <= tmo + 1;
                    end
                end

                GO: begin
                    // last pixel write lands on this edge
                    single <= 1;
                    stream_sel <= 1;
                    run <= 1;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
