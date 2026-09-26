// image_bram_tb.v
//
// Testbench for image_bram.v. weight_bram_tb.v already covers the raw
// memory ($readmemh, 1-cycle latency, we gating), so this focuses on what
// image_bram adds: image_base, next_image, wrap-around, the rst read-
// address forcing, and raw write addressing. Three instances:
//   - dut:  5 pixels x 3 images (DEPTH=15, not a power of 2, so wrap-
//           around can't happen by accident through address overflow),
//           initialized from image_bram_tb.hex (value = image<<4 | pixel).
//           Checks the x_addr -> x_in contract at full rate, next_image
//           timing, level-sensitivity (held 2 cycles = 2 images), wrap,
//           reset forcing (with x_addr = X), next_image ignored during
//           rst, and a raw write into a different image than the current.
//   - one:  NUM_IMAGES=1 edge case -- next_image must stay on image 0.
//   - big:  real layer-1 size (196 x 50, 14-bit memory address vs 8-bit
//           x_addr). Checks image_base + x_addr isn't truncated: last
//           pixel of last image, then wrap back to image 0.
// Stream slot (dut, test 6): written through the raw port at STREAM_BASE;
// with stream_sel high reads come from it whatever image_base is,
// next_image is ignored, and dropping stream_sel returns to the same batch
// image. Also: the batch wraps at NUM_IMAGES, not into the stream slot
// (test 3 with the extra slot present), and the stream slot at real size
// (big).
//
// Not tested on purpose: read and write to the same address in the same
// cycle -- undefined by weight_bram.v's contract.
//
// Timing convention (same as weight_bram_tb.v): DUT inputs are driven
// with non-blocking assignments right after @(posedge clk), x_in is
// checked at the following negedge.
//
// $readmemh resolves INIT_FILE relative to where vvp is run, so run from
// rtl/sim:
//   iverilog -o image_bram_tb.vvp image_bram_tb.v ../src/image_bram.v ../src/weight_bram.v
//   vvp image_bram_tb.vvp

`default_nettype none

module image_bram_tb;

    localparam DATA_WIDTH = 8;

    localparam NUM_INPUTS = 5;
    localparam NUM_IMAGES = 3;
    localparam DEPTH = NUM_INPUTS * (NUM_IMAGES + 1);     // + stream slot
    localparam ADDR_WIDTH = $clog2(DEPTH);
    localparam STREAM_BASE = NUM_INPUTS * NUM_IMAGES;
    localparam XA_WIDTH = $clog2(NUM_INPUTS + 1);

    localparam O_ADDR_WIDTH = $clog2(NUM_INPUTS * 2);

    localparam BIG_INPUTS = 196;
    localparam BIG_IMAGES = 50;
    localparam BIG_DEPTH = BIG_INPUTS * BIG_IMAGES;          // batch part only
    localparam BIG_ADDR_WIDTH = $clog2(BIG_INPUTS * (BIG_IMAGES + 1));
    localparam BIG_XA_WIDTH = $clog2(BIG_INPUTS + 1);

    // the raw write in test 5 targets image 1 while image 2 is current
    localparam WR_IMG = 1;
    localparam WR_PIX = 3;
    localparam [DATA_WIDTH-1:0] WR_VAL = 8'hA5;

    reg clk;

    reg rst;
    reg next_image;
    reg stream_sel;
    reg we;
    reg [XA_WIDTH-1:0] x_addr;
    reg [ADDR_WIDTH-1:0] wr_addr;
    reg [DATA_WIDTH-1:0] wr_data;
    wire [DATA_WIDTH-1:0] x_in;

    reg o_rst;
    reg o_next;
    reg o_we;
    reg [XA_WIDTH-1:0] o_x_addr;
    reg [O_ADDR_WIDTH-1:0] o_wr_addr;
    reg [DATA_WIDTH-1:0] o_wr_data;
    wire [DATA_WIDTH-1:0] o_x_in;

    reg b_rst;
    reg b_next;
    reg b_sel;
    reg b_we;
    reg [BIG_XA_WIDTH-1:0] b_x_addr;
    reg [BIG_ADDR_WIDTH-1:0] b_wr_addr;
    reg [DATA_WIDTH-1:0] b_wr_data;
    wire [DATA_WIDTH-1:0] b_x_in;

    reg wrote;
    integer i;
    integer fail_count;

    image_bram #(
        .DATA_WIDTH(DATA_WIDTH),
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_IMAGES(NUM_IMAGES),
        .INIT_FILE("image_bram_tb.hex")
    ) dut (
        .clk(clk),
        .rst(rst),
        .next_image(next_image),
        .stream_sel(stream_sel),
        .we(we),
        .x_addr(x_addr),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .x_in(x_in)
    );

    image_bram #(
        .DATA_WIDTH(DATA_WIDTH),
        .NUM_INPUTS(NUM_INPUTS),
        .NUM_IMAGES(1)
    ) one (
        .clk(clk),
        .rst(o_rst),
        .next_image(o_next),
        .stream_sel(1'b0),
        .we(o_we),
        .x_addr(o_x_addr),
        .wr_addr(o_wr_addr),
        .wr_data(o_wr_data),
        .x_in(o_x_in)
    );

    image_bram #(
        .DATA_WIDTH(DATA_WIDTH),
        .NUM_INPUTS(BIG_INPUTS),
        .NUM_IMAGES(BIG_IMAGES)
    ) big (
        .clk(clk),
        .rst(b_rst),
        .next_image(b_next),
        .stream_sel(b_sel),
        .we(b_we),
        .x_addr(b_x_addr),
        .wr_addr(b_wr_addr),
        .wr_data(b_wr_data),
        .x_in(b_x_in)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // safety net -- fails loudly instead of hanging forever
    initial begin
        #2000;
        $display("FAIL: timed out");
        $finish;
    end

    // expected contents of dut: the .hex formula, plus the test-5 write
    // once it has happened
    function [DATA_WIDTH-1:0] exp_px;
        input integer img;
        input integer pix;
        begin
            if (wrote && img == WR_IMG && pix == WR_PIX)
                exp_px = WR_VAL;
            else
                exp_px = img * 16 + pix;
        end
    endfunction

    task check;
        input [8*4-1:0] inst;
        input integer img;
        input integer pix;
        input [DATA_WIDTH-1:0] got;
        input [DATA_WIDTH-1:0] exp;
        begin
            if (got !== exp) begin
                $display("FAIL: %0s image %0d pixel %0d = %h, expected %h (t=%0t)",
                         inst, img, pix, got, exp, $time);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // read every pixel of dut's current image, one new x_addr per cycle
    // (how layer.v drives it), each checked one cycle later. Visit order
    // 0,3,1,4,2 (p*3 mod 5): non-sequential, so a DUT that ignored x_addr
    // and just counted couldn't pass; first and last pixel both covered.
    task sweep;
        input integer img;
        integer p;
        integer prev;
        begin
            for (p = 0; p <= NUM_INPUTS; p = p + 1) begin
                @(posedge clk);
                if (p < NUM_INPUTS) x_addr <= (p * 3) % NUM_INPUTS;
                @(negedge clk);
                if (p >= 1) begin
                    prev = ((p - 1) * 3) % NUM_INPUTS;
                    check("dut", img, prev, x_in, exp_px(img, prev));
                end
            end
        end
    endtask

    // next_image high for n consecutive edges
    task pulse_next;
        input integer n;
        begin
            @(posedge clk);
            next_image <= 1;
            repeat (n) @(posedge clk);
            next_image <= 0;
        end
    endtask

    // same as sweep, for the NUM_IMAGES=1 instance (written as 0x50+pixel)
    task sweep_one;
        integer p;
        begin
            for (p = 0; p <= NUM_INPUTS; p = p + 1) begin
                @(posedge clk);
                if (p < NUM_INPUTS) o_x_addr <= p;
                @(negedge clk);
                if (p >= 1) check("one", 0, p - 1, o_x_in, 8'h50 + p - 1);
            end
        end
    endtask

    // same as sweep, for dut's stream slot (written as 0xE0+pixel); img -1
    task sweep_stream;
        integer p;
        integer prev;
        begin
            for (p = 0; p <= NUM_INPUTS; p = p + 1) begin
                @(posedge clk);
                if (p < NUM_INPUTS) x_addr <= (p * 3) % NUM_INPUTS;
                @(negedge clk);
                if (p >= 1) begin
                    prev = ((p - 1) * 3) % NUM_INPUTS;
                    check("dut", -1, prev, x_in, 8'hE0 + prev);
                end
            end
        end
    endtask

    task read_big;
        input integer img;
        input integer pix;
        input [DATA_WIDTH-1:0] exp;
        begin
            @(posedge clk);
            b_x_addr <= pix;
            @(posedge clk);
            @(negedge clk);
            check("big", img, pix, b_x_in, exp);
        end
    endtask

    initial begin
        fail_count = 0;
        wrote = 0;

        rst = 1;
        next_image = 0;
        stream_sel = 0;
        we = 0;
        x_addr = 0;
        wr_addr = 0;
        wr_data = 0;

        o_rst = 1;
        o_next = 0;
        o_we = 0;
        o_x_addr = 0;
        o_wr_addr = 0;
        o_wr_data = 0;

        b_rst = 1;
        b_next = 0;
        b_sel = 0;
        b_we = 0;
        b_x_addr = 0;
        b_wr_addr = 0;
        b_wr_data = 0;

        repeat (2) @(posedge clk);
        rst <= 0;
        o_rst <= 0;
        b_rst <= 0;

        // ================= dut =================

        // --- 1. x_addr -> x_in contract at full rate, image 0 after reset
        sweep(0);

        // --- 2. next_image timing: the read on the same edge as the pulse
        // still uses the old image_base; the new image is visible one edge
        // later. The sequencer relies on this.
        @(posedge clk);
        x_addr <= 2;
        next_image <= 1;
        @(posedge clk);               // image_base advances on this edge
        next_image <= 0;
        @(negedge clk);
        check("dut", 0, 2, x_in, exp_px(0, 2));
        @(posedge clk);
        @(negedge clk);
        check("dut", 1, 2, x_in, exp_px(1, 2));
        sweep(1);

        // step size is NUM_INPUTS, not 1 (sweep checks every pixel)
        pulse_next(1);
        sweep(2);

        // --- 3. wrap: last image -> image 0
        pulse_next(1);
        sweep(0);

        // --- 2b. next_image is level-sensitive: held 2 edges = 2 images
        pulse_next(2);
        sweep(2);

        // --- 5. raw write while image 2 is current, into image 1:
        // wr_addr must NOT be offset by image_base
        @(posedge clk);
        we <= 1;
        wr_addr <= WR_IMG * NUM_INPUTS + WR_PIX;
        wr_data <= WR_VAL;
        @(posedge clk);               // write happens on this edge
        we <= 0;
        wrote = 1;
        sweep(2);                     // current image untouched

        // --- 4. reset while on image 2, x_addr = X, next_image high.
        // On the reset edge itself image_base is still 10: only the rst
        // forcing of the read address makes this read pixel 0 of image 0.
        @(posedge clk);
        rst <= 1;
        next_image <= 1;
        x_addr <= {XA_WIDTH{1'bx}};
        @(posedge clk);               // reset edge
        @(negedge clk);
        check("dut", 0, 0, x_in, exp_px(0, 0));
        @(posedge clk);               // second reset edge, next_image still high
        @(negedge clk);
        check("dut", 0, 0, x_in, exp_px(0, 0));
        @(posedge clk);
        rst <= 0;
        next_image <= 0;
        sweep(0);                     // next_image during rst was ignored

        // test-5 write landed in image 1 (and only at WR_PIX)
        pulse_next(1);
        sweep(1);

        // --- 6. stream slot
        for (i = 0; i < NUM_INPUTS; i = i + 1) begin
            @(posedge clk);
            we <= 1;
            wr_addr <= STREAM_BASE + i;
            wr_data <= 8'hE0 + i;
        end
        @(posedge clk);
        we <= 0;
        sweep(1);                     // stream_sel low: still batch image 1
        @(posedge clk);
        stream_sel <= 1;
        sweep_stream;                 // reads the slot, not image_base
        pulse_next(2);                // ignored while stream_sel is high
        sweep_stream;
        @(posedge clk);
        stream_sel <= 0;
        sweep(1);                     // back on the same batch image
        pulse_next(1);
        sweep(2);
        pulse_next(1);                // wraps to image 0, not into the slot
        sweep(0);

        // ================= one (NUM_IMAGES=1) =================
        for (i = 0; i < NUM_INPUTS; i = i + 1) begin
            @(posedge clk);
            o_we <= 1;
            o_wr_addr <= i;
            o_wr_data <= 8'h50 + i;
        end
        @(posedge clk);
        o_we <= 0;
        sweep_one;

        @(posedge clk);
        o_next <= 1;
        @(posedge clk);
        o_next <= 0;
        sweep_one;

        @(posedge clk);
        o_next <= 1;
        repeat (3) @(posedge clk);
        o_next <= 0;
        sweep_one;

        // ================= big (196 x 50) =================
        // markers: image 0 pixel 0, image 49 pixel 0, image 49 pixel 195
        @(posedge clk);
        b_we <= 1;
        b_wr_addr <= 0;
        b_wr_data <= 8'h3C;
        @(posedge clk);
        b_wr_addr <= BIG_DEPTH - BIG_INPUTS;
        b_wr_data <= 8'hC3;
        @(posedge clk);
        b_wr_addr <= BIG_DEPTH - 1;
        b_wr_data <= 8'h5A;
        @(posedge clk);
        b_we <= 0;

        read_big(0, 0, 8'h3C);

        // 49 edges of next_image -> image 49 (level-sensitive, see 2b)
        @(posedge clk);
        b_next <= 1;
        repeat (BIG_IMAGES - 1) @(posedge clk);
        b_next <= 0;
        read_big(BIG_IMAGES - 1, 0, 8'hC3);
        read_big(BIG_IMAGES - 1, BIG_INPUTS - 1, 8'h5A);

        // wrap at real size
        @(posedge clk);
        b_next <= 1;
        @(posedge clk);
        b_next <= 0;
        read_big(0, 0, 8'h3C);

        // stream slot at real size: first and last pixel, then back to batch
        @(posedge clk);
        b_we <= 1;
        b_wr_addr <= BIG_DEPTH;
        b_wr_data <= 8'h96;
        @(posedge clk);
        b_wr_addr <= BIG_DEPTH + BIG_INPUTS - 1;
        b_wr_data <= 8'h69;
        @(posedge clk);
        b_we <= 0;
        b_sel <= 1;
        read_big(-1, 0, 8'h96);
        read_big(-1, BIG_INPUTS - 1, 8'h69);
        @(posedge clk);
        b_sel <= 0;
        read_big(0, 0, 8'h3C);

        if (fail_count == 0)
            $display("ALL PASS");

        $finish;
    end

endmodule

`default_nettype wire
