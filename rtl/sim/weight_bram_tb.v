// weight_bram_tb.v
//
// Testbench for weight_bram.v. Two instances:
//   - wbram: shaped like a real layer's weight memory (WAVE_SIZE=3 slots
//     of 8 bits, 2 waves x 4 inputs = 8 words), initialized from
//     weight_bram_tb.hex. Checks $readmemh loading, the slot layout
//     convention (slot 0 = rightmost hex digits, padding slot = 0), exact
//     1-cycle read latency at full back-to-back read rate, stable output
//     while the address is held, we gating, and write-then-read.
//   - bbram: shaped like a bias memory for a layer that fits in one wave
//     (DEPTH=1), no INIT_FILE. Mainly checks that the DEPTH=1 address-
//     width clamp elaborates, plus a write/read round trip.
//
// Not tested on purpose: read and write to the same address in the same
// cycle -- undefined by weight_bram.v's contract.
//
// Timing convention: DUT inputs are driven with non-blocking assignments
// right after @(posedge clk) (avoids the race found in layer_tb.v), and
// rd_data is checked at the following negedge, half a cycle after it
// settled.
//
// $readmemh resolves INIT_FILE relative to where vvp is run, so run from
// rtl/sim:
//   iverilog -o weight_bram_tb.vvp weight_bram_tb.v ../src/weight_bram.v
//   vvp weight_bram_tb.vvp

module weight_bram_tb;

    localparam DATA_WIDTH = 8;
    localparam BIAS_WIDTH = 16;
    localparam NUM_INPUTS = 4;
    localparam NUM_NEURONS = 5;
    localparam WAVE_SIZE = 3;
    localparam TOTAL_WAVES = (NUM_NEURONS + WAVE_SIZE - 1) / WAVE_SIZE;

    localparam WIDTH = WAVE_SIZE * DATA_WIDTH;
    localparam DEPTH = TOTAL_WAVES * NUM_INPUTS;
    localparam ADDR_WIDTH = $clog2(DEPTH);

    localparam B_WIDTH = WAVE_SIZE * BIAS_WIDTH;

    // slot values chosen so every slot differs from its neighbors: a
    // mis-sliced or mis-ordered word can't pass by accident
    localparam [WIDTH-1:0] WR_VAL = 24'hA55A7E;
    // +max / -min / 1 in the three 16-bit slots
    localparam [B_WIDTH-1:0] B_VAL = 48'h7FFF_8000_0001;

    reg clk;

    reg we;
    reg [ADDR_WIDTH-1:0] wr_addr;
    reg [WIDTH-1:0] wr_data;
    reg [ADDR_WIDTH-1:0] rd_addr;
    wire [WIDTH-1:0] rd_data;

    reg b_we;
    reg [B_WIDTH-1:0] b_wr_data;
    wire [B_WIDTH-1:0] b_rd_data;

    integer a;
    integer fail_count;

    weight_bram #(
        .WIDTH(WIDTH),
        .DEPTH(DEPTH),
        .INIT_FILE("weight_bram_tb.hex")
    ) wbram (
        .clk(clk),
        .we(we),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_addr(rd_addr),
        .rd_data(rd_data)
    );

    weight_bram #(
        .WIDTH(B_WIDTH),
        .DEPTH(1)
    ) bbram (
        .clk(clk),
        .we(b_we),
        .wr_addr(1'b0),
        .wr_data(b_wr_data),
        .rd_addr(1'b0),
        .rd_data(b_rd_data)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // safety net -- fails loudly instead of hanging forever
    initial begin
        #200;
        $display("FAIL: timed out");
        $finish;
    end

    // same formula weight_bram_tb.hex was written from; neurons past
    // NUM_NEURONS are the final wave's padding slots, which must read 0
    function [DATA_WIDTH-1:0] exp_w;
        input integer n;
        input integer j;
        begin
            if (n >= NUM_NEURONS)
                exp_w = 0;
            else
                exp_w = ((n % 2) ? 8'h80 : 8'h00) | (n << 4) | j;
        end
    endfunction

    // compare every slot of rd_data against the original init contents
    // of address addr
    task check_word;
        input integer addr;
        integer k;
        integer n;
        integer j;
        begin
            j = addr % NUM_INPUTS;
            for (k = 0; k < WAVE_SIZE; k = k + 1) begin
                n = (addr / NUM_INPUTS) * WAVE_SIZE + k;
                if (rd_data[k*DATA_WIDTH +: DATA_WIDTH] !== exp_w(n, j)) begin
                    $display("FAIL: addr %0d slot %0d (neuron %0d, input %0d) = %h, expected %h",
                             addr, k, n, j, rd_data[k*DATA_WIDTH +: DATA_WIDTH], exp_w(n, j));
                    fail_count = fail_count + 1;
                end
            end
        end
    endtask

    initial begin
        fail_count = 0;
        we = 0;
        wr_addr = 0;
        wr_data = 0;
        rd_addr = 0;
        b_we = 0;
        b_wr_data = 0;

        // --- 1. init contents + 1-cycle latency, one new address per cycle
        // (how layer.v will use it). Address a goes in after edge n, so
        // its data must be on rd_data after edge n+1 -- checked one
        // iteration later. Every word differs from its neighbors, so a
        // 0-cycle (async) or 2-cycle read returns the wrong word and fails.
        for (a = 0; a <= DEPTH; a = a + 1) begin
            @(posedge clk);
            if (a < DEPTH) rd_addr <= a;
            @(negedge clk);
            if (a >= 1) check_word(a - 1);
        end

        // --- 2. output stays stable while the address is held (the bias
        // memory is read once per wave and relied on for the whole wave)
        @(posedge clk);
        rd_addr <= 6;
        @(posedge clk);
        repeat (4) begin
            @(negedge clk);
            check_word(6);
        end

        // --- 3. we=0: wr_addr/wr_data driven, but nothing gets written
        @(posedge clk);
        wr_addr <= 5;
        wr_data <= WR_VAL;
        rd_addr <= 5;
        @(posedge clk);
        @(negedge clk);
        check_word(5);

        // --- 4. write to 5 while reading 4, then read 5 back, then check
        // neighbor 6 wasn't touched
        @(posedge clk);
        we <= 1;
        rd_addr <= 4;
        @(posedge clk);               // write to 5 happens on this edge
        we <= 0;
        rd_addr <= 5;
        @(negedge clk);
        check_word(4);                // read of 4 unaffected by the write
        @(posedge clk);
        rd_addr <= 6;
        @(negedge clk);
        if (rd_data !== WR_VAL) begin
            $display("FAIL: addr 5 after write = %h, expected %h", rd_data, WR_VAL);
            fail_count = fail_count + 1;
        end
        @(posedge clk);
        @(negedge clk);
        check_word(6);

        // --- 5. DEPTH=1 instance: read and write always hit the same
        // (only) address, so skip the write edge's own read (undefined)
        // and check one edge later
        @(posedge clk);
        b_we <= 1;
        b_wr_data <= B_VAL;
        @(posedge clk);               // write happens on this edge
        b_we <= 0;
        @(posedge clk);
        @(negedge clk);
        if (b_rd_data !== B_VAL) begin
            $display("FAIL: DEPTH=1 instance = %h, expected %h", b_rd_data, B_VAL);
            fail_count = fail_count + 1;
        end

        if (fail_count == 0)
            $display("ALL PASS");

        $finish;
    end

endmodule
