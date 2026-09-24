// argmax_tb.v
//
// Testbench for argmax.v: the sequential `argmax` and the combinational
// `argmax_comb` (tournament tree). Both DUTs get the same logits and are
// checked against a behavioural reference (signed, strict '>' => lowest
// index wins a tie).
//
// The checker is a parameterised module (argmax_chk) that is instantiated
// for three configurations, so the padding of the tree and the index widths
// are exercised: (10,8) the real one, (5,4) padded 5->8, (2,8) minimum.
//
// Stimulus per configuration:
//   - directed: max at every index, all equal (-128 / 0 / 127), all negative,
//     ties between first and last, negative vs positive (-3 vs 5),
//     ties at the maximum with different index pairs
//   - 3000 random vectors in 4 flavours (full range, clustered near the most
//     negative value, only {0,1} = many ties, all most-negative)
// Sequential module extras (checked with a negedge monitor):
//   - done exactly one cycle, exactly NUM_CLASSES-1 edges after the start edge
//   - start ignored while scanning, back-to-back start right after done
//   - no done without start (idle), reset mid-scan -> idle, next run correct
//
// The sequential module reads `logits` live, so logits are held stable for
// the whole scan (that is the contract at the top level: layer_out is stable
// after layer_done).
//
// Timing convention: inputs driven with non-blocking assignments after
// @(posedge clk), outputs checked at negedge (comb: #1 after the change).
//
// Run from rtl/sim:
//   iverilog -g2012 -Wall -o argmax_tb.vvp argmax_tb.v ../src/argmax.v
//   vvp argmax_tb.vvp

`default_nettype none

module argmax_chk #(
    parameter N = 10,
    parameter W = 8,
    parameter NAME = "cfg"
)
(
    input wire clk,
    output reg fin,
    output integer errs
);
    localparam IW = $clog2(N);

    reg rst;
    reg start;
    reg [N*W-1:0] lg;
    wire [IW-1:0] ls;
    wire done;
    wire [IW-1:0] lc;
    wire signed [W-1:0] mv;

    argmax #(.NUM_CLASSES(N), .DATA_WIDTH(W)) seq (
        .clk(clk), .rst(rst), .start(start), .logits(lg), .label(ls), .done(done)
    );

    argmax_comb #(.NUM_CLASSES(N), .DATA_WIDTH(W)) comb (
        .logits(lg), .label(lc), .max_val(mv)
    );

    // ---------------- reference
    integer ref_i;
    reg signed [W-1:0] ref_v;
    reg signed [W-1:0] tmp;
    integer i;

    task calc_ref;
        begin
            ref_v = lg[0 +: W];
            ref_i = 0;
            for (i = 1; i < N; i = i + 1) begin
                tmp = lg[i*W +: W];
                if (tmp > ref_v) begin
                    ref_v = tmp;
                    ref_i = i;
                end
            end
        end
    endtask

    task err(input [8*40-1:0] msg);
        begin
            errs = errs + 1;
            $display("FAIL [%0s N=%0d W=%0d]: %0s  logits=%h", NAME, N, W, msg, lg);
        end
    endtask

    // ---------------- done monitor
    integer done_cnt;
    reg done_prev;
    always @(negedge clk) begin
        if (done === 1'bx) err("done is X");
        if (done == 1) begin
            done_cnt = done_cnt + 1;
            if (done_prev == 1) err("done longer than 1 cycle");
        end
        done_prev = done;
    end

    // ---------------- checks
    task check_comb;
        begin
            calc_ref;
            #1;
            if (lc !== ref_i[IW-1:0]) err("comb label wrong");
            if (mv !== ref_v) err("comb max_val wrong");
        end
    endtask

    // one full sequential run on the current logits; poke = start pulse mid-scan
    task run_seq(input poke);
        integer k;
        integer cnt0;
        reg seen;
        begin
            calc_ref;
            cnt0 = done_cnt;
            @(posedge clk);
            start <= 1;
            @(posedge clk);                 // this edge samples start (edge 0)
            start <= 0;
            seen = 0;
            for (k = 0; k < N + 2; k = k + 1) begin
                @(negedge clk);
                if (poke == 1 && N > 3 && k == 1) start = 1;   // ignored: scanning (k < N-1)
                if (poke == 1 && N > 3 && k == 2) start = 0;
                if (done == 1) begin
                    if (seen == 1) err("second done");
                    seen = 1;
                    if (k != N - 1) err("seq latency wrong");
                    if (ls !== ref_i[IW-1:0]) err("seq label wrong");
                end
                else if (k == N - 1) err("seq done missing at NUM_CLASSES-1");
            end
            start = 0;
            if (seen == 0) err("seq no done");
            if (done_cnt != cnt0 + 1) err("seq done count != 1");
        end
    endtask

    task both(input poke);
        begin
            check_comb;
            run_seq(poke);
        end
    endtask

    // ---------------- helpers
    reg [W-1:0] MINV;
    integer t, j;
    integer seed;

    task idle_check(input integer cycles);
        integer cnt0;
        begin
            cnt0 = done_cnt;
            repeat (cycles) @(posedge clk);
            @(negedge clk);
            if (done_cnt != cnt0) err("done without start");
        end
    endtask

    initial begin
        errs = 0;
        fin = 0;
        done_cnt = 0;
        done_prev = 0;
        rst = 1;
        start = 0;
        lg = 0;
        seed = N * 100 + W;
        MINV = {1'b1, {(W-1){1'b0}}};
        repeat (3) @(posedge clk);
        rst <= 0;
        repeat (2) @(posedge clk);

        // idle: free-running FSM would show done here
        idle_check(3 * N);

        // --- directed: max at every index (others: distinct small values)
        for (t = 0; t < N; t = t + 1) begin
            for (j = 0; j < N; j = j + 1) lg[j*W +: W] = j;         // 0..N-1 (positive)
            lg[t*W +: W] = (1 << (W-2)) + 1;
            both(0);
            for (j = 0; j < N; j = j + 1) lg[j*W +: W] = MINV + j;  // all near most-negative
            lg[t*W +: W] = MINV + N;                                 // still all negative
            both(0);
        end

        // --- all equal
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = MINV;         both(0);
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = 0;            both(0);
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = ~MINV;        both(0);   // max positive

        // --- ties of the maximum between every index pair (lowest must win)
        for (t = 0; t < N; t = t + 1)
            for (j = t + 1; j < N; j = j + 1) begin
                lg = {N*W{1'b0}};
                for (i = 0; i < N; i = i + 1) lg[i*W +: W] = MINV;
                lg[t*W +: W] = 5;
                lg[j*W +: W] = 5;
                both(0);
            end

        // --- signed: -3 vs 5 and -1 vs 1 in both orders
        for (i = 0; i < N; i = i + 1) lg[i*W +: W] = MINV;
        lg[0 +: W] = -3;  lg[(N-1)*W +: W] = 5;   both(0);
        lg[0 +: W] = 5;   lg[(N-1)*W +: W] = -3;  both(0);
        lg[0 +: W] = -1;  lg[(N-1)*W +: W] = 1;   both(0);
        lg[0 +: W] = 1;   lg[(N-1)*W +: W] = -1;  both(0);
        for (i = 0; i < N; i = i + 1) lg[i*W +: W] = -1;          both(0);

        // --- mid-scan start ignored (needs a scan long enough)
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = j;
        both(1);

        // --- random
        for (t = 0; t < 3000; t = t + 1) begin
            for (j = 0; j < N; j = j + 1) begin
                case (t % 4)
                    0: lg[j*W +: W] = $random(seed);
                    1: lg[j*W +: W] = MINV + ($random(seed) & 3);
                    2: lg[j*W +: W] = $random(seed) & 1;
                    3: lg[j*W +: W] = MINV;
                endcase
            end
            both(0);
        end

        // --- reset mid-scan, then nothing happens, then a normal run
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = j * 3 - 4;
        @(posedge clk);
        start <= 1;
        @(posedge clk);
        start <= 0;
        repeat (N / 2) @(posedge clk);
        rst <= 1;
        repeat (2) @(posedge clk);
        @(negedge clk);
        if (done !== 0) err("done during reset");
        @(posedge clk);
        rst <= 0;
        idle_check(3 * N);               // an unfinished scan must not complete
        for (j = 0; j < N; j = j + 1) lg[j*W +: W] = (j == 1) ? 9 : 2;
        both(0);

        fin = 1;
    end
endmodule


module argmax_tb;
    reg clk = 0;
    always #5 clk = ~clk;

    wire f0, f1, f2;
    integer e0, e1, e2;
    wire [31:0] e0w, e1w, e2w;

    argmax_chk #(.N(10), .W(8), .NAME("real")) c0 (.clk(clk), .fin(f0), .errs(e0w));
    argmax_chk #(.N(5),  .W(4), .NAME("pad5")) c1 (.clk(clk), .fin(f1), .errs(e1w));
    argmax_chk #(.N(2),  .W(8), .NAME("min2")) c2 (.clk(clk), .fin(f2), .errs(e2w));

    initial begin
        #100000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        wait (f0 && f1 && f2);
        repeat (3) @(posedge clk);
        e0 = e0w; e1 = e1w; e2 = e2w;
        if (e0 + e1 + e2 == 0) $display("ALL PASS");
        else $display("%0d failures", e0 + e1 + e2);
        $finish;
    end
endmodule

`default_nettype wire
