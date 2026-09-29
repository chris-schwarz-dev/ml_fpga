// sequencer_tb.v
//
// Testbench for sequencer.v -- handshake correctness + per-image
// cycle-count determinism, small preloaded batch (NUM_IMAGES=4,
// NUM_LAYERS=3).
//
// The layers are behavioural models with a per-layer latency LAT: l_start
// clears layer_done on the next edge (like layer.v does) and layer_done
// rises LAT edges later. Between computations layer_done stays 1, so the
// sequencer sees a STALE done=1 right after every l_start -- a level
// detector would advance early.
//
// A checker samples every output at each negedge and walks the expected
// event sequence for a run:
//   clear, then per image: l_start[0], l_done_evt[0], l_start[1], ...,
//   l_done_evt[N-1] (+ next_image on the same cycle), then run_done.
// Exact cycle gaps (all follow from the FSM being data-independent):
//   clear -> l_start[0]                 1
//   l_done_evt[l] -> l_start[l+1]       1   (also evt[N-1] -> next l_start[0])
//   l_start[l] -> l_done_evt[l]         LAT[l] + 2
//   l_done_evt[N-1] -> run_done         1
//   image period (l_start[0] to next)   sum(LAT+2) + NUM_LAYERS
// Also checked: every pulse is exactly one cycle (a second high cycle
// shows up as an unexpected event), no X, busy, registered in_flight
// (high from l_start[0] to l_done_evt[N-1]), total run length, and that
// nothing at all happens outside a run.
//
// Phases:
//   1. run with LAT 7/5/3, run pulses injected while busy (ignored)
//   2. back-to-back run with LAT 2/1/1 (stale done from run 1, image
//      counter wrapped, clear again)
//   3. LAT 7/5/3 again -> same timing as phase 1 (repeatability)
//   4. reset in the middle of a run: outputs 0, sequencer idle
//   5. run after that reset completes normally
//   6. single = 1: exactly one image, same per-image timing, run_done
//   7. batch right after a single run: full NUM_IMAGES again (single_r
//      re-sampled), with run pulses carrying single = 1 while busy (ignored,
//      must not cut the batch short)
//   8. single held high across idle cycles, then a single run: one image
//
// Timing convention: inputs driven with non-blocking assignments right
// after @(posedge clk), outputs checked at the following negedge.
//
// Run from rtl/sim:
//   iverilog -g2012 -o sequencer_tb.vvp sequencer_tb.v ../src/sequencer.v
//   vvp sequencer_tb.vvp

`default_nettype none

module sequencer_tb;

    localparam NUM_IMAGES = 4;
    localparam NUM_LAYERS = 3;

    localparam K_IDLE = 0, K_CLEAR = 1, K_START = 2, K_EVT = 3, K_DONE = 4;

    reg clk = 0;
    reg rst;
    reg run;
    reg single;
    wire [NUM_LAYERS-1:0] l_done;
    wire [NUM_LAYERS-1:0] l_start;
    wire [NUM_LAYERS-1:0] l_done_evt;
    wire next_image;
    wire clear;
    wire run_done;
    wire busy;
    wire in_flight;
    wire bank;

    always #5 clk = ~clk;

    sequencer #(
        .NUM_IMAGES(NUM_IMAGES),
        .NUM_LAYERS(NUM_LAYERS)
    ) dut (
        .clk(clk),
        .rst(rst),
        .run(run),
        .single(single),
        .l_done(l_done),
        .l_start(l_start),
        .l_done_evt(l_done_evt),
        .next_image(next_image),
        .clear(clear),
        .run_done(run_done),
        .busy(busy),
        .in_flight(in_flight),
        .bank(bank)
    );

    // ---------------- behavioural layers
    integer lat [0:NUM_LAYERS-1];

    genvar g;
    generate
        for (g = 0; g < NUM_LAYERS; g = g + 1) begin : lyr
            reg done_r;
            integer cnt;
            assign l_done[g] = done_r;
            always @(posedge clk) begin
                if (rst == 1) begin
                    done_r <= 0;
                    cnt <= 0;
                end
                else if (l_start[g] == 1) begin
                    done_r <= 0;
                    cnt <= lat[g];
                end
                else if (cnt != 0) begin
                    cnt <= cnt - 1;
                    if (cnt == 1) done_r <= 1;
                end
            end
        end
    endgenerate

    // ---------------- checker
    integer cyc;
    integer fail_count;
    reg chk_en;
    integer exp_kind;
    integer exp_layer;
    integer exp_img;
    integer t_clear;
    integer t_last;
    integer t_start;
    integer t_img0;
    integer runs_done;
    reg running;
    reg infl;
    integer k;
    integer sum_lat2;
    integer run_imgs;                 // images the current run must contain

    always @(posedge clk) cyc = cyc + 1;

    task err(input [8*40-1:0] msg);
        begin
            fail_count = fail_count + 1;
            $display("FAIL @%0d: %0s", cyc, msg);
        end
    endtask

    always @(negedge clk) begin
        if (chk_en == 1) begin
            sum_lat2 = 0;
            for (k = 0; k < NUM_LAYERS; k = k + 1) sum_lat2 = sum_lat2 + lat[k] + 2;

            if ((^{clear, l_start, l_done_evt, next_image, run_done, busy, in_flight}) === 1'bx)
                err("X on an output");

            // busy: high from the accepted run until run_done shows up
            if (run_done == 1) running = 0;
            if (busy !== running) err("busy wrong");

            // in_flight: registered level, l_start[0] .. l_done_evt[N-1]
            if (l_start[0] == 1) infl = 1;
            else if (l_done_evt[NUM_LAYERS-1] == 1) infl = 0;
            if (in_flight !== infl) err("in_flight wrong");

            if (clear == 1) begin
                if (exp_kind != K_CLEAR) err("unexpected clear");
                else begin
                    t_clear = cyc;
                    t_last = cyc;
                    exp_kind = K_START;
                    exp_layer = 0;
                    exp_img = 0;
                end
                if (l_start != 0 || l_done_evt != 0 || next_image == 1 || run_done == 1)
                    err("clear not alone");
            end
            else if (l_start != 0) begin
                if (exp_kind != K_START) err("unexpected l_start");
                else begin
                    if (l_start !== (1 << exp_layer)) err("wrong l_start layer");
                    if (bank !== exp_img[0]) err("bank != image parity");
                    if (cyc - t_last != 1) err("l_start gap != 1");
                    if (exp_layer == 0) begin
                        if (exp_img > 0 && cyc - t_img0 != sum_lat2 + NUM_LAYERS)
                            err("image period wrong");
                        t_img0 = cyc;
                    end
                    t_start = cyc;
                    exp_kind = K_EVT;
                end
                if (l_done_evt != 0 || next_image == 1 || run_done == 1)
                    err("l_start not alone");
            end
            else if (l_done_evt != 0) begin
                if (exp_kind != K_EVT) err("unexpected l_done_evt");
                else begin
                    if (l_done_evt !== (1 << exp_layer)) err("wrong evt layer");
                    if (cyc - t_start != lat[exp_layer] + 2) err("start->done gap wrong");
                    if (next_image !== (exp_layer == NUM_LAYERS - 1))
                        err("next_image wrong");
                    t_last = cyc;
                    if (exp_layer == NUM_LAYERS - 1) begin
                        if (exp_img == run_imgs - 1) exp_kind = K_DONE;
                        else begin
                            exp_img = exp_img + 1;
                            exp_layer = 0;
                            exp_kind = K_START;
                        end
                    end
                    else begin
                        exp_layer = exp_layer + 1;
                        exp_kind = K_START;
                    end
                end
                if (run_done == 1) err("run_done with evt");
            end
            else if (run_done == 1) begin
                if (exp_kind != K_DONE) err("unexpected run_done");
                else begin
                    if (cyc - t_last != 1) err("run_done gap != 1");
                    if (cyc - t_clear != 1 + (run_imgs - 1) * (sum_lat2 + NUM_LAYERS)
                                           + sum_lat2 + (NUM_LAYERS - 1) + 1)
                        err("total run length wrong");
                    runs_done = runs_done + 1;
                    exp_kind = K_IDLE;
                end
                if (next_image == 1) err("run_done with next_image");
            end
            else if (next_image == 1) err("next_image without evt");
        end
    end

    // ---------------- stimulus helpers
    task set_lat(input integer a, input integer b, input integer c);
        begin
            lat[0] = a;
            lat[1] = b;
            lat[2] = c;
        end
    endtask

    // one-cycle run pulse, accepted at the second edge. single is only
    // valid during the pulse, then scrambled, to prove it's sampled once.
    task do_run_s(input s1);
        begin
            @(posedge clk);
            run <= 1;
            single <= s1;
            @(posedge clk);
            run <= 0;
            single <= ~s1;
            running = 1;
            run_imgs = s1 ? 1 : NUM_IMAGES;
            exp_kind = K_CLEAR;
        end
    endtask

    task do_run;
        begin do_run_s(0); end
    endtask

    // run pulse that must be ignored (sequencer busy), with single = 1
    task poke_run;
        begin
            @(posedge clk);
            run <= 1;
            single <= 1;
            @(posedge clk);
            run <= 0;
            single <= 0;
        end
    endtask

    task do_reset;
        begin
            chk_en = 0;
            @(posedge clk);
            rst <= 1;
            repeat (2) @(posedge clk);
            @(negedge clk);
            if (clear !== 0 || l_start !== 0 || l_done_evt !== 0 || next_image !== 0 ||
                run_done !== 0 || busy !== 0 || in_flight !== 0)
                err("outputs not 0 in reset");
            @(posedge clk);
            rst <= 0;
            exp_kind = K_IDLE;
            running = 0;
            infl = 0;
            chk_en = 1;
        end
    endtask

    task wait_run_done(input integer limit);
        integer n;
        begin
            n = 0;
            while (exp_kind != K_IDLE && n < limit) begin
                @(posedge clk);
                n = n + 1;
            end
            if (exp_kind != K_IDLE) begin
                err("timeout waiting for run_done");
                do_reset;
            end
        end
    endtask

    initial begin
        #2000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        cyc = 0;
        fail_count = 0;
        chk_en = 0;
        exp_kind = K_IDLE;
        exp_layer = 0;
        exp_img = 0;
        runs_done = 0;
        running = 0;
        infl = 0;
        rst = 1;
        run = 0;
        single = 0;
        run_imgs = NUM_IMAGES;
        set_lat(7, 5, 3);
        repeat (3) @(posedge clk);
        rst <= 0;
        @(posedge clk);
        chk_en = 1;
        repeat (5) @(posedge clk);

        // --- 1. run, with run pulses while busy (CLEAR state and mid-run)
        do_run;
        poke_run;
        repeat (20) @(posedge clk);
        poke_run;
        repeat (40) @(posedge clk);
        poke_run;
        wait_run_done(2000);
        repeat (10) @(posedge clk);       // idle: no stray pulses

        // --- 2. back-to-back run, other latencies
        set_lat(2, 1, 1);
        do_run;
        wait_run_done(2000);

        // --- 3. first latencies again
        set_lat(7, 5, 3);
        repeat (3) @(posedge clk);
        do_run;
        wait_run_done(2000);

        // --- 4. reset in the middle of a run
        do_run;
        repeat (45) @(posedge clk);
        do_reset;
        repeat (10) @(posedge clk);       // idle after reset: nothing happens

        // --- 5. run after the reset
        do_run;
        wait_run_done(2000);
        repeat (10) @(posedge clk);

        // --- 6. single-image run
        do_run_s(1);
        wait_run_done(2000);
        repeat (10) @(posedge clk);

        // --- 7. batch right after, pokes with single = 1 while busy
        do_run;
        repeat (15) @(posedge clk);
        poke_run;
        repeat (30) @(posedge clk);
        poke_run;
        wait_run_done(2000);
        repeat (10) @(posedge clk);

        // --- 8. single held high while idle (no run), then a single run
        @(posedge clk);
        single <= 1;
        repeat (8) @(posedge clk);
        do_run_s(1);
        wait_run_done(2000);
        single <= 0;
        repeat (10) @(posedge clk);

        if (runs_done != 7) err("wrong number of completed runs");

        if (fail_count == 0)
            $display("ALL PASS");
        else
            $display("%0d failures", fail_count);

        $finish;
    end

endmodule

`default_nettype wire
