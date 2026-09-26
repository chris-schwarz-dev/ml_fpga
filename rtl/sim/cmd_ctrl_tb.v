// cmd_ctrl_tb.v
//
// Testbench for cmd_ctrl.v, driven directly at the rx_valid/rx_data level
// (uart_rx has its own testbench). Small configuration: NUM_INPUTS = 5,
// STREAM_BASE = 37 (not a power of 2), ADDR_WIDTH = 6, TIMEOUT_CYCLES = 20.
//
// A monitor records every run pulse (with single/stream_sel at that cycle)
// and every image write (address, data, cycle). Checks:
//   - after reset: all outputs 0, nothing happens while idle
//   - 'R' -> exactly one 1-cycle run pulse, the cycle after rx_valid,
//     single = 0, stream_sel = 0
//   - junk bytes (incl. 'r', 'i', 0x00, 0xFF) -> nothing
//   - 'R' and 'I' while busy -> nothing (no run, no writes)
//   - 'I' + 5 bytes -> exactly 5 writes to 37..41 with the byte values, in
//     order; run pulse the cycle after the last write, single = 1,
//     stream_sel = 1; pixel values 'R'/'I' are data, not commands
//   - single / stream_sel stay high after a streamed run until the next
//     'R' is accepted, and 'R' clears them in the same cycle as its run pulse
//   - back-to-back pixel bytes (gap 0) and gaps of TIMEOUT-1 cycles both work
//   - gap of TIMEOUT cycles -> back to idle, no run; the next 'R' works;
//     a full image sent right after exactly TIMEOUT silent cycles is
//     ignored (pins the timeout to the cycle)
//   - reset in the middle of an upload -> outputs 0, idle, next 'I' works
//   - no X on any output
//
// Timing convention: inputs driven with non-blocking assignments right
// after @(posedge clk), outputs sampled at the following negedge.
//
// Run from rtl/sim:
//   iverilog -g2012 -Wall -o cmd_ctrl_tb.vvp cmd_ctrl_tb.v ../src/cmd_ctrl.v
//   vvp cmd_ctrl_tb.vvp

`default_nettype none

module cmd_ctrl_tb;

    localparam NI = 5;
    localparam SB = 37;
    localparam AW = 6;
    localparam TMO = 20;

    reg clk = 0;
    reg rst;
    reg [7:0] rx_data;
    reg rx_valid;
    reg busy;

    wire run, single, stream_sel, img_we;
    wire [AW-1:0] img_wr_addr;
    wire [7:0] img_wr_data;

    always #5 clk = ~clk;

    cmd_ctrl #(.NUM_INPUTS(NI), .STREAM_BASE(SB), .ADDR_WIDTH(AW), .TIMEOUT_CYCLES(TMO)) dut (
        .clk(clk), .rst(rst), .rx_data(rx_data), .rx_valid(rx_valid), .busy(busy),
        .run(run), .single(single), .stream_sel(stream_sel),
        .img_we(img_we), .img_wr_addr(img_wr_addr), .img_wr_data(img_wr_data)
    );

    integer fail_count;
    integer cyc;
    always @(posedge clk) cyc = cyc + 1;

    task err(input [8*48-1:0] msg);
        begin
            fail_count = fail_count + 1;
            $display("FAIL @%0d: %0s", cyc, msg);
        end
    endtask

    // ---------------- monitor
    integer n_run, n_wr;
    integer run_cyc, run_single, run_sel;
    integer wr_cyc [0:63];
    reg [AW-1:0] wr_addr_log [0:63];
    reg [7:0] wr_data_log [0:63];
    reg run_prev;
    always @(negedge clk) begin
        if ((^{run, single, stream_sel, img_we}) === 1'bx) err("X on an output");
        if (img_we === 1'b1 && (^{img_wr_addr, img_wr_data}) === 1'bx) err("X on write port");
        if (run == 1) begin
            if (run_prev == 1) err("run longer than 1 cycle");
            n_run = n_run + 1;
            run_cyc = cyc;
            run_single = single;
            run_sel = stream_sel;
        end
        run_prev = run;
        if (img_we == 1) begin
            if (n_wr < 64) begin
                wr_cyc[n_wr] = cyc;
                wr_addr_log[n_wr] = img_wr_addr;
                wr_data_log[n_wr] = img_wr_data;
            end
            n_wr = n_wr + 1;
        end
    end

    // ---------------- drivers
    integer last_rx_cyc;

    // one byte: rx_valid for one cycle, then gap idle cycles
    task byte_in(input [7:0] d, input integer gap);
        begin
            @(posedge clk);
            rx_data <= d;
            rx_valid <= 1;
            last_rx_cyc = cyc + 1;          // cycle in which the DUT sees it
            @(posedge clk);
            rx_valid <= 0;
            rx_data <= 8'hxx;
            repeat (gap) @(posedge clk);
        end
    endtask

    task idle(input integer n, input [8*40-1:0] what);
        integer r0, w0;
        begin
            r0 = n_run;
            w0 = n_wr;
            repeat (n) @(posedge clk);
            @(negedge clk);
            if (n_run != r0 || n_wr != w0) begin
                err("activity while nothing expected");
                $display("   %0s", what);
            end
        end
    endtask

    // 'R' accepted: one run, next cycle, single/stream_sel low
    task expect_batch_run;
        integer r0;
        begin
            r0 = n_run;
            byte_in(8'h52, 0);
            repeat (2) @(posedge clk);
            @(negedge clk);
            if (n_run != r0 + 1) err("'R' did not give exactly one run");
            else begin
                if (run_cyc != last_rx_cyc + 1) err("run not 1 cycle after 'R'");
                if (run_single !== 0 || run_sel !== 0) err("'R' run not in batch mode");
            end
            if (single !== 0 || stream_sel !== 0) err("single/stream_sel not low after 'R'");
        end
    endtask

    // 'I' + NI bytes with the given gap, expect writes then a streamed run
    reg [7:0] img [0:NI-1];
    task expect_stream(input integer gap);
        integer k, r0, w0;
        begin
            r0 = n_run;
            w0 = n_wr;
            byte_in(8'h49, gap);
            for (k = 0; k < NI; k = k + 1) byte_in(img[k], gap);
            repeat (3) @(posedge clk);
            @(negedge clk);
            if (n_wr != w0 + NI) begin
                err("wrong number of image writes");
                $display("   got %0d expected %0d", n_wr - w0, NI);
            end
            else begin
                for (k = 0; k < NI; k = k + 1) begin
                    if (wr_addr_log[w0 + k] !== SB + k) err("write address wrong");
                    if (wr_data_log[w0 + k] !== img[k]) err("write data wrong");
                end
            end
            if (n_run != r0 + 1) err("'I' upload did not give exactly one run");
            else begin
                if (run_cyc != wr_cyc[w0 + NI - 1] + 1) err("run not 1 cycle after last write");
                if (run_single !== 1 || run_sel !== 1) err("'I' run not in stream mode");
            end
        end
    endtask

    integer i;

    initial begin
        #2000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        fail_count = 0;
        cyc = 0;
        n_run = 0;
        n_wr = 0;
        run_prev = 0;
        rst = 1;
        rx_valid = 0;
        rx_data = 0;
        busy = 0;
        repeat (3) @(posedge clk);
        @(negedge clk);
        if (run !== 0 || single !== 0 || stream_sel !== 0 || img_we !== 0)
            err("outputs not 0 in reset");
        @(posedge clk);
        rst <= 0;

        // --- 1. idle, junk
        idle(30, "idle after reset");
        byte_in(8'h72, 2);                  // 'r'
        byte_in(8'h69, 2);                  // 'i'
        byte_in(8'h00, 2);
        byte_in(8'hFF, 2);
        byte_in(8'hD2, 2);                  // 'R' | 0x80
        idle(TMO * 2, "after junk");

        // --- 2. 'R'
        expect_batch_run;
        idle(20, "after 'R'");

        // --- 3. 'R' and 'I' while busy
        @(posedge clk);
        busy <= 1;
        byte_in(8'h52, 2);
        byte_in(8'h49, 2);
        for (i = 0; i < NI + 2; i = i + 1) byte_in(8'h52, 1);
        idle(TMO * 2, "commands while busy");
        @(posedge clk);
        busy <= 0;
        idle(TMO * 2, "after busy dropped");

        // --- 4. streamed image, pixels include 'R' and 'I', gap 3
        img[0] = 8'h52; img[1] = 8'h49; img[2] = 8'h80; img[3] = 8'h7F; img[4] = 8'h00;
        expect_stream(3);
        if (single !== 1 || stream_sel !== 1) err("stream mode not held after run");
        idle(TMO * 2, "after stream run");
        if (single !== 1 || stream_sel !== 1) err("stream mode dropped while idle");

        // --- 5. 'R' clears stream mode
        expect_batch_run;

        // --- 6. back-to-back bytes (gap 0), then gaps of TMO-2 (still in time:
        // byte_in adds one cycle, so the silence is TMO-1 cycles)
        for (i = 0; i < NI; i = i + 1) img[i] = 8'hA0 + i;
        expect_stream(0);
        for (i = 0; i < NI; i = i + 1) img[i] = 8'h10 * i + 3;
        expect_stream(TMO - 2);
        idle(TMO * 2, "after slow stream");

        // --- 7. timeout: 'I' + 2 bytes, then silence -> no run, then 'R' works
        byte_in(8'h49, 1);
        byte_in(8'h11, 1);
        byte_in(8'h22, 1);
        idle(TMO + 10, "timed-out upload");
        if (n_run != 5) err("timed-out upload ran");
        expect_batch_run;

        // exactly TMO cycles of silence already times out: a full image
        // right after must be ignored (bytes arrive in idle, no writes/run)
        byte_in(8'h49, TMO - 1);
        for (i = 0; i < NI; i = i + 1) byte_in(8'h33, 0);
        idle(TMO * 2, "image after TMO silent cycles");
        expect_batch_run;

        // --- 8. reset in the middle of an upload
        byte_in(8'h49, 1);
        byte_in(8'h44, 1);
        byte_in(8'h55, 1);
        @(posedge clk);
        rst <= 1;
        repeat (2) @(posedge clk);
        @(negedge clk);
        if (run !== 0 || single !== 0 || stream_sel !== 0 || img_we !== 0)
            err("outputs not 0 in reset (mid-upload)");
        @(posedge clk);
        rst <= 0;
        for (i = 0; i < 3; i = i + 1) byte_in(8'h66, 1);   // not pixels any more
        idle(TMO * 2, "after reset mid-upload");
        for (i = 0; i < NI; i = i + 1) img[i] = 8'hC0 + i;
        expect_stream(1);
        expect_batch_run;

        if (fail_count == 0) $display("ALL PASS");
        else $display("%0d failures", fail_count);
        $finish;
    end

endmodule

`default_nettype wire
