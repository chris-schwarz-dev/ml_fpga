// top_tb.v
//
// Full-chip testbench for mnist_accelerator.v: clk_reset_gen + uart_rx +
// sequencer + image_bram + network + result_buffers + cycle_counter +
// dump_ctrl + uart_tx together, driven only through the pins (button, uart
// rx line) and observed only through the pins (uart tx line, leds), like the
// host would.
//
// Two configurations of a parameterised checker (top_chk):
//   NUM_IMAGES = 8 (top_tb_img8.hex) and NUM_IMAGES = 1 (top_tb_img1.hex),
//   CLKS_PER_BIT = 8, POR_CYCLES = 6, DEBOUNCE_CYCLES = 4, network weights =
//   network_tb_{w,b}{1,2,3}.hex.
// The image files / expected labels (top_tb_lab8.hex) come from
// gen_top_tb_hex.py, which computes the labels from the weight files in
// Python (independent of the RTL).
//
// Expected byte stream after a run (see dump_ctrl.v): 0xA5, flags (0), then
// per image, per stage (layer 1..3), 9 bytes LSB first: start_ts (4),
// done_ts (4), data (1: label for the last stage, 0 otherwise).
// Data bytes are compared against the golden labels. The timestamps are
// compared against a reference model in this file that watches the internal
// l_start / l_done_evt / clear signals and counts cycles itself, so the
// whole logging path (cycle_counter, result_buffer, dump_ctrl, uart_tx) is
// checked end to end.
//
// Checks:
//   - after power-on reset: tx line idle high, leds off (all ones), nothing sent
//   - junk bytes ('r', 'X', 0x00, 0xD2, 0xFF) and a 'R' with a bad stop bit
//     do not start a run
//   - 'R' -> exactly one stream, byte for byte as expected (labels, timestamps,
//     count, no extra byte), leds show busy while running / dumping
//   - 'R' sent during the run and during the dump is ignored (stream unchanged)
//   - second run gives an identical log (same labels, same cycle counts):
//     data-independent timing, buffers cleared, image pointer wrapped
//   - per stage the latency (done - start) is identical for all images and
//     equals the network latency (198/132/34) plus a small constant; stages and
//     images are in order; image period is constant; layer 1 of image i
//     overlaps layers 2/3 of image i-1 (v2 M3) but never starts before
//     image i-1 has been handed to layer 2
//   - button reset in the middle of a run: everything stops, nothing is
//     dumped, leds off, the next 'R' gives a correct stream starting at image 0
//   - no X on tx/leds after reset, overflow never set
//   - UART-streamed mode: 'I' + 196 pixels (images from top_tb_img8.hex,
//     independent of the configuration's batch) -> exactly 29 bytes
//     (0xA5, flags, 3 records), label = golden label of that image, per-stage
//     timestamps identical to image 0 of a batch run (same schedule after
//     clear); two different images back to back
//   - 'R' after streamed runs: batch stream identical to the first run
//     (batch images and image pointer untouched by the stream slot)
//   - truncated upload ('I' + 20 bytes, then silence): times out, nothing
//     sent, the next 'R' is correct
//
// With -DTRAINED -DSHIFT1=.. -DSHIFT2=.. -DSHIFT3=.. only one 8-image
// configuration runs, on the compiler's output (files w1.hex.. in the
// working directory, run from rtl/generated): rtl/sim/run_tests.sh trained
//
// Run from rtl/sim (the .hex paths are relative to it):
//   python gen_network_tb_hex.py ; python gen_top_tb_hex.py
//   iverilog -g2012 -Wall -o top_tb.vvp top_tb.v ../src/mnist_accelerator.v ../src/cmd_ctrl.v ../src/clk_reset_gen.v ../src/uart_rx.v ../src/uart_tx.v ../src/sequencer.v ../src/image_bram.v ../src/weight_bram.v ../src/network.v ../src/layer.v ../src/neuron.v ../src/sat_shift.v ../src/relu.v ../src/argmax.v ../src/cycle_counter.v ../src/result_buffer.v ../src/dump_ctrl.v
//   vvp top_tb.vvp

`default_nettype none

module top_chk #(
    parameter NI = 8,
    parameter IMG = "top_tb_img8.hex",
    parameter NAME = "cfg",
    // golden labels + the images used for the UART-streamed tests (always
    // 8 images, independent of NI); the batch itself is IMG
    parameter LAB = "top_tb_lab8.hex",
    parameter IMG_STREAM = "top_tb_img8.hex",
    // network files (rtl/generated/ for the trained model, see TRAINED below)
    parameter W1 = "network_tb_w1.hex", parameter B1 = "network_tb_b1.hex",
    parameter W2 = "network_tb_w2.hex", parameter B2 = "network_tb_b2.hex",
    parameter W3 = "network_tb_w3.hex", parameter B3 = "network_tb_b3.hex",
    parameter SH1 = 12, parameter SH2 = 12, parameter SH3 = 12
)
(
    input wire clk,
    output reg fin,
    output integer errs
);
    localparam CPB = 8;
    localparam BT = CPB * 10;                   // bit time in ns (clk period 10)
    localparam POR = 6;
    localparam DEB = 4;
    localparam N_EXP = 2 + NI * 3 * 9;

    reg btn;
    reg rx_pin;
    wire tx_pin;
    wire [5:0] led;

    mnist_accelerator #(
        .NUM_IMAGES(NI), .TS_WIDTH(32), .DATA_WIDTH(8),
        .POR_CYCLES(POR), .DEBOUNCE_CYCLES(DEB), .CLKS_PER_BIT(CPB),
        .IMAGE_FILE(IMG),
        .WEIGHT_FILE1(W1), .BIAS_FILE1(B1),
        .WEIGHT_FILE2(W2), .BIAS_FILE2(B2),
        .WEIGHT_FILE3(W3), .BIAS_FILE3(B3),
        .SHIFT1(SH1), .SHIFT2(SH2), .SHIFT3(SH3)
    ) dut (
        .clk27(clk), .rst_btn(btn), .uart_rx_pin(rx_pin), .uart_tx_pin(tx_pin), .led(led)
    );

    task err(input [8*48-1:0] msg);
        begin
            errs = errs + 1;
            $display("FAIL [%0s NI=%0d] @%0t: %0s", NAME, NI, $time, msg);
        end
    endtask

    // ---------------- golden labels, images for streaming
    reg [3:0] labmem [0:7];
    reg [7:0] imgmem [0:8*196-1];
    integer n_want;                 // bytes expected in the current stream

    // ---------------- reference model of the timestamp logging
    integer tcnt;
    integer cur_start [0:2];
    integer dnum [0:2];
    integer rec_start [0:3*NI-1];
    integer rec_done [0:3*NI-1];
    integer s;
    always @(posedge clk) begin
        if (dut.rst === 1'b1 || dut.clear === 1'b1) begin
            tcnt = 0;
            for (s = 0; s < 3; s = s + 1) begin
                cur_start[s] = 0;
                dnum[s] = 0;
            end
        end
        else begin
            for (s = 0; s < 3; s = s + 1) begin
                if (dut.l_start[s] === 1'b1) cur_start[s] = tcnt;
                if (dut.l_done_evt[s] === 1'b1) begin
                    if (dnum[s] < NI) begin
                        rec_start[s*NI + dnum[s]] = cur_start[s];
                        rec_done[s*NI + dnum[s]] = tcnt;
                    end
                    dnum[s] = dnum[s] + 1;
                end
            end
            tcnt = tcnt + 1;
        end
    end

    // ---------------- uart receiver model on tx_pin (independent of uart_tx)
    reg [7:0] rxq [0:N_EXP+7];
    integer rx_n;
    reg [7:0] rxv;
    integer rb;
    reg armed;
    always begin : rxb
        @(negedge tx_pin);
        #(BT/2);
        if (tx_pin !== 1'b0) begin
            if (armed) err("false start bit");
        end
        else begin
            for (rb = 0; rb < 8; rb = rb + 1) begin
                #(BT);
                rxv[rb] = tx_pin;
            end
            #(BT);
            if (tx_pin !== 1'b1) err("stop bit low");
            if (rx_n >= n_want) err("extra byte received");
            else rxq[rx_n] = rxv;
            rx_n = rx_n + 1;
        end
    end

    // ---------------- uart transmitter (host -> rx_pin)
    task send_byte(input [7:0] d, input good_stop);
        integer b;
        begin
            rx_pin = 0;
            #(BT);
            for (b = 0; b < 8; b = b + 1) begin
                rx_pin = d[b];
                #(BT);
            end
            rx_pin = good_stop;
            #(BT);
            rx_pin = 1;
            #(BT);
        end
    endtask

    task wait_cycles(input integer n);
        begin repeat (n) @(posedge clk); end
    endtask

    // ---------------- always-on monitors
    always @(negedge clk) begin
        if (armed) begin
            if (tx_pin === 1'bx || tx_pin === 1'bz) err("X on tx");
            if ((^led) === 1'bx) err("X on led");
            if (dut.ovf !== 3'b000) err("overflow set");
            if (led !== ~{3'b000, dut.dump_busy, dut.seq_busy} && led !== ~{3'b000, |dut.ovf, dut.dump_busy, dut.seq_busy})
                err("led does not show busy state");
        end
    end

    // ---------------- expected stream + verification
    reg [7:0] expb [0:N_EXP-1];
    integer n_exp_built;
    integer ref_start [0:3*NI-1];
    integer ref_done [0:3*NI-1];
    reg have_ref;
    integer a, b, c, k, tmp;

    task build_exp;
        integer img, st, q, idx;
        begin
            n_exp_built = 0;
            expb[n_exp_built] = 8'hA5; n_exp_built = n_exp_built + 1;
            expb[n_exp_built] = 8'h00; n_exp_built = n_exp_built + 1;
            for (img = 0; img < NI; img = img + 1)
                for (st = 0; st < 3; st = st + 1) begin
                    idx = st * NI + img;
                    for (q = 0; q < 4; q = q + 1) begin
                        expb[n_exp_built] = rec_start[idx][q*8 +: 8]; n_exp_built = n_exp_built + 1;
                    end
                    for (q = 0; q < 4; q = q + 1) begin
                        expb[n_exp_built] = rec_done[idx][q*8 +: 8]; n_exp_built = n_exp_built + 1;
                    end
                    expb[n_exp_built] = (st == 2) ? {4'b0, labmem[img]} : 8'h00;
                    n_exp_built = n_exp_built + 1;
                end
        end
    endtask

    integer lat0 [0:2];
    integer expect_lat [0:2];
    integer mism;

    task verify(input integer run_id);
        integer img, st, idx, lat;
        begin
            if (rx_n != N_EXP) begin
                err("byte count wrong");
                $display("   received %0d, expected %0d", rx_n, N_EXP);
            end
            for (s = 0; s < 3; s = s + 1)
                if (dnum[s] != NI) err("model: wrong number of done events");
            build_exp;
            mism = 0;
            for (a = 0; a < N_EXP; a = a + 1)
                if (a < rx_n && rxq[a] !== expb[a]) begin
                    if (mism < 4) $display("   byte %0d got %h expected %h", a, rxq[a], expb[a]);
                    mism = mism + 1;
                end
            if (mism != 0) err("stream mismatch");

            // structural timing checks on the model records
            for (st = 0; st < 3; st = st + 1)
                for (img = 0; img < NI; img = img + 1) begin
                    idx = st * NI + img;
                    lat = rec_done[idx] - rec_start[idx];
                    if (img == 0) lat0[st] = lat;
                    if (lat != lat0[st]) err("stage latency differs between images");
                    if (lat < expect_lat[st] || lat > expect_lat[st] + 4) err("stage latency off network latency");
                    if (st > 0 && rec_start[idx] < rec_done[idx - NI]) err("stage started before previous done");
                    if (st == 0 && img > 0 && rec_start[idx] < rec_start[NI + img - 1]) err("image started before previous image reached layer 2");
                    if (st == 1 && img > 0 && rec_start[idx] < rec_done[2*NI + img - 1]) err("layer 2 started before previous image done");
                    if (st == 0 && img > 1 &&
                        rec_start[idx] - rec_start[idx - 1] != rec_start[1] - rec_start[0]) err("image period not constant");
                end
            if (rec_start[0] < 0) err("negative timestamp");

            // determinism across runs
            if (run_id == 0 || have_ref == 0) begin
                for (a = 0; a < 3*NI; a = a + 1) begin
                    ref_start[a] = rec_start[a];
                    ref_done[a] = rec_done[a];
                end
                have_ref = 1;
            end
            else begin
                for (a = 0; a < 3*NI; a = a + 1)
                    if (ref_start[a] != rec_start[a] || ref_done[a] != rec_done[a]) begin
                        err("timestamps differ from first run");
                        a = 3*NI;
                    end
            end
        end
    endtask

    // wait for the full stream, then look for stray bytes / activity
    task wait_stream;
        integer t, limit;
        begin
            limit = n_want * CPB * 14 + NI * 3000 + 30000;
            t = 0;
            while (rx_n < n_want && t < limit) begin
                @(posedge clk);
                t = t + 1;
            end
            if (rx_n < n_want) err("timeout waiting for stream");
            wait_cycles(30 * CPB * 10);
            if (dut.seq_busy !== 1'b0 || dut.dump_busy !== 1'b0) err("still busy after stream");
        end
    endtask

    task wait_high(input integer which, input integer limit);   // 0 seq_busy, 1 dump_busy
        integer t;
        begin
            t = 0;
            while (((which == 0) ? dut.seq_busy : dut.dump_busy) !== 1'b1 && t < limit) begin
                @(posedge clk);
                t = t + 1;
            end
            if (t >= limit) err("timeout waiting for busy");
        end
    endtask

    task check_idle(input integer cycles, input [8*32-1:0] what);
        integer n0, t;
        begin
            n0 = rx_n;
            for (t = 0; t < cycles; t = t + 1) begin
                @(posedge clk);
                if (dut.seq_busy !== 1'b0 || dut.dump_busy !== 1'b0 || tx_pin !== 1'b1) begin
                    err("activity while idle");
                    $display("   %0s", what);
                    t = cycles;
                end
            end
            if (rx_n != n0) err("bytes sent while idle");
            if (led !== 6'b111111) err("leds not off while idle");
        end
    endtask

    // ---------------- UART-streamed mode
    task send_image(input integer k);
        integer p;
        begin
            send_byte(8'h49, 1);
            for (p = 0; p < 196; p = p + 1) send_byte(imgmem[k*196 + p], 1);
        end
    endtask

    // one streamed image k: 29 bytes, golden label, batch-image-0 timestamps
    task stream_and_verify(input integer k);
        integer st, q, idx, ok;
        reg [7:0] e;
        begin
            rx_n = 0;
            n_want = 2 + 3 * 9;
            send_image(k);
            wait_stream;
            if (rx_n != n_want) begin
                err("streamed: byte count wrong");
                $display("   received %0d, expected %0d", rx_n, n_want);
            end
            for (s = 0; s < 3; s = s + 1)
                if (dnum[s] != 1) err("streamed: model saw != 1 image");
            if (rxq[0] !== 8'hA5 || rxq[1] !== 8'h00) err("streamed: header wrong");
            ok = 1;
            for (st = 0; st < 3; st = st + 1) begin
                idx = st * NI;
                for (q = 0; q < 9; q = q + 1) begin
                    if (q < 4)      e = rec_start[idx][q*8 +: 8];
                    else if (q < 8) e = rec_done[idx][(q-4)*8 +: 8];
                    else            e = (st == 2) ? {4'b0, labmem[k]} : 8'h00;
                    if (rxq[2 + st*9 + q] !== e) ok = 0;
                end
                if (rec_start[idx] != ref_start[idx] || rec_done[idx] != ref_done[idx])
                    err("streamed: timestamps differ from batch image 0");
            end
            if (ok == 0) err("streamed: record bytes wrong");
            if (rxq[2 + 2*9 + 8] !== {4'b0, labmem[k]}) begin
                err("streamed: label wrong");
                $display("   image %0d: got %h expected %h", k, rxq[26], labmem[k]);
            end
            n_want = N_EXP;
        end
    endtask

    // ---------------- stimulus
    integer i;
    initial begin
        errs = 0;
        fin = 0;
        armed = 0;
        rx_n = 0;
        n_want = N_EXP;
        have_ref = 0;
        expect_lat[0] = 199;
        expect_lat[1] = 134;
        expect_lat[2] = 35;
        tcnt = 0;
        for (s = 0; s < 3; s = s + 1) begin cur_start[s] = 0; dnum[s] = 0; end
        for (i = 0; i < 3*NI; i = i + 1) begin rec_start[i] = 0; rec_done[i] = 0; end
        btn = 0;
        rx_pin = 1;
        $readmemh(LAB, labmem);
        $readmemh(IMG_STREAM, imgmem);

        // --- 0. power-on reset
        #1;
        if (dut.rst !== 1'b1) err("rst not high at power-on");
        i = 0;
        while (dut.rst !== 1'b0 && i < 200) begin
            @(posedge clk);
            i = i + 1;
        end
        if (dut.rst !== 1'b0) err("rst never released");
        wait_cycles(4);
        armed = 1;

        // --- 1. idle
        check_idle(300, "after power-on");

        // --- 2. junk does not start anything
        send_byte(8'h72, 1);            // 'r'
        send_byte(8'h58, 1);            // 'X'
        send_byte(8'h00, 1);
        send_byte(8'hD2, 1);            // 'R' | 0x80
        send_byte(8'hFF, 1);
        send_byte(8'h52, 0);            // 'R' with a bad stop bit
        check_idle(20 * BT / 10, "after junk");

        // --- 3. plain run
        rx_n = 0;
        send_byte(8'h52, 1);
        wait_high(0, 1000);
        if (led[0] !== 1'b0) err("led[0] not lit while running");
        wait_stream;
        verify(0);
        check_idle(50, "after run 1");

        // --- 4. run with 'R' during the run and during the dump
        rx_n = 0;
        send_byte(8'h52, 1);
        wait_high(0, 1000);
        wait_cycles(300);
        send_byte(8'h52, 1);            // during the run: ignored
        wait_high(1, NI * 3000 + 5000);
        if (led[1] !== 1'b0) err("led[1] not lit while dumping");
        wait_cycles(20 * BT / 10 * 4);
        send_byte(8'h52, 1);            // during the dump: ignored
        wait_stream;
        verify(1);
        check_idle(50, "after run 2");

        // --- 5. reset button in the middle of a run
        rx_n = 0;
        send_byte(8'h52, 1);
        wait_high(0, 1000);
        wait_cycles((NI > 2) ? 1200 : 250);
        @(negedge clk);
        btn = 1;
        wait_cycles(DEB + 6);
        btn = 0;
        wait_cycles(DEB + POR + 20);
        if (dut.rst !== 1'b0) err("rst not released after button");
        check_idle(NI * 3000 + 2000, "after reset mid-run");
        if (rx_n != 0) err("stream sent after aborted run");

        // --- 6. run after the reset: starts again at image 0, correct stream
        rx_n = 0;
        send_byte(8'h52, 1);
        wait_stream;
        verify(2);
        check_idle(50, "after run 3");

        // --- 7. UART-streamed images (two different ones, back to back)
        stream_and_verify(5);
        check_idle(50, "after streamed image 1");
        stream_and_verify(2);
        check_idle(50, "after streamed image 2");

        // --- 8. batch after streaming: unchanged
        rx_n = 0;
        send_byte(8'h52, 1);
        wait_stream;
        verify(3);
        check_idle(50, "after run 4");

        // --- 9. truncated upload times out, nothing sent, 'R' still works
        rx_n = 0;
        send_byte(8'h49, 1);
        for (i = 0; i < 20; i = i + 1) send_byte(imgmem[i], 1);
        check_idle(dut.CMD_TIMEOUT_CYCLES + 500, "after truncated upload");
        if (rx_n != 0) err("reply to truncated upload");
        send_byte(8'h52, 1);
        wait_stream;
        verify(4);
        check_idle(50, "after run 5");

        fin = 1;
    end
endmodule


module top_tb;
    reg clk = 0;
    always #5 clk = ~clk;

    wire f0, f1;
    wire [31:0] e0w, e1w;

`ifdef TRAINED
    // trained model from python -m mnist_fpga.compile: run from rtl/generated
    // (run_tests.sh trained). The RTL labels must equal labels.hex, which
    // reference.py computed, so this ties the trained network to the
    // bit-exact Python model.
    top_chk #(.NI(8), .IMG("images.hex"), .NAME("trained"),
              .LAB("labels.hex"), .IMG_STREAM("images.hex"),
              .W1("w1.hex"), .B1("b1.hex"), .W2("w2.hex"), .B2("b2.hex"),
              .W3("w3.hex"), .B3("b3.hex"),
              .SH1(`SHIFT1), .SH2(`SHIFT2), .SH3(`SHIFT3))
        c0 (.clk(clk), .fin(f0), .errs(e0w));
    assign f1 = 1'b1;
    assign e1w = 0;
`else
    top_chk #(.NI(8), .IMG("top_tb_img8.hex"), .NAME("8img")) c0 (.clk(clk), .fin(f0), .errs(e0w));
    top_chk #(.NI(1), .IMG("top_tb_img1.hex"), .NAME("1img")) c1 (.clk(clk), .fin(f1), .errs(e1w));
`endif

    initial begin
        #200000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        wait (f0 && f1);
        repeat (3) @(posedge clk);
        if (e0w + e1w == 0) $display("ALL PASS");
        else $display("%0d failures", e0w + e1w);
        $finish;
    end
endmodule

`default_nettype wire
