// dump_ctrl_tb.v
//
// Testbench for dump_ctrl.v with a real uart_tx (CLKS_PER_BIT=8) and an
// independent UART receiver model on the tx line. The result buffers are
// replaced by memories with the same read behaviour (rd_data registered,
// 1-cycle latency). The dump_ctrl_chk module is instantiated for two
// configurations: (NUM_IMAGES,NUM_STAGES,TS_WIDTH,DATA_WIDTH) = (4,3,16,8)
// -> 5-byte records, and (1,1,32,8) -> 9-byte record, single image/stage.
//
// Expected stream is built from the memories at each dump start:
//   0xA5, {pad, overflow_all}, then per image, per stage, record bytes LSB first.
// Checks:
//   - every received byte equals the expected byte (value, order, count),
//     stop bit high, no extra byte after the end
//   - dump_done exactly once per dump, when the last byte has fully left
//     (receiver has all bytes), dump_busy high from accept until done
//   - tx_start a single-cycle pulse, only while the UART is idle
//   - no X on outputs, nothing sent while idle
//   - dump_start pulses at random cycles while busy ignored (no restart, no extra bytes)
//   - back-to-back dumps with different data / overflow flags
//   - reset mid-dump: outputs idle, nothing more is sent, next dump correct
//   - dump_count: 1 and (for NI=4) 2 images; 0 and > NUM_IMAGES mean all;
//     changing dump_count during a dump has no effect (sampled at start)
//
// Timing convention: inputs driven with non-blocking assignments after
// @(posedge clk), outputs checked at negedge.
//
// Run from rtl/sim:
//   iverilog -g2012 -Wall -o dump_ctrl_tb.vvp dump_ctrl_tb.v ../src/dump_ctrl.v ../src/uart_tx.v
//   vvp dump_ctrl_tb.vvp

`default_nettype none

module dump_ctrl_chk #(
    parameter NI = 4,
    parameter NS = 3,
    parameter TW = 16,
    parameter DW = 8,
    parameter NAME = "cfg"
)
(
    input wire clk,
    output reg fin,
    output integer errs
);
    localparam CPB = 8;
    localparam BT = CPB * 10;                       // bit time in ns (clk period 10)
    localparam REC_W = DW + 2*TW;
    localparam REC_B = REC_W / 8;
    localparam MAXB = 2 + NI*NS*REC_B;
    localparam AW = (NI > 1) ? $clog2(NI) : 1;

    reg rst;
    reg dump_start;
    reg [AW:0] dump_count;
    integer n_img;                                  // images expected in this dump
    reg [NS*REC_W-1:0] rd_data_all;
    reg [NS-1:0] ovf;
    wire [AW-1:0] rd_addr;
    wire tx_start;
    wire [7:0] tx_data;
    wire dump_busy;
    wire dump_done;
    wire tx_busy;
    wire tx;

    dump_ctrl #(.NUM_IMAGES(NI), .NUM_STAGES(NS), .TS_WIDTH(TW), .DATA_WIDTH(DW)) dut (
        .clk(clk), .rst(rst), .dump_start(dump_start), .dump_count(dump_count),
        .rd_data_all(rd_data_all), .overflow_all(ovf), .tx_busy(tx_busy),
        .rd_addr(rd_addr), .tx_start(tx_start), .tx_data(tx_data),
        .dump_busy(dump_busy), .dump_done(dump_done)
    );

    uart_tx #(.CLKS_PER_BIT(CPB)) utx (
        .clk(clk), .rst(rst), .tx_start(tx_start), .tx_data(tx_data),
        .tx_busy(tx_busy), .tx(tx)
    );

    // ---------------- buffer memories (registered read, like weight_bram)
    reg [REC_W-1:0] mem [0:NS*NI-1];
    integer s;
    always @(posedge clk)
        for (s = 0; s < NS; s = s + 1)
            rd_data_all[s*REC_W +: REC_W] <= mem[s*NI + rd_addr];

    // ---------------- expected stream
    reg [7:0] expb [0:MAXB-1];
    integer n_exp;
    integer rx_n;
    integer a, b, c;
    reg [REC_W-1:0] rec;

    task build_exp;
        begin
            n_exp = 0;
            expb[n_exp] = 8'hA5;                         n_exp = n_exp + 1;
            expb[n_exp] = {{(8-NS){1'b0}}, ovf};         n_exp = n_exp + 1;
            n_img = (dump_count == 0 || dump_count > NI) ? NI : dump_count;
            for (a = 0; a < n_img; a = a + 1)
                for (b = 0; b < NS; b = b + 1) begin
                    rec = mem[b*NI + a];
                    for (c = 0; c < REC_B; c = c + 1) begin
                        expb[n_exp] = rec[c*8 +: 8];
                        n_exp = n_exp + 1;
                    end
                end
        end
    endtask

    task err(input [8*40-1:0] msg);
        begin
            errs = errs + 1;
            $display("FAIL [%0s NI=%0d NS=%0d] @%0t: %0s", NAME, NI, NS, $time, msg);
        end
    endtask

    // ---------------- UART receiver (independent of uart_tx)
    reg [7:0] rxv;
    integer rb;
    always begin : rxb
        @(negedge tx);
        #(BT/2);
        if (tx !== 1'b0) err("false start bit");
        else begin
            for (rb = 0; rb < 8; rb = rb + 1) begin
                #(BT);
                rxv[rb] = tx;
            end
            #(BT);
            if (tx !== 1'b1) err("stop bit low");
            if (rx_n >= n_exp) err("extra byte received");
            else if (rxv !== expb[rx_n]) begin
                err("byte mismatch");
                $display("   index %0d got %h expected %h", rx_n, rxv, expb[rx_n]);
            end
            rx_n = rx_n + 1;
        end
    end

    // ---------------- monitor
    integer done_cnt;
    reg running;
    reg tx_start_prev;
    always @(negedge clk) begin
        if ((^{rd_addr, tx_start, tx_data, dump_busy, dump_done}) === 1'bx)
            err("X on an output");
        if (dump_done == 1) begin
            done_cnt = done_cnt + 1;
            running = 0;
            if (rx_n != n_exp) err("done before all bytes sent");
        end
        if (dump_busy !== running) err("dump_busy wrong");
        if (tx_start == 1) begin
            if (tx_start_prev == 1) err("tx_start longer than 1 cycle");
            if (tx_busy == 1) err("tx_start while uart busy");
            if (running == 0) err("tx_start while idle");
        end
        tx_start_prev = tx_start;
    end

    // ---------------- stimulus
    integer seed;
    integer i;

    task fill;
        input integer pattern;
        begin
            for (i = 0; i < NS*NI; i = i + 1) begin
                mem[i] = {$random(seed), $random(seed), $random(seed)};
                if (pattern == 1) mem[i] = {REC_W{1'b1}};
                if (pattern == 2) mem[i] = i + 1;
            end
        end
    endtask

    // one full dump; poke = dump_start pulse in the middle (must be ignored)
    task do_dump(input poke, input integer gap);
        integer n, cnt0, limit;
        begin
            build_exp;
            rx_n = 0;
            cnt0 = done_cnt;
            @(posedge clk);
            dump_start <= 1;
            @(posedge clk);
            dump_start <= 0;
            running = 1;
            n = 0;
            limit = n_exp * CPB * 14 + 2000;
            while (done_cnt == cnt0 && n < limit) begin
                @(posedge clk);
                n = n + 1;
                // poke: random dump_start pulses through the whole dump so every
                // state (incl. the 1-cycle ones) sees some while busy; stopped once the
                // last byte is received, a pulse right after dump_done would be a real start
                if (poke == 1 && rx_n < n_exp && ($random(seed) & 7) == 0) dump_start <= 1;
                else dump_start <= 0;
            end
            if (done_cnt == cnt0) begin
                err("timeout waiting for dump_done");
                running = 0;
            end
            repeat (gap) @(posedge clk);
            @(negedge clk);
            if (done_cnt != cnt0 + 1) err("dump_done count != 1");
            if (rx_n != n_exp) err("byte count wrong");
        end
    endtask

    task idle_check(input integer cycles);
        integer cnt0, rx0;
        begin
            cnt0 = done_cnt;
            rx0 = rx_n;
            repeat (cycles) @(posedge clk);
            @(negedge clk);
            if (done_cnt != cnt0) err("done while idle");
            if (rx_n != rx0) err("bytes sent while idle");
        end
    endtask

    initial begin
        errs = 0;
        fin = 0;
        seed = NI * 1000 + NS * 10 + TW;
        done_cnt = 0;
        running = 0;
        tx_start_prev = 0;
        n_exp = 0;
        rx_n = 0;
        rst = 1;
        dump_start = 0;
        dump_count = NI;
        ovf = 0;
        fill(0);
        repeat (3) @(posedge clk);
        rst <= 0;
        repeat (2) @(posedge clk);

        idle_check(50);

        // --- 1. plain dump
        fill(0);
        ovf = 0;
        do_dump(0, 5);

        // --- 2. dump_start pulses during the dump are ignored, other overflow flags
        fill(0);
        ovf = {NS{1'b1}};
        do_dump(1, 5);

        // --- 3. back-to-back, no gap, all-ones and ascending patterns
        fill(1);
        ovf = 1;
        do_dump(0, 0);
        fill(2);
        ovf = {NS{1'b1}} ^ 1;
        do_dump(0, 0);
        fill(0);
        ovf = 0;
        do_dump(0, 20);
        idle_check(3 * BT / 10 * 12);

        // --- 4. reset in the middle of a dump
        fill(0);
        build_exp;
        rx_n = 0;
        @(posedge clk);
        dump_start <= 1;
        @(posedge clk);
        dump_start <= 0;
        running = 1;
        i = 0;
        while (rx_n < 3 && i < 20000) begin
            @(posedge clk);
            i = i + 1;
        end
        disable rxb;
        @(posedge clk);
        rst <= 1;
        @(posedge clk);
        running = 0;                    // DUT sees rst at this edge, busy drops with it
        @(posedge clk);
        @(negedge clk);
        if (tx_start !== 0 || dump_busy !== 0 || dump_done !== 0 || tx !== 1)
            err("outputs not idle in reset");
        @(posedge clk);
        rst <= 0;
        n_exp = 0;
        rx_n = 0;
        idle_check(20 * CPB * 10);      // the aborted dump must not continue

        // --- 5. dump after the reset
        fill(0);
        ovf = 1;
        do_dump(0, 5);

        // --- 6. dump_count
        fill(0);
        dump_count = 1;
        do_dump(0, 5);
        if (NI >= 3) begin
            fill(2);
            dump_count = 2;
            do_dump(0, 5);
        end
        fill(0);
        dump_count = 0;                 // 0 -> all
        do_dump(0, 5);
        fill(1);
        dump_count = NI + 1;            // too large -> all
        do_dump(0, 5);

        // --- 7. dump_count changed right after the start: ignored
        fill(0);
        dump_count = 1;
        build_exp;
        rx_n = 0;
        i = done_cnt;
        @(posedge clk);
        dump_start <= 1;
        @(posedge clk);
        dump_start <= 0;
        dump_count <= NI;
        running = 1;
        while (done_cnt == i && rx_n < 1000) @(posedge clk);
        repeat (5) @(posedge clk);
        @(negedge clk);
        if (rx_n != n_exp) err("dump_count not sampled at start");
        dump_count = NI;

        fin = 1;
    end
endmodule


module dump_ctrl_tb;
    reg clk = 0;
    always #5 clk = ~clk;

    wire f0, f1;
    wire [31:0] e0w, e1w;

    dump_ctrl_chk #(.NI(4), .NS(3), .TW(16), .DW(8), .NAME("multi")) c0 (.clk(clk), .fin(f0), .errs(e0w));
    dump_ctrl_chk #(.NI(1), .NS(1), .TW(32), .DW(8), .NAME("single")) c1 (.clk(clk), .fin(f1), .errs(e1w));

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
