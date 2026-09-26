// clk_reset_gen_tb.v
//
// Testbench for clk_reset_gen.v. A parameterised checker (crg_chk) is
// instantiated for two configurations, (POR,DEBOUNCE) = (6,8) and (3,2),
// with the small values standing in for 16 / 270000.
//
// Expected timing, derived from the spec (btn = rst_n_btn, one "cycle"
// = one clk edge; the button is driven between edges so it is sampled by
// the first edge afterwards):
//   - power-on, button released: rst is 1 from t=0 and falls after edge
//     POR+1
//   - button low for >= DEBOUNCE cycles is accepted, shorter is ignored;
//     rst rises after edge DEBOUNCE+3 counted from the first sampling edge
//     (2 sync flops + the debounce counting DEBOUNCE stable cycles + the
//     registered rst)
//   - after release, rst falls after edge DEBOUNCE+POR+3
//   - same DEBOUNCE filter on the way up: a short high pulse while the
//     button is held does not release the reset
//   - re-pressing right after release ends with rst held and exact release timing again
//   - bounce trains (all levels shorter than DEBOUNCE) never change rst
//   - asynchronous button changes at random sub-cycle times: rst changes
//     only right after a clk edge, never X
//   - clk === clk_in
//   - third configuration with USE_PLL = 1 (simulation stand-in: clk_in
//     passed through, lock after SIM_LOCK_CYCLES edges): power-on release
//     is exactly SIM_LOCK_CYCLES + 2 edges later (lock + 2-flop sync), all
//     button timing afterwards identical
//
// Timing convention: button driven at negedge, rst checked 1 time unit
// after a posedge (after the non-blocking update).
//
// Run from rtl/sim:
//   iverilog -g2012 -Wall -o clk_reset_gen_tb.vvp clk_reset_gen_tb.v ../src/clk_reset_gen.v
//   vvp clk_reset_gen_tb.vvp

`default_nettype none

module crg_chk #(
    parameter POR = 6,
    parameter DEB = 8,
    parameter PLL = 0,
    parameter LOCKC = 20,
    parameter NAME = "cfg"
)
(
    input wire clk_in,
    output reg fin,
    output integer errs
);
    reg btn;
    wire clk, rst;

    // extra power-on delay with the PLL stand-in: lock, then 2 sync flops
    localparam XTRA = PLL ? LOCKC + 2 : 0;

    clk_reset_gen #(.POR_CYCLES(POR), .DEBOUNCE_CYCLES(DEB),
                    .USE_PLL(PLL), .SIM_LOCK_CYCLES(LOCKC)) dut (
        .clk_in(clk_in), .rst_n_btn(btn), .clk(clk), .rst(rst)
    );

    task err(input [8*48-1:0] msg);
        begin
            errs = errs + 1;
            $display("FAIL [%0s POR=%0d DEB=%0d] @%0t: %0s", NAME, POR, DEB, $time, msg);
        end
    endtask

    // ---------------- always-on monitors
    reg armed;
    always @(negedge clk_in) begin
        if (rst === 1'bx || rst === 1'bz) err("X on rst");
        if (clk !== clk_in) err("clk != clk_in");
    end
    // rst may only change right after a posedge (t = 5 mod 10)
    always @(rst) begin
        if (armed && ($time % 10) != 5) err("rst changed away from clk edge");
    end

    // ---------------- helpers
    task cyc(input integer n);
        begin repeat (n) @(negedge clk_in); end
    endtask

    // check rst == exp 1 time unit after posedge
    task at_edge(input exp, input [8*32-1:0] what);
        begin
            @(posedge clk_in);
            #1;
            if (rst !== exp) begin
                err("rst timing wrong");
                $display("   %0s: expected %0b got %0b", what, exp, rst);
            end
        end
    endtask

    // release from a settled "pressed" state, exact fall time
    task release_and_check;
        integer k;
        begin
            @(negedge clk_in);
            btn = 1;
            for (k = 1; k <= DEB + POR + 6; k = k + 1)
                at_edge(k < DEB + POR + 3, "release");
        end
    endtask

    // press from a settled "released" state, exact rise time
    task press_and_check;
        integer k;
        begin
            @(negedge clk_in);
            btn = 0;
            for (k = 1; k <= DEB + 8; k = k + 1)
                at_edge(k >= DEB + 3, "press");
        end
    endtask

    // stays at level exp for n edges
    task hold_rst(input exp, input integer n, input [8*32-1:0] what);
        integer k;
        begin
            for (k = 0; k < n; k = k + 1) at_edge(exp, what);
        end
    endtask

    integer i, n, seed;
    integer rst_high_seen;

    initial begin
        errs = 0;
        fin = 0;
        armed = 0;
        seed = POR * 100 + DEB;
        btn = 1;
        #1;
        if (rst !== 1'b1) err("rst not high at power-on");
        armed = 1;

        // --- 1. power-on: high, then falls after edge POR+1
        for (i = 1; i <= XTRA + POR + 6; i = i + 1)
            at_edge(i < XTRA + POR + 1, "power-on");
        hold_rst(0, 3 * DEB, "idle after POR");

        // --- 2. exact press timing, hold, exact release timing
        press_and_check;
        hold_rst(1, 3 * DEB, "pressed");
        release_and_check;
        hold_rst(0, 2 * DEB, "released");

        // --- 3. low glitch shorter than DEB is ignored (rst stays 0)
        if (DEB > 1) begin
            for (n = 1; n < DEB; n = n + 1) begin
                @(negedge clk_in);
                btn = 0;
                cyc(n);
                btn = 1;
                hold_rst(0, DEB + POR + 6, "short low glitch");
            end
        end

        // --- 4. low pulse of exactly DEB cycles is accepted, then resets
        @(negedge clk_in);
        btn = 0;
        cyc(DEB);
        btn = 1;
        rst_high_seen = 0;
        for (i = 0; i < 2 * DEB + POR + 12; i = i + 1) begin
            @(posedge clk_in);
            #1;
            if (rst === 1'b1) rst_high_seen = 1;
        end
        if (rst_high_seen == 0) err("DEB-cycle press not accepted");
        if (rst !== 1'b0) err("rst stuck high after short press");

        // --- 5. high glitch shorter than DEB while pressed does not release
        press_and_check;
        hold_rst(1, 2 * DEB, "pressed");
        if (DEB > 1) begin
            for (n = 1; n < DEB; n = n + 1) begin
                @(negedge clk_in);
                btn = 1;
                cyc(n);
                btn = 0;
                hold_rst(1, DEB + POR + 6, "short high glitch");
            end
        end
        release_and_check;
        hold_rst(0, 2 * DEB, "released");

        // --- 6. bounce trains (every level < DEB) never change rst
        if (DEB > 1) begin
            for (i = 0; i < 60; i = i + 1) begin
                @(negedge clk_in);
                btn = 0;
                cyc(1 + ($random(seed) & 32'h7fff) % (DEB - 1));
                btn = 1;
                cyc(1 + ($random(seed) & 32'h7fff) % (DEB - 1));
            end
            hold_rst(0, DEB + POR + 6, "after bounce (released)");
            press_and_check;
            hold_rst(1, 2 * DEB, "pressed");
            for (i = 0; i < 60; i = i + 1) begin
                @(negedge clk_in);
                btn = 1;
                cyc(1 + ($random(seed) & 32'h7fff) % (DEB - 1));
                btn = 0;
                cyc(1 + ($random(seed) & 32'h7fff) % (DEB - 1));
            end
            hold_rst(1, DEB + POR + 6, "after bounce (pressed)");
            release_and_check;
            hold_rst(0, 2 * DEB, "released");
        end

        // --- 7. re-press right after btn_clean rose: press wins, release timing exact again
        press_and_check;
        hold_rst(1, 2 * DEB, "pressed");
        @(negedge clk_in);
        btn = 1;
        cyc(DEB + 2 + (POR > 2 ? 2 : 0));       // btn_clean is high, stretch running
        btn = 0;
        cyc(2 * DEB + POR + 6);                 // debounce may let the stretch end first
        hold_rst(1, 3 * DEB, "re-pressed");     // then the press must win and hold
        release_and_check;
        hold_rst(0, 2 * DEB, "released");

        // --- 8. asynchronous button changes at random sub-cycle times
        for (i = 0; i < 300; i = i + 1) begin
            #(1 + ($random(seed) & 32'h7fff) % 9);
            btn = ~btn;
            #(1 + ($random(seed) & 32'h7fff) % (10 * (DEB + POR + 6)));
        end
        btn = 1;
        cyc(2 * DEB + POR + 10);
        @(posedge clk_in); #1;
        if (rst !== 1'b0) err("rst not released after async storm");

        // --- 9. exact timings once more after the storm
        press_and_check;
        release_and_check;

        fin = 1;
    end
endmodule


module clk_reset_gen_tb;
    reg clk = 0;
    always #5 clk = ~clk;

    wire f0, f1, f2;
    wire [31:0] e0w, e1w, e2w;

    crg_chk #(.POR(6), .DEB(8), .NAME("main")) c0 (.clk_in(clk), .fin(f0), .errs(e0w));
    crg_chk #(.POR(3), .DEB(2), .NAME("small")) c1 (.clk_in(clk), .fin(f1), .errs(e1w));
    crg_chk #(.POR(6), .DEB(8), .PLL(1), .LOCKC(20), .NAME("pll")) c2 (.clk_in(clk), .fin(f2), .errs(e2w));

    initial begin
        #2000000;
        $display("FAIL: watchdog");
        $finish;
    end

    initial begin
        wait (f0 && f1 && f2);
        repeat (3) @(posedge clk);
        if (e0w + e1w + e2w == 0) $display("ALL PASS");
        else $display("%0d failures", e0w + e1w + e2w);
        $finish;
    end
endmodule

`default_nettype wire
