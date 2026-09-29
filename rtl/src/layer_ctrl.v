// layer_ctrl.v
//
// Per-layer controller: addressing FSM, wave sequencing and the layer_out
// latch, plus this layer's weight/bias BRAMs. It owns no neurons -- it drives
// its start_n/w_word/b_word (and x_in, via network.v) into the shared
// neuron_pool.v, which muxes the active layer's signals, and latches the
// pool's stage_out. Only the active layer's controller acts on the pool's
// wave_done (active=0: the wave-end action is suppressed; the done-edge
// tracker keeps following the pool so a layer never sees a false edge when
// it becomes active).
//
// Owns two weight_bram.v instances:
//   weights: one WAVE_SIZE*DATA_WIDTH word per (wave, input j),
//            address = wave*NUM_INPUTS + j, DEPTH = TOTAL_WAVES*NUM_INPUTS
//   biases:  one WAVE_SIZE*ACC_WIDTH word per wave, address = wave
// Slot k of a word feeds physical neuron k. Final partial wave's unused
// slots are zero padding in the .hex files (their results are never
// latched anyway). Write ports tied off -- UART weight reload is v2.
//
// x_in is a single shared/broadcast port on purpose -- all active neurons
// in a wave consume the same input value each cycle, only their weights
// differ.
//
// x_addr contract: x_addr is the index of the input the neurons will
// consume one cycle AFTER the next clock edge -- i.e. the source of x_in
// must have 1-cycle registered-read latency (like a BRAM: x_in <=
// mem[x_addr] on posedge), the same latency the internal weight BRAM
// has. x_addr is don't-care while a wave is done/idle.

module layer_ctrl #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter NUM_INPUTS = 196,
    parameter NUM_NEURONS = 64,
    parameter WAVE_SIZE = 48,
    parameter POOL_LANES = 48,
    // number of layer_out banks (ping-pong): the latch writes bank wr_bank,
    // layer_out is BANKS copies of NUM_NEURONS*DATA_WIDTH, bank b at
    // [b*NUM_NEURONS*DATA_WIDTH +: NUM_NEURONS*DATA_WIDTH]
    parameter BANKS = 1,
    // $readmemh paths, resolved relative to where vvp / yosys is run
    parameter WEIGHT_FILE = "",
    parameter BIAS_FILE = ""
) (
    input wire rst,
    input wire start_layer,
    input wire clk,
    input wire active,
    // bank the wave-end latch writes; sampled at each latch, so it must not
    // change while this layer is running (ignored when BANKS = 1)
    input wire wr_bank,

    output wire [$clog2(NUM_INPUTS+1)-1:0] x_addr,

    // to/from neuron_pool.v
    input wire pool_done,
    input wire [POOL_LANES*DATA_WIDTH-1:0] pool_out,
    output wire [WAVE_SIZE*DATA_WIDTH-1:0] w_word,
    output wire [WAVE_SIZE*ACC_WIDTH-1:0] b_word,
    output reg start_n,

    output reg layer_done,
    output reg [BANKS*NUM_NEURONS*DATA_WIDTH-1:0] layer_out
);

    // how many waves it takes to cover all NUM_NEURONS, WAVE_SIZE at a
    // time -- elaboration-time constant (both operands are parameters),
    // computed with the standard ceiling-of-integer-division idiom since
    // Verilog has no $ceil
    localparam TOTAL_WAVES = (NUM_NEURONS + WAVE_SIZE - 1) / WAVE_SIZE;

    // memory shapes -- same >= 1 bit clamp as weight_bram.v's ADDR_WIDTH,
    // so these match what the instances derive for themselves
    localparam W_DEPTH = TOTAL_WAVES * NUM_INPUTS;
    localparam W_ADDR_WIDTH = (W_DEPTH > 1) ? $clog2(W_DEPTH) : 1;
    localparam B_ADDR_WIDTH = (TOTAL_WAVES > 1) ? $clog2(TOTAL_WAVES) : 1;
    localparam IDX_WIDTH = $clog2(NUM_INPUTS+1);

    reg [$clog2(TOTAL_WAVES+1)-1:0] wave_counter;
    reg wave_done_prev;

    integer k, w, b;

    // flat arrays (not per-instance hierarchical signals), so they can be
    // indexed with a real runtime variable from inside the always block
    // below -- this is what actually makes wave-to-wave re-routing
    // possible, a fixed generate-time `assign` per instance could not do
    // this, since which layer_out slot a physical instance's result
    // belongs to changes from wave to wave
    wire wave_done = pool_done;

    // --- weight/bias addressing -------------------------------------------
    //
    // in_idx mirrors every neuron's internal counter exactly (same reset,
    // same start_n clear, same "count while not done" rule), so it always
    // equals the index of the input the neurons consume at the NEXT edge.
    // BRAM read is 1-cycle latency, so the address has to be one step
    // ahead of that: in_idx_next is what in_idx (and every neuron's
    // counter) will be after the next edge.
    reg [IDX_WIDTH-1:0] in_idx;
    wire [IDX_WIDTH-1:0] in_idx_next = (rst == 1 || start_n == 1) ? 0
                                     : (wave_done == 1)           ? in_idx
                                     :                              in_idx + 1;

    // wave * NUM_INPUTS kept as a running register (advanced by
    // NUM_INPUTS per wave) rather than multiplied out, so synthesis can't
    // spend one of the 48 hard multipliers on address arithmetic
    reg [W_ADDR_WIDTH-1:0] w_base;

    // forced to 0 during rst: wave_counter/w_base are still X (sim) /
    // stale on the reset edge itself, but the neurons auto-start on the
    // very next edge after rst, so the word read on the reset edge is the
    // first one consumed. After the final wave, w_base + in_idx_next
    // points one past the end -- harmless, the neurons are done and
    // don't consume it.
    wire [W_ADDR_WIDTH-1:0] w_rd_addr = (rst == 1) ? 0 : w_base + in_idx_next;
    wire [B_ADDR_WIDTH-1:0] b_rd_addr = (rst == 1) ? 0 : wave_counter[B_ADDR_WIDTH-1:0];

    assign x_addr = in_idx_next;


    always @(posedge clk) begin
        if (rst == 1 || start_n == 1)
            in_idx <= 0;
        else if (wave_done == 0)
            in_idx <= in_idx + 1;
    end

    weight_bram #(
        .WIDTH(WAVE_SIZE*DATA_WIDTH),
        .DEPTH(W_DEPTH),
        .INIT_FILE(WEIGHT_FILE)
    ) w_bram (
        .clk(clk),
        .we(1'b0),
        .wr_addr({W_ADDR_WIDTH{1'b0}}),
        .wr_data({WAVE_SIZE*DATA_WIDTH{1'b0}}),
        .rd_addr(w_rd_addr),
        .rd_data(w_word)
    );

    // bias word only changes once per wave: wave_counter changes on the
    // wave-transition edge, the read lands one edge later (the same edge
    // the neurons see start_n), and the first accumulate is the edge after
    // that -- so b_in is stable for every accumulate of the wave
    //
    // RAM_STYLE "logic": this memory is very wide and very shallow
    // (WAVE_SIZE*ACC_WIDTH x TOTAL_WAVES), and BSRAM block count scales
    // with width, not depth -- as block RAM, layer 1's 1152 x 2 biases
    // took 18 of the 46 blocks for 2,304 bits (docs/build_log.md
    // 2026-09-25). As logic it becomes a small constant table.
    weight_bram #(
        .WIDTH(WAVE_SIZE*ACC_WIDTH),
        .DEPTH(TOTAL_WAVES),
        .INIT_FILE(BIAS_FILE),
        .RAM_STYLE("logic")
    ) b_bram (
        .clk(clk),
        .we(1'b0),
        .wr_addr({B_ADDR_WIDTH{1'b0}}),
        .wr_data({WAVE_SIZE*ACC_WIDTH{1'b0}}),
        .rd_addr(b_rd_addr),
        .rd_data(b_word)
    );

    always @(posedge clk) begin
        if (rst == 1) begin
            layer_done     <= 0;
            wave_counter   <= 0;
            w_base         <= 0;
            start_n        <= 0;
            wave_done_prev <= 1;
        end
        else if (start_layer == 1) begin
            // begin the first wave: neurons see start=1 next edge, real
            // accumulation begins the edge after that (same start/done
            // timing contract as neuron.v itself)
            layer_done     <= 0;
            wave_counter   <= 0;
            w_base         <= 0;
            start_n        <= 1;
            // 1, not 0: the neurons still hold done=1 from the previous
            // computation until they see start_n one edge later -- with
            // prev=0 that stale done would look like a rising edge and
            // latch the previous image's outputs as wave 0's results
            wave_done_prev <= 1;
        end
        else begin
            // default: start_n stays low unless a wave transition below
            // overrides it later in this same block (last non-blocking
            // assignment to a signal within one always-block invocation
            // is the one that takes effect)
            start_n        <= 0;
            wave_done_prev <= wave_done;

            // rising-edge detection: done/wave_done are level signals
            // that stay high until the next start, so this must react
            // to the 0->1 transition, not the level being 1, or this
            // block would re-fire every single cycle wave_done stays high
            if (active && wave_done && !wave_done_prev) begin
                // loop over waves too, so every layer_out index is an
                // elaboration-time constant and only the enable
                // (wave_counter == w) is runtime. Indexing with
                // wave_counter directly made Yosys build a full-width
                // barrel shifter per neuron slot (~21.8k LUTs in layer 1,
                // see docs/build_log.md 2026-09-25)
                for (w = 0; w < TOTAL_WAVES; w = w + 1) begin
                    for (k = 0; k < WAVE_SIZE; k = k + 1) begin
                        // guard against the final, partial wave: when
                        // NUM_NEURONS isn't an exact multiple of WAVE_SIZE,
                        // some physical instances in the last wave don't
                        // correspond to any real logical neuron -- their
                        // results must not be latched anywhere. Kept as
                        // its own (constant) if, not &&-ed with the
                        // runtime wave check, so Yosys prunes the body
                        // before it ever sees the out-of-range index
                        if ((w * WAVE_SIZE + k) < NUM_NEURONS) begin
                            for (b = 0; b < BANKS; b = b + 1) begin
                                if (wave_counter == w && (BANKS == 1 || wr_bank == b)) begin
                                    layer_out[(b * NUM_NEURONS + w * WAVE_SIZE + k) * DATA_WIDTH +: DATA_WIDTH] <= pool_out[k*DATA_WIDTH +: DATA_WIDTH];
                                end
                            end
                        end
                    end
                end

                if (wave_counter == TOTAL_WAVES - 1) begin
                    // that was the last wave
                    layer_done <= 1;
                end
                else begin
                    // more waves remain: advance and re-trigger the same
                    // WAVE_SIZE physical instances for the next wave
                    wave_counter <= wave_counter + 1;
                    w_base       <= w_base + NUM_INPUTS;
                    start_n      <= 1;
                end
            end
        end
    end

endmodule
