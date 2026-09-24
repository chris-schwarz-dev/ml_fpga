// result_buffer_tb.v
//
// Testbench for result_buffer.v, driven by a real cycle_counter as the
// time base (NUM_IMAGES=4 so the full/overflow path is quick to reach,
// TS_WIDTH=16). A reference model applies the same rules on the same
// posedge from the same inputs:
//   clear -> idx=0, overflow=0; else done -> write {data, now, start_ts}
//   at idx and idx+1 (or overflow=1 if full); start -> start_ts = now,
//   applied AFTER the write so start+done on one edge records the old
//   start_ts.
// count/overflow are compared at every negedge; memory contents are read
// back through rd_addr/rd_data (1-cycle latency) and compared with the
// model after each phase.
//
// Phases:
//   1. reset: count 0, overflow 0
//   2. done without a start after reset -> start_ts recorded as 0
//   3. clear (run start), then 3 images in v1 style (start ... done)
//   4. start and done on the same edge (v2 overlap)
//   5. fill up, extra done pulses -> overflow held, no wrap overwrite
//   6. clear and done on the same edge (buffer not full) -> clear wins,
//      nothing written
//   7. 400 cycles of random start/done/clear/data
//
// Timing convention: inputs driven with non-blocking assignments right
// after @(posedge clk), outputs checked at the following negedge.
//
// Run from rtl/sim:
//   iverilog -o result_buffer_tb.vvp result_buffer_tb.v ../src/result_buffer.v ../src/weight_bram.v ../src/cycle_counter.v
//   vvp result_buffer_tb.vvp

`default_nettype none

module result_buffer_tb;

    localparam NUM_IMAGES = 4;
    localparam TS_WIDTH = 16;
    localparam DATA_WIDTH = 8;
    localparam ADDR_WIDTH = $clog2(NUM_IMAGES);
    localparam CNT_WIDTH = $clog2(NUM_IMAGES + 1);
    localparam WORD = DATA_WIDTH + 2 * TS_WIDTH;

    reg clk;
    reg rst;
    reg clear;
    reg start;
    reg done;
    reg [DATA_WIDTH-1:0] data;
    reg [ADDR_WIDTH-1:0] rd_addr;
    wire [TS_WIDTH-1:0] now;
    wire [WORD-1:0] rd_data;
    wire [CNT_WIDTH-1:0] count;
    wire overflow;

    cycle_counter #(.WIDTH(TS_WIDTH)) cc (
        .clk(clk),
        .rst(rst),
        .clear(clear),
        .now(now)
    );

    result_buffer #(
        .NUM_IMAGES(NUM_IMAGES),
        .TS_WIDTH(TS_WIDTH),
        .DATA_WIDTH(DATA_WIDTH)
    ) dut (
        .clk(clk),
        .rst(rst),
        .clear(clear),
        .now(now),
        .start(start),
        .done(done),
        .data(data),
        .rd_addr(rd_addr),
        .rd_data(rd_data),
        .count(count),
        .overflow(overflow)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // safety net -- fails loudly instead of hanging forever
    initial begin
        #20000;
        $display("FAIL: timed out");
        $finish;
    end

    // ---------------- reference model ----------------
    reg [WORD-1:0] m_mem [0:NUM_IMAGES-1];
    integer m_idx;
    reg m_ovf;
    reg [TS_WIDTH-1:0] m_start;

    // reads `now` in the active region of the posedge, before the
    // counter's non-blocking update -- the same value the DUT captures
    always @(posedge clk) begin
        if (rst) begin
            m_idx = 0;
            m_ovf = 0;
            m_start = 0;
        end
        else begin
            if (clear) begin
                m_idx = 0;
                m_ovf = 0;
            end
            else if (done) begin
                if (m_idx == NUM_IMAGES)
                    m_ovf = 1;
                else begin
                    m_mem[m_idx] = {data, now, m_start};
                    m_idx = m_idx + 1;
                end
            end
            if (start)
                m_start = now;
        end
    end

    // ---------------- checks ----------------
    reg checking;
    integer fail_count;
    integer i;
    integer k;

    always @(negedge clk) begin
        if (checking) begin
            if (count !== m_idx || overflow !== m_ovf) begin
                if (fail_count < 10)
                    $display("FAIL (t=%0t): count = %0d overflow = %b, expected %0d / %b",
                             $time, count, overflow, m_idx, m_ovf);
                fail_count = fail_count + 1;
            end
        end
    end

    // read addresses 0 .. n-1 back to back (one per cycle, as a dump would),
    // each checked one cycle later against the model
    task readback;
        input integer n;
        integer a;
        begin
            for (a = 0; a <= n; a = a + 1) begin
                @(posedge clk);
                if (a < n) rd_addr <= a;
                @(negedge clk);
                if (a >= 1 && rd_data !== m_mem[a-1]) begin
                    $display("FAIL (t=%0t): record %0d = {data %h, done %0d, start %0d}, expected {data %h, done %0d, start %0d}",
                             $time, a - 1,
                             rd_data[WORD-1 -: DATA_WIDTH], rd_data[2*TS_WIDTH-1 -: TS_WIDTH], rd_data[TS_WIDTH-1:0],
                             m_mem[a-1][WORD-1 -: DATA_WIDTH], m_mem[a-1][2*TS_WIDTH-1 -: TS_WIDTH], m_mem[a-1][TS_WIDTH-1:0]);
                    fail_count = fail_count + 1;
                end
            end
        end
    endtask

    // one image through the stage: start, busy for `busy` cycles, done
    task image;
        input integer busy;
        input [DATA_WIDTH-1:0] label;
        begin
            @(posedge clk);
            start <= 1;
            @(posedge clk);
            start <= 0;
            repeat (busy) @(posedge clk);
            done <= 1;
            data <= label;
            @(posedge clk);
            done <= 0;
            data <= 8'hxx;            // data only has to be valid with done
        end
    endtask

    task pulse_clear;
        begin
            @(posedge clk);
            clear <= 1;
            @(posedge clk);
            clear <= 0;
        end
    endtask

    initial begin
        fail_count = 0;
        checking = 0;
        rst = 1;
        clear = 0;
        start = 0;
        done = 0;
        data = 0;
        rd_addr = 0;

        // --- 1. reset
        @(posedge clk);
        checking = 1;
        repeat (3) @(posedge clk);
        rst <= 0;
        repeat (3) @(posedge clk);

        // --- 2. done without a start after reset: start_ts = 0
        done <= 1;
        data <= 8'h5E;
        @(posedge clk);
        done <= 0;
        readback(1);
        if (m_mem[0][TS_WIDTH-1:0] !== 0) begin
            $display("FAIL: model sanity, start_ts should be 0");
            fail_count = fail_count + 1;
        end

        // --- 3. run start, 3 images, v1 style (different busy times)
        pulse_clear;
        image(5, 8'h07);
        repeat (2) @(posedge clk);
        image(9, 8'h03);
        image(1, 8'h09);
        readback(3);

        // --- 4. v2 overlap: done of this image and start of the next on
        // the same edge -> record keeps the old start_ts
        pulse_clear;
        @(posedge clk);
        start <= 1;                   // image 0 starts
        @(posedge clk);
        start <= 0;
        repeat (4) @(posedge clk);
        start <= 1;                   // image 1 starts ...
        done <= 1;                    // ... on the edge image 0 finishes
        data <= 8'hA0;
        @(posedge clk);
        start <= 0;
        done <= 0;
        repeat (6) @(posedge clk);
        done <= 1;                    // image 1 finishes
        data <= 8'hA1;
        @(posedge clk);
        done <= 0;
        readback(2);

        // --- 5. fill up (2 more -> 4), then 3 extra dones -> overflow,
        // records 0..3 untouched, overflow held
        image(2, 8'hA2);
        image(3, 8'hA3);
        for (i = 0; i < 3; i = i + 1)
            image(1, 8'hEE);
        repeat (5) @(posedge clk);
        readback(NUM_IMAGES);

        // --- 6. clear + done on the same edge: clear wins, no write. Done
        // with one record in (idx = 1, not full), so only the clear term
        // of the write enable can block the write to address 1
        pulse_clear;
        image(2, 8'hB0);
        @(posedge clk);
        clear <= 1;
        done <= 1;
        data <= 8'hBB;
        @(posedge clk);
        clear <= 0;
        done <= 0;
        repeat (2) @(posedge clk);
        readback(NUM_IMAGES);         // record 1 must still be the A1 one

        // --- 7. random start/done/clear/data
        pulse_clear;
        for (i = 0; i < 400; i = i + 1) begin
            @(posedge clk);
            start <= (($random & 3) == 0);
            done <= (($random & 3) == 0);
            clear <= (($random & 63) == 0);
            data <= $random;
        end
        @(posedge clk);
        start <= 0;
        done <= 0;
        clear <= 0;
        repeat (2) @(posedge clk);
        k = m_idx;
        readback(k);

        if (fail_count == 0)
            $display("ALL PASS");
        else
            $display("%0d failures", fail_count);

        $finish;
    end

endmodule

`default_nettype wire
