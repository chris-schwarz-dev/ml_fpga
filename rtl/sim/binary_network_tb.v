// binary_network_tb.v
//
// Testbench for binary_network.v: random +-1 weights/biases in
// binary_network_tb_{w,b}{1,2,3}.{bw,hex} (gen_binary_network_tb_hex.py).
//
// The golden model lives in this file: it reads the same files into its
// own arrays with the documented bit convention (binary_layer.v: bit j
// of a weight row is input j; $readmemb's leftmost char is the MSB, so
// the files store input NUM_INPUTS-1 first) and computes
// sat_shift(sum(+-x) + b), ReLU, argmax with plain integer arithmetic --
// nothing shared with binary_layer.v/binary_neuron.v/sum_tree.v.
//
// Unlike network_tb.v (which plays a start/done sequencer), this DUT has
// no handshake: a whole image is presented on x_in1 every clock. Latency
// from "x_in1 = image k" to "label reflects image k" is 2 clocks, not 3,
// even though there are 3 register stages (one per layer) -- the first
// stage's input (x_in1) is combinational, not itself registered, so by
// the time label is read after the 2nd clock following image k's
// application, the pipe has only needed 2 *additional* edges to drain
// through layers 2 and 3. (Traced by hand below for k=0: apply image0,
// edge0 -> l1_out=f1(image0); edge1 -> l2_out=f2(f1(image0)); edge2 ->
// l3_out=f3(f2(f1(image0))) = full result for image0. Two edges after
// the one that captured it.)
//
// The test streams NIMG images back-to-back with no gaps and checks
// that a new, correct label appears every single clock once the
// pipeline fills -- the actual claim under test (docs/design.md §15: 1
// image/clock steady-state throughput).
//
// Run from rtl/sim:
//   iverilog -g2012 -Wall -o binary_network_tb.vvp binary_network_tb.v \
//     ../src/binary_network.v ../src/binary_layer.v ../src/binary_neuron.v \
//     ../src/sum_tree.v ../src/sat_shift.v ../src/argmax.v
//   vvp binary_network_tb.vvp

`default_nettype none

module binary_network_tb;
    localparam NIMG = 64;
    localparam LATENCY = 2;

    reg clk = 0;
    reg rst;
    reg signed [8*196-1:0] x_in1;
    wire [3:0] label;

    always #5 clk = ~clk;

    // SHIFT=6 here, not the design-realistic 12 -- see
    // gen_binary_network_tb_hex.py's header for why (binary +-1 weights
    // carry far less signal per term than full-range weights, so a
    // shift/bias scale tuned for the latter saturates every image to
    // the same label here; this is a test-vector-diversity shift, not a
    // quantization-accuracy claim).
    binary_network #(
        .SHIFT1(6), .SHIFT2(6), .SHIFT3(6),
        .WEIGHT_FILE1("binary_network_tb_w1.bw"), .BIAS_FILE1("binary_network_tb_b1.hex"),
        .WEIGHT_FILE2("binary_network_tb_w2.bw"), .BIAS_FILE2("binary_network_tb_b2.hex"),
        .WEIGHT_FILE3("binary_network_tb_w3.bw"), .BIAS_FILE3("binary_network_tb_b3.hex")
    ) dut (.clk(clk), .rst(rst), .x_in1(x_in1), .label(label));

    integer fail_count;
    task err(input [8*40-1:0] msg);
        begin
            fail_count = fail_count + 1;
            $display("FAIL @%0t: %0s", $time, msg);
        end
    endtask

    // ---------------- golden model storage (independent file reads)
    reg [195:0] w1mem [0:63];
    reg [63:0]  w2mem [0:31];
    reg [31:0]  w3mem [0:9];
    reg [23:0]  b1mem [0:63];
    reg [23:0]  b2mem [0:31];
    reg [23:0]  b3mem [0:9];

    integer g1 [0:63];
    integer g2 [0:31];
    integer g3 [0:9];
    integer g_label [0:NIMG-1];

    reg [7:0] imgmem [0:NIMG*196-1];
    reg [8*196-1:0] imgbus [0:NIMG-1];

    function integer satr(input integer v);
        integer t;
        begin
            t = v >>> 6;  // must match SHIFT1/2/3 passed to the DUT above
            if (t > 127) t = 127;
            if (t < -128) t = -128;
            satr = t;
        end
    endfunction

    function integer px(input integer img, input integer j);
        begin
            px = $signed(imgmem[img*196 + j]);
        end
    endfunction

    task compute_golden(input integer img);
        integer n, j, acc, term;
        begin
            for (n = 0; n < 64; n = n + 1) begin
                acc = $signed(b1mem[n]);
                for (j = 0; j < 196; j = j + 1) begin
                    term = px(img, j);
                    if (w1mem[n][j]) term = -term;
                    acc = acc + term;
                end
                g1[n] = satr(acc);
                if (g1[n] < 0) g1[n] = 0;
            end
            for (n = 0; n < 32; n = n + 1) begin
                acc = $signed(b2mem[n]);
                for (j = 0; j < 64; j = j + 1) begin
                    term = g1[j];
                    if (w2mem[n][j]) term = -term;
                    acc = acc + term;
                end
                g2[n] = satr(acc);
                if (g2[n] < 0) g2[n] = 0;
            end
            for (n = 0; n < 10; n = n + 1) begin
                acc = $signed(b3mem[n]);
                for (j = 0; j < 32; j = j + 1) begin
                    term = g2[j];
                    if (w3mem[n][j]) term = -term;
                    acc = acc + term;
                end
                g3[n] = satr(acc);
            end
            g_label[img] = 0;
            for (n = 1; n < 10; n = n + 1)
                if (g3[n] > g3[g_label[img]]) g_label[img] = n;
        end
    endtask

    integer ii, jj, seed, t;
    integer distinct_cnt;
    reg seen_label [0:9];

    initial begin
        #200000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        fail_count = 0;
        seed = 4242;
        rst = 1;
        x_in1 = 0;

        $readmemb("binary_network_tb_w1.bw", w1mem);
        $readmemb("binary_network_tb_w2.bw", w2mem);
        $readmemb("binary_network_tb_w3.bw", w3mem);
        $readmemh("binary_network_tb_b1.hex", b1mem);
        $readmemh("binary_network_tb_b2.hex", b2mem);
        $readmemh("binary_network_tb_b3.hex", b3mem);
        if ((^w1mem[0]) === 1'bx || (^w2mem[31]) === 1'bx || (^w3mem[9]) === 1'bx ||
            (^b1mem[0]) === 1'bx || (^b2mem[31]) === 1'bx || (^b3mem[9]) === 1'bx)
            err("hex/bw files not loaded");

        // directed + random images, same style as network_tb.v
        for (ii = 0; ii < NIMG; ii = ii + 1)
            for (jj = 0; jj < 196; jj = jj + 1) begin
                case (ii)
                    0: imgmem[ii*196+jj] = 8'd0;
                    1: imgmem[ii*196+jj] = 8'd127;
                    2: imgmem[ii*196+jj] = 8'h80;
                    3: imgmem[ii*196+jj] = (jj & 1) ? 8'h80 : 8'd127;
                    4: imgmem[ii*196+jj] = jj - 98;
                    default: imgmem[ii*196+jj] = $random(seed);
                endcase
            end
        for (ii = 0; ii < NIMG; ii = ii + 1) begin
            imgbus[ii] = 0;
            for (jj = 0; jj < 196; jj = jj + 1)
                imgbus[ii][jj*8 +: 8] = imgmem[ii*196+jj];
            compute_golden(ii);
        end

        repeat (3) @(posedge clk);
        rst <= 0;
        // no extra @(posedge clk) here: the loop below sets x_in1 =
        // imgbus[0] and the very next edge must be the first one with
        // rst already low, or an implicit all-zero "image -1" gets
        // registered a cycle early and shifts every label check by one.

        // --- stream all NIMG images back-to-back, no gaps: the
        // throughput claim under test. x_in1 is set (blocking) before
        // each posedge, so it is the value that edge's registers sample.
        for (t = 0; t < NIMG + LATENCY; t = t + 1) begin
            x_in1 = (t < NIMG) ? imgbus[t] : {8*196{1'b0}};
            @(posedge clk);
            // settle past the layer registers' NBA updates before
            // sampling -- reading label right after @(posedge clk), in
            // the same active region as the layers' "out <= stage" NBAs,
            // races them and sees the PRE-edge value, making the DUT
            // look like it needs one extra cycle of latency than it
            // actually does.
            #1;
            if (t >= LATENCY && (t - LATENCY) < NIMG) begin
                if ((^label) === 1'bx) err("label is X during steady streaming");
                else if (label !== g_label[t - LATENCY][3:0])
                    err("streamed label wrong");
            end
        end

        for (ii = 0; ii < 10; ii = ii + 1) seen_label[ii] = 0;
        for (ii = 0; ii < NIMG; ii = ii + 1) seen_label[g_label[ii]] = 1;
        distinct_cnt = 0;
        for (ii = 0; ii < 10; ii = ii + 1) distinct_cnt = distinct_cnt + seen_label[ii];
        $display("distinct golden labels: %0d", distinct_cnt);
        if (distinct_cnt < 3) err("test vectors too weak (few labels)");

        if (fail_count == 0) $display("ALL PASS");
        else $display("%0d failures", fail_count);
        $finish;
    end
endmodule

`default_nettype wire
