// mnist_accelerator.v
//
// Top level. Instantiates network.v (compiler-generated, see
// rtl/generated/), uart_tx.v/uart_rx.v, image_bram.v, sequencer.v,
// result_buffer.v, cycle_counter.v, dump_ctrl.v, clk_reset_gen.v. Wiring
// only, plus two pieces of glue: the 'R' command decoder that makes the
// `run` pulse, and the LED mapping.
//
// Operation: host sends the byte 'R' (0x52) over UART; the sequencer walks
// the NUM_IMAGES preloaded images through the 3 layers back-to-back, the
// three result_buffers log {data, done_ts, start_ts} per image and stage
// (data = label for the last stage), and when the run is finished dump_ctrl
// sends the whole log over uart_tx (stream format: see dump_ctrl.v).
// 'R' is ignored while a run or a dump is in progress; any other byte, and
// frames with a bad stop bit, are ignored.
//
// Stage i (layer i+1) is rd_data_all[i*REC_W +: REC_W], the order dump_ctrl
// expects.
//
// LEDs (active low): led[0] run in progress, led[1] dump in progress,
// led[2] result buffer overflow, led[5:3] off.

module mnist_accelerator #(
    parameter NUM_IMAGES = 50,
    parameter TS_WIDTH = 32,
    parameter DATA_WIDTH = 8,
    parameter POR_CYCLES = 16,
    parameter DEBOUNCE_CYCLES = 270000,
    parameter CLKS_PER_BIT = 234,
    parameter IMAGE_FILE = "",
    parameter WEIGHT_FILE1 = "",
    parameter WEIGHT_FILE2 = "",
    parameter WEIGHT_FILE3 = "",
    parameter BIAS_FILE1 = "",
    parameter BIAS_FILE2 = "",
    parameter BIAS_FILE3 = ""
)
(
    input wire clk27,
    input wire rst_n_btn,
    input wire uart_rx_pin,
    output wire uart_tx_pin,
    output wire [5:0] led
);
    localparam NUM_LAYERS = 3;
    localparam REC_W = DATA_WIDTH + 2*TS_WIDTH;
    localparam ADDR_WIDTH = (NUM_IMAGES > 1) ? $clog2(NUM_IMAGES) : 1;

    wire clk, rst;

    // sequencer / network / image source
    wire run;
    wire seq_busy;
    wire [NUM_LAYERS-1:0] l_start, l_done, l_done_evt;
    wire next_image, clear, run_done;
    wire [$clog2(196+1)-1:0] x_addr1;
    wire [DATA_WIDTH-1:0] x_in1;
    wire [3:0] label;

    // uart
    wire [7:0] rx_data;
    wire rx_valid;
    wire tx_start, tx_busy;
    wire [7:0] tx_data;

    // logging / dump
    wire [TS_WIDTH-1:0] now;
    wire [ADDR_WIDTH-1:0] dump_addr;
    wire [NUM_LAYERS*REC_W-1:0] rd_data_all;
    wire [NUM_LAYERS-1:0] ovf;
    wire dump_busy;

    clk_reset_gen #(.POR_CYCLES(POR_CYCLES), .DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)) u_crg (
        .clk_in(clk27), .rst_n_btn(rst_n_btn), .clk(clk), .rst(rst)
    );

    uart_rx #(.DATA_WIDTH(8), .CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk(clk), .rst(rst), .rx_pin(uart_rx_pin),
        .rx_busy(), .rx_data(rx_data), .rx_error(), .rx_valid(rx_valid)
    );

    assign run = rx_valid && (rx_data == 8'h52) && !seq_busy && !dump_busy;

    sequencer #(.NUM_IMAGES(NUM_IMAGES), .NUM_LAYERS(NUM_LAYERS)) u_seq (
        .clk(clk), .rst(rst), .run(run), .l_done(l_done),
        .l_start(l_start), .l_done_evt(l_done_evt), .next_image(next_image),
        .clear(clear), .run_done(run_done), .busy(seq_busy), .in_flight()
    );

    image_bram #(.DATA_WIDTH(DATA_WIDTH), .NUM_INPUTS(196), .NUM_IMAGES(NUM_IMAGES),
                 .INIT_FILE(IMAGE_FILE)) u_img (
        .clk(clk), .rst(rst), .next_image(next_image),
        .we(1'b0), .x_addr(x_addr1), .wr_addr({$clog2(196*NUM_IMAGES){1'b0}}),
        .wr_data({DATA_WIDTH{1'b0}}), .x_in(x_in1)
    );

    network #(
        .DATA_WIDTH(DATA_WIDTH),
        .WEIGHT_FILE1(WEIGHT_FILE1), .BIAS_FILE1(BIAS_FILE1),
        .WEIGHT_FILE2(WEIGHT_FILE2), .BIAS_FILE2(BIAS_FILE2),
        .WEIGHT_FILE3(WEIGHT_FILE3), .BIAS_FILE3(BIAS_FILE3)
    ) u_net (
        .clk(clk), .rst(rst), .l_start(l_start), .x_in1(x_in1), .x_addr1(x_addr1),
        .l_done(l_done), .label(label), .stage_data1(), .stage_data2()
    );

    cycle_counter #(.WIDTH(TS_WIDTH)) u_cc (
        .clk(clk), .rst(rst), .clear(clear), .now(now)
    );

    genvar i;
    generate
        for (i = 0; i < NUM_LAYERS; i = i + 1) begin : g_rb
            wire [DATA_WIDTH-1:0] data_i;
            if (i == NUM_LAYERS-1) begin : g_last
                assign data_i = {{(DATA_WIDTH-4){1'b0}}, label};
            end
            else begin : g_other
                assign data_i = {DATA_WIDTH{1'b0}};
            end
            result_buffer #(.NUM_IMAGES(NUM_IMAGES), .TS_WIDTH(TS_WIDTH), .DATA_WIDTH(DATA_WIDTH)) u_rb (
                .clk(clk), .rst(rst), .clear(clear), .now(now),
                .start(l_start[i]), .done(l_done_evt[i]), .data(data_i),
                .rd_addr(dump_addr), .rd_data(rd_data_all[i*REC_W +: REC_W]),
                .count(), .overflow(ovf[i])
            );
        end
    endgenerate

    dump_ctrl #(.NUM_IMAGES(NUM_IMAGES), .NUM_STAGES(NUM_LAYERS), .TS_WIDTH(TS_WIDTH),
                .DATA_WIDTH(DATA_WIDTH)) u_dump (
        .clk(clk), .rst(rst), .dump_start(run_done),
        .rd_data_all(rd_data_all), .overflow_all(ovf), .tx_busy(tx_busy),
        .rd_addr(dump_addr), .tx_start(tx_start), .tx_data(tx_data),
        .dump_busy(dump_busy), .dump_done()
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT), .DATA_WIDTH(8)) u_tx (
        .clk(clk), .rst(rst), .tx_start(tx_start), .tx_data(tx_data),
        .tx_busy(tx_busy), .tx(uart_tx_pin)
    );

    assign led = ~{3'b000, |ovf, dump_busy, seq_busy};

endmodule
