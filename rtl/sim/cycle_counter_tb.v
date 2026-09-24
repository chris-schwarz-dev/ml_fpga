// cycle_counter_tb.v
//
// Testbench for cycle_counter.v. A reference model (same rules: rst -> 0,
// else clear -> 0, else +1 mod 2^WIDTH) runs on every posedge from the
// same inputs, and `now` is compared against it at every negedge -- so
// every single cycle is checked, not just a few sample points. Two
// instances share rst/clear:
//   - c4:  WIDTH=4, wraps every 16 cycles (checks wrap-around).
//   - c32: WIDTH=32, the real width. Counts 70000 cycles in one stretch
//          (past 2^16), so an adder or register accidentally narrower
//          than 32 bits shows up.
//
// Directed phases: reset held, counting, wrap, a 1-cycle clear pulse
// mid-count, clear held for several cycles, clear during reset, reset
// mid-count, then 1000 cycles of random rst/clear.
//
// Timing convention: inputs driven with non-blocking assignments right
// after @(posedge clk), outputs checked at the following negedge.
//
// Run from rtl/sim:
//   iverilog -o cycle_counter_tb.vvp cycle_counter_tb.v ../src/cycle_counter.v
//   vvp cycle_counter_tb.vvp

`default_nettype none

module cycle_counter_tb;

    reg clk;
    reg rst;
    reg clear;
    wire [3:0] now4;
    wire [31:0] now32;

    reg [3:0] exp4;
    reg [31:0] exp32;
    reg checking;
    integer fail_count;
    integer i;

    cycle_counter #(.WIDTH(4)) c4 (
        .clk(clk),
        .rst(rst),
        .clear(clear),
        .now(now4)
    );

    cycle_counter #(.WIDTH(32)) c32 (
        .clk(clk),
        .rst(rst),
        .clear(clear),
        .now(now32)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // safety net -- fails loudly instead of hanging forever
    initial begin
        #400000;
        $display("FAIL: timed out");
        $finish;
    end

    // reference model, same inputs as the DUTs, same edge
    always @(posedge clk) begin
        if (rst) begin
            exp4 <= 0;
            exp32 <= 0;
        end
        else if (clear) begin
            exp4 <= 0;
            exp32 <= 0;
        end
        else begin
            exp4 <= exp4 + 1;
            exp32 <= exp32 + 1;
        end
    end

    // every cycle, both instances; print only the first few failures
    always @(negedge clk) begin
        if (checking) begin
            if (now4 !== exp4 || now32 !== exp32) begin
                if (fail_count < 10)
                    $display("FAIL (t=%0t): now4 = %0d (expected %0d), now32 = %0d (expected %0d)",
                             $time, now4, exp4, now32, exp32);
                fail_count = fail_count + 1;
            end
        end
    end

    initial begin
        fail_count = 0;
        checking = 0;
        rst = 1;
        clear = 0;

        // --- reset held for several cycles: stays 0
        @(posedge clk);                   // first reset edge, now defined
        checking = 1;
        repeat (4) @(posedge clk);

        // --- count across several 4-bit wraps
        rst <= 0;
        repeat (40) @(posedge clk);

        // --- 1-cycle clear pulse mid-count
        clear <= 1;
        @(posedge clk);
        clear <= 0;
        repeat (10) @(posedge clk);

        // --- clear held for 5 cycles: stays 0, no counting
        clear <= 1;
        repeat (5) @(posedge clk);
        clear <= 0;
        repeat (10) @(posedge clk);

        // --- clear during reset
        rst <= 1;
        clear <= 1;
        repeat (2) @(posedge clk);
        rst <= 0;
        clear <= 0;
        repeat (10) @(posedge clk);

        // --- reset mid-count
        rst <= 1;
        @(posedge clk);
        rst <= 0;

        // --- long stretch past 2^16 for the 32-bit instance
        repeat (70000) @(posedge clk);
        @(negedge clk);
        if (now32 < 32'd70000) begin
            $display("FAIL: now32 = %0d after a 70000-cycle stretch", now32);
            fail_count = fail_count + 1;
        end

        // --- random rst (~2%) / clear (~6%)
        for (i = 0; i < 1000; i = i + 1) begin
            @(posedge clk);
            rst <= (($random & 63) == 0);
            clear <= (($random & 15) == 0);
        end
        @(posedge clk);
        rst <= 0;
        clear <= 0;
        repeat (5) @(posedge clk);
        @(negedge clk);

        if (fail_count == 0)
            $display("ALL PASS");
        else
            $display("%0d failing cycles", fail_count);

        $finish;
    end

endmodule

`default_nettype wire
