// dump_ctrl.v
//
// After a run, serialises every record of the stage result_buffers over
// uart_tx. Stream (v1):
//   0xA5, FLAGS ({pad, overflow_all}),
//   then for img = 0..NUM_IMAGES-1, stage = 0..NUM_STAGES-1:
//     REC_BYTES bytes of that stage's record, LSB first
//     (start_ts, done_ts, data -- rd_data = {data, done_ts, start_ts})
// dump_count (sampled at dump_start) is how many images to send: NUM_IMAGES
// for a batch run, 1 for a UART-streamed single image. 0 or > NUM_IMAGES
// is treated as NUM_IMAGES.
// One rd_addr is shared by all buffers; it only changes between images, so
// rd_data_all is stable while an image is being sent (no latch needed).
// uart_tx handshake: tx_busy rises one cycle after tx_start, so a byte is
// only finished once tx_busy has gone high AND low again (WAIT_BUSY/WAIT_IDLE).

module dump_ctrl #(
    parameter NUM_IMAGES = 50,
    parameter NUM_STAGES = 3,
    parameter TS_WIDTH = 32,
    parameter DATA_WIDTH = 8,
    // derived, don't override -- header parameter because the port list needs it
    parameter ADDR_WIDTH = (NUM_IMAGES > 1) ? $clog2(NUM_IMAGES) : 1
)

(
    input wire clk,
    input wire rst,
    input wire dump_start,
    input wire [ADDR_WIDTH:0] dump_count,
    input wire [NUM_STAGES*(DATA_WIDTH+ 2* TS_WIDTH)-1:0] rd_data_all,
    input wire [NUM_STAGES-1:0] overflow_all,
    input wire tx_busy,

    output reg [ADDR_WIDTH-1:0] rd_addr,
    output reg tx_start,
    output reg [7:0] tx_data,
    output wire dump_busy,
    output reg dump_done
);

    localparam REC_W = DATA_WIDTH+ 2* TS_WIDTH;
    localparam REC_BYTES = REC_W / 8;

    localparam IDLE = 3'd0, SEND_SYNC = 3'd1, SEND_FLAGS = 3'd2, ADDR = 3'd3, SEND = 3'd4, WAIT_BUSY = 3'd5, WAIT_IDLE = 3'd6;
    localparam P_SYNC = 2'd0, P_FLAGS = 2'd1, P_DATA = 2'd2;

    reg [2:0] state;
    reg [1:0] phase;
    reg [$clog2(NUM_STAGES+1)-1:0] stage;
    reg [$clog2(REC_BYTES+1)-1:0] byte_cnt;
    reg [ADDR_WIDTH:0] last_addr;

    wire [7:0] byte_out = rd_data_all[stage*REC_W + byte_cnt*8 +: 8];

    assign dump_busy = (state != IDLE);

    always @(posedge clk) begin
        if (rst==1) begin
            state <= IDLE;
            phase <= P_SYNC;
            tx_start <= 0;
            dump_done <= 0;
            stage <= 0;
            byte_cnt <= 0;
            rd_addr <= 0;
            tx_data <= 0;
            last_addr <= NUM_IMAGES - 1;
        end
        else begin
            tx_start <= 0;
            dump_done <= 0;
            case (state)
                IDLE : begin
                    if (dump_start==1) begin
                        last_addr <= (dump_count == 0 || dump_count > NUM_IMAGES)
                                   ? NUM_IMAGES - 1 : dump_count - 1;
                        stage <= 0;
                        byte_cnt <= 0;
                        rd_addr <= 0;
                        state <= SEND_SYNC;
                    end
                end
                SEND_SYNC : begin
                    if (~tx_busy) begin
                        tx_data <= 8'hA5;
                        tx_start <= 1;
                        phase <= P_SYNC;
                        state <= WAIT_BUSY;
                    end
                end
                SEND_FLAGS : begin
                    if (~tx_busy) begin
                        tx_data <= {{(8-NUM_STAGES){1'b0}}, overflow_all};
                        tx_start <= 1;
                        phase <= P_FLAGS;
                        state <= WAIT_BUSY;
                    end
                end
                ADDR : begin
                    // absorbs the 1-cycle read latency after rd_addr changed
                    state <= SEND;
                end
                SEND : begin
                    if (~tx_busy) begin
                        tx_data <= byte_out;
                        tx_start <= 1;
                        phase <= P_DATA;
                        state <= WAIT_BUSY;
                    end
                end
                WAIT_BUSY : begin
                    if (tx_busy) state <= WAIT_IDLE;
                end
                WAIT_IDLE : begin
                    if (~tx_busy) begin
                        case (phase)
                            P_SYNC:
                                state <= SEND_FLAGS;
                            P_FLAGS:
                                state <= ADDR;
                            default: begin          // P_DATA
                                if (byte_cnt != REC_BYTES-1) begin
                                    byte_cnt <= byte_cnt + 1;
                                    state <= SEND;
                                end
                                else begin
                                    byte_cnt <= 0;
                                    if (stage != NUM_STAGES-1) begin
                                        stage <= stage + 1;
                                        state <= SEND;
                                    end
                                    else begin
                                        stage <= 0;
                                        if (rd_addr != last_addr) begin
                                            rd_addr <= rd_addr + 1;
                                            state <= ADDR;
                                        end
                                        else begin
                                            dump_done <= 1;
                                            state <= IDLE;
                                        end
                                    end
                                end
                            end
                        endcase
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end

endmodule
