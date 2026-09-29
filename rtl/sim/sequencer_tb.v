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
// (v2 M3: two-track overlap; the checker logs per-layer events and
// checks the exact relations between them.)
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

    localparam K_IDLE = 0, K_CLEAR = 1, K_START = 2;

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
    wire [1:0] active_layer;
    wire bank_a, bank_b;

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
        .active_layer(active_layer),
        .bank_a(bank_a),
        .bank_b(bank_b)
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
    // Two-track overlap: the events of the layers interleave, so the checker
    // logs every start/done per layer and image and checks the relations
    // between them (all exact, the FSM is data-independent):
    //   clear -> start[0][0]                      1
    //   start[0][i+1] = start[1][i] + 1           (A restarts after the hand-off)
    //   start[1][i]   = max(done[0][i], done[2][i-1]) + 1
    //   start[2][i]   = done[1][i]                (same cycle)
    //   done[l][i]    = start[l][i] + LAT[l] + 2
    //   next_image    = done[0]                   (same cycle)
    //   run_done      = last done[2] + 1
    integer cyc;
    integer fail_count;
    reg chk_en;
    integer exp_kind;
    integer t_clear;
    integer runs_done;
    reg running;
    reg infl;
    integer run_imgs;                 // images the current run must contain
    integer s_t [0:NUM_LAYERS*NUM_IMAGES-1];
    integer e_t [0:NUM_LAYERS*NUM_IMAGES-1];
    integer ns [0:NUM_LAYERS-1];
    integer ne [0:NUM_LAYERS-1];
    integer l, i, m;
    integer max_ov;                   // deepest observed overlap, images

    always @(posedge clk) cyc = cyc + 1;

    task err(input [8*48-1:0] msg);
        begin
            fail_count = fail_count + 1;
            $display("FAIL @%0d: %0s", cyc, msg);
        end
    endtask

    always @(negedge clk) begin
        if (chk_en == 1) begin
            if ((^{clear, l_start, l_done_evt, next_image, run_done, busy, in_flight, bank_a, bank_b}) === 1'bx)
                err("X on an output");

            // busy: high from the accepted run until run_done shows up
            if (run_done == 1) running = 0;
            if (busy !== running) err("busy wrong");

            // in_flight: from the first l_start[0] to the last l_done_evt[N-1]
            if (l_start[0] == 1) infl = 1;
            if (l_done_evt[NUM_LAYERS-1] == 1 && ne[NUM_LAYERS-1] == run_imgs - 1) infl = 0;
            if (in_flight !== infl) err("in_flight wrong");

            if (clear == 1) begin
                if (exp_kind != K_CLEAR) err("unexpected clear");
                else begin
                    t_clear = cyc;
                    exp_kind = K_START;
                    for (l = 0; l < NUM_LAYERS; l = l + 1) begin ns[l] = 0; ne[l] = 0; end
                end
                if (l_start != 0 || l_done_evt != 0 || next_image == 1 || run_done == 1)
                    err("clear not alone");
            end
            else if (exp_kind != K_START) begin
                if (l_start != 0 || l_done_evt != 0 || next_image == 1 || run_done == 1)
                    err("pulse outside a run");
            end
            else begin
                // done events first: start[2] shares their cycle
                for (l = 0; l < NUM_LAYERS; l = l + 1) if (l_done_evt[l] == 1) begin
                    i = ne[l];
                    if (i >= run_imgs || ns[l] <= i) err("done event without start");
                    else begin
                        if (cyc - s_t[l*NUM_IMAGES + i] != lat[l] + 2) err("start->done gap wrong");
                        e_t[l*NUM_IMAGES + i] = cyc;
                    end
                    ne[l] = ne[l] + 1;
                end
                if (next_image !== l_done_evt[0]) err("next_image != l_done_evt[0]");

                for (l = 0; l < NUM_LAYERS; l = l + 1) if (l_start[l] == 1) begin
                    i = ns[l];
                    if (i >= run_imgs) err("too many starts");
                    else begin
                        s_t[l*NUM_IMAGES + i] = cyc;
                        if (l == 0) begin
                            if (bank_a !== i[0]) err("bank_a != image parity");
                            if (i == 0) begin
                                if (cyc - t_clear != 1) err("first start gap != 1");
                            end
                            else if (cyc != s_t[NUM_IMAGES + i - 1] + 1) err("A restart not 1 after hand-off");
                        end
                        if (l == 1) begin
                            if (bank_b !== i[0]) err("bank_b != image parity");
                            if (ne[0] <= i) err("layer 2 before layer 1 done");
                            else begin
                                m = e_t[i];
                                if (i > 0 && ne[2] < i) err("layer 2 before layer 3 free");
                                else if (i > 0 && e_t[2*NUM_IMAGES + i - 1] > m) m = e_t[2*NUM_IMAGES + i - 1];
                                if (cyc != m + 1) err("hand-off timing wrong");
                            end
                            // overlap depth: images between layer-1 start and layer-3 done
                            if (ns[0] - ne[2] > max_ov) max_ov = ns[0] - ne[2];
                        end
                        if (l == 2 && (ne[1] <= i || cyc != e_t[NUM_IMAGES + i]))
                            err("layer 3 not with layer 2 done");
                    end
                    ns[l] = ns[l] + 1;
                end

                if (run_done == 1) begin
                    if (ne[NUM_LAYERS-1] != run_imgs) err("run_done before last image");
                    else if (cyc - e_t[(NUM_LAYERS-1)*NUM_IMAGES + run_imgs - 1] != 1) err("run_done gap != 1");
                    for (l = 0; l < NUM_LAYERS; l = l + 1)
                        if (ns[l] != run_imgs || ne[l] != run_imgs) err("wrong start/done count");
                    runs_done = runs_done + 1;
                    exp_kind = K_IDLE;
                end
                else if (ne[NUM_LAYERS-1] == run_imgs && cyc - e_t[(NUM_LAYERS-1)*NUM_IMAGES + run_imgs - 1] > 1) err("no run_done after last image");
            end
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
        max_ov = 0;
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
        repeat (25) @(posedge clk);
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

        // --- 9. B-bound (layers 2/3 slower than layer 1), then A-bound
        set_lat(2, 30, 20);
        do_run;
        wait_run_done(2000);
        set_lat(40, 3, 2);
        do_run;
        wait_run_done(4000);
        repeat (10) @(posedge clk);
        if (max_ov < 1) err("no overlap observed");

        if (runs_done != 9) err("wrong number of completed runs");

        if (fail_count == 0)
            $display("ALL PASS");
        else
            $display("%0d failures", fail_count);

        $finish;
    end

endmodule

`default_nettype wire
