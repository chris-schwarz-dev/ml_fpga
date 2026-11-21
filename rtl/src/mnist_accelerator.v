// mnist_accelerator.v
//
// Top level. Instantiates network.v (compiler-generated, see
// rtl/generated/), uart_tx.v/uart_rx.v, image_bram.v, sequencer.v,
// result_buffer.v, cycle_counter.v, dump_ctrl.v, clk_reset_gen.v. Wiring
// only, plus two pieces of glue: the 'R' command decoder that makes the
// `run` pulse, and the LED mapping.
//
// Operation (host commands decoded by cmd_ctrl.v):
//   'R' (0x52): the sequencer walks the NUM_IMAGES preloaded images through
//     the 3 layers back-to-back, the three result_buffers log {data,
//     done_ts, start_ts} per image and stage (data = label for the last
//     stage), and when the run is finished dump_ctrl sends the whole log
//     over uart_tx (stream format: see dump_ctrl.v).
//   'I' (0x49) + 196 pixel bytes: the image goes into image_bram's stream
//     slot, one image is run from it, and the same dump format is sent for
//     that single image (0xA5, flags, 3 records = 29 bytes). The preloaded
//     batch is not touched.
// Commands are ignored while a run or a dump is in progress; any other
// byte, and frames with a bad stop bit, are ignored.
//
// Clock: 27 MHz board oscillator, or the rPLL when USE_PLL = 1 (see
// clk_reset_gen.v). CLK_HZ is derived from the PLL settings, and the UART
// bit time and debounce time are derived from CLK_HZ, so changing the clock
// is a parameter change only (still override CLKS_PER_BIT/DEBOUNCE_CYCLES
// directly in testbenches).
//
// Stage i (layer i+1) is rd_data_all[i*REC_W +: REC_W], the order dump_ctrl
// expects.
//
// Reset button: rst_btn is the board's S1 key, which reads 1 while
// pressed (Sipeed's examples invert it too); clk_reset_gen takes it
// inverted.
//
// LEDs (active low): led[0] run in progress, led[1] dump in progress,
// led[2] result buffer overflow, led[5:3] off.
// SCOPE_OUT = 1 (docs/scope_plan.md): led[5:3] carry scope signals instead (still active low, so the
// scope sees them inverted): led[3] toggles when an image starts layer 1, led[4] toggles when an image's
// last layer finishes, led[5] is clk / 32 (frequency reference). Together with led[0] (the whole run) they
// give per-image latency, image period and batch time on a scope. Default 0: nothing changes.

module mnist_accelerator #(
    parameter NUM_IMAGES = 50,
    parameter TS_WIDTH = 32,
    parameter DATA_WIDTH = 8,
    parameter POR_CYCLES = 16,
    parameter CLK_IN_HZ = 27_000_000,
    parameter USE_PLL = 0,
    parameter PLL_IDIV_SEL = 2,             // 27 MHz * 11/3 = 99 MHz
    parameter PLL_FBDIV_SEL = 10,
    parameter PLL_ODIV_SEL = 8,
    parameter CLK_HZ = USE_PLL ? CLK_IN_HZ / (PLL_IDIV_SEL + 1) * (PLL_FBDIV_SEL + 1)
                               : CLK_IN_HZ,
    parameter BAUD = 115_200,
    parameter CLKS_PER_BIT = (CLK_HZ + BAUD / 2) / BAUD,       // 27 MHz: 234
    parameter DEBOUNCE_CYCLES = CLK_HZ / 100,                  // 10 ms
    parameter CMD_TIMEOUT_CYCLES = CLKS_PER_BIT * 10 * 20,     // 20 byte times
    parameter IMAGE_FILE = "",
    parameter WEIGHT_FILE1 = "",
    parameter WEIGHT_FILE2 = "",
    parameter WEIGHT_FILE3 = "",
    parameter BIAS_FILE1 = "",
    parameter BIAS_FILE2 = "",
    parameter BIAS_FILE3 = "",
    parameter SHIFT1 = 12,                  // per-layer shifts, see network.v
    parameter SHIFT2 = 12,
    parameter SHIFT3 = 12,
    parameter SCOPE_OUT = 0                 // 1: led[5:3] carry scope signals (see the header comment)
)
(
    input wire clk27,
    input wire rst_btn,              // S1 (pin 88), high while pressed
    input wire uart_rx_pin,
    output wire uart_tx_pin,
    output wire [5:0] led
);
    localparam NUM_LAYERS = 3;
    localparam NUM_INPUTS = 196;
    localparam REC_W = DATA_WIDTH + 2*TS_WIDTH;
    localparam ADDR_WIDTH = (NUM_IMAGES > 1) ? $clog2(NUM_IMAGES) : 1;
    // image_bram's derived parameters (batch + stream slot)
    localparam STREAM_BASE = NUM_INPUTS * NUM_IMAGES;
    localparam IMG_AW = $clog2(NUM_INPUTS * (NUM_IMAGES + 1));

    wire clk, rst;

    // commands / sequencer / network / image source
    wire run, single, stream_sel;
    wire img_we;
    wire [IMG_AW-1:0] img_wr_addr;
    wire [7:0] img_wr_data;
    wire seq_busy;
    wire [NUM_LAYERS-1:0] l_start, l_done, l_done_evt;
    wire [1:0] active_layer;
    wire bank_a, bank_b;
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
    // images in the dump: 1 for a streamed run, the batch otherwise
    wire [ADDR_WIDTH:0] dump_count = single ? 1 : NUM_IMAGES;

    clk_reset_gen #(
        .POR_CYCLES(POR_CYCLES), .DEBOUNCE_CYCLES(DEBOUNCE_CYCLES),
        .USE_PLL(USE_PLL), .IDIV_SEL(PLL_IDIV_SEL), .FBDIV_SEL(PLL_FBDIV_SEL),
        .ODIV_SEL(PLL_ODIV_SEL)
    ) u_crg (
        .clk_in(clk27), .rst_n_btn(~rst_btn), .clk(clk), .rst(rst)
    );

    uart_rx #(.DATA_WIDTH(8), .CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk(clk), .rst(rst), .rx_pin(uart_rx_pin),
        .rx_busy(), .rx_data(rx_data), .rx_error(), .rx_valid(rx_valid)
    );

    // run_done is in busy too: it's high in the one cycle where the
    // sequencer is already idle but dump_ctrl hasn't raised dump_busy yet,
    // and a command accepted there would start a run under the dump
    cmd_ctrl #(
        .NUM_INPUTS(NUM_INPUTS), .STREAM_BASE(STREAM_BASE), .ADDR_WIDTH(IMG_AW),
        .TIMEOUT_CYCLES(CMD_TIMEOUT_CYCLES)
    ) u_cmd (
        .clk(clk), .rst(rst), .rx_data(rx_data), .rx_valid(rx_valid),
        .busy(seq_busy | dump_busy | run_done),
        .run(run), .single(single), .stream_sel(stream_sel),
        .img_we(img_we), .img_wr_addr(img_wr_addr), .img_wr_data(img_wr_data)
    );

    sequencer #(.NUM_IMAGES(NUM_IMAGES), .NUM_LAYERS(NUM_LAYERS)) u_seq (
        .clk(clk), .rst(rst), .run(run), .single(single), .l_done(l_done),
        .l_start(l_start), .active_layer(active_layer), .bank_a(bank_a), .bank_b(bank_b), .l_done_evt(l_done_evt), .next_image(next_image),
        .clear(clear), .run_done(run_done), .busy(seq_busy), .in_flight()
    );

    image_bram #(.DATA_WIDTH(DATA_WIDTH), .NUM_INPUTS(NUM_INPUTS), .NUM_IMAGES(NUM_IMAGES),
                 .INIT_FILE(IMAGE_FILE)) u_img (
        .clk(clk), .rst(rst), .next_image(next_image), .stream_sel(stream_sel),
        .we(img_we), .x_addr(x_addr1), .wr_addr(img_wr_addr),
        .wr_data(img_wr_data), .x_in(x_in1)
    );

    network #(
        .DATA_WIDTH(DATA_WIDTH),
        .WEIGHT_FILE1(WEIGHT_FILE1), .BIAS_FILE1(BIAS_FILE1),
        .WEIGHT_FILE2(WEIGHT_FILE2), .BIAS_FILE2(BIAS_FILE2),
        .WEIGHT_FILE3(WEIGHT_FILE3), .BIAS_FILE3(BIAS_FILE3),
        .SHIFT1(SHIFT1), .SHIFT2(SHIFT2), .SHIFT3(SHIFT3)
    ) u_net (
        .clk(clk), .rst(rst), .active_layer(active_layer), .wr_bank(bank_a), .rd_bank(bank_b), .l_start(l_start), .x_in1(x_in1), .x_addr1(x_addr1),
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
        .dump_count(dump_count),
        .rd_data_all(rd_data_all), .overflow_all(ovf), .tx_busy(tx_busy),
        .rd_addr(dump_addr), .tx_start(tx_start), .tx_data(tx_data),
        .dump_busy(dump_busy), .dump_done()
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT), .DATA_WIDTH(8)) u_tx (
        .clk(clk), .rst(rst), .tx_start(tx_start), .tx_data(tx_data),
        .tx_busy(tx_busy), .tx(uart_tx_pin)
    );

    reg       img_start_tog, img_done_tog;
    reg [4:0] clk_div;
    always @(posedge clk) begin
        if (rst) begin
            img_start_tog <= 0;
            img_done_tog <= 0;
            clk_div <= 0;
        end
        else begin
            clk_div <= clk_div + 1'b1;
            if (l_start[0])                 img_start_tog <= ~img_start_tog;
            if (l_done_evt[NUM_LAYERS-1])   img_done_tog  <= ~img_done_tog;
        end
    end
    wire [2:0] scope = SCOPE_OUT ? {clk_div[4], img_done_tog, img_start_tog} : 3'b000;
    assign led = ~{scope, |ovf, dump_busy, seq_busy};

endmodule
