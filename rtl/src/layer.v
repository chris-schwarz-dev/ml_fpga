// layer.v
//
// generate-instantiates WAVE_SIZE physical neuron.v copies, reused across
// TOTAL_WAVES waves to cover all NUM_NEURONS logical neurons (wave-based
// multiplier sharing, per docs/rtl_guidelines.private.md). Applies relu.v
// per neuron (gated by HAS_ACTIVATION) before latching results into
// layer_out.
//
// Owns two weight_bram.v instances (per docs/rtl_guidelines.private.md):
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

module layer #(
    parameter DATA_WIDTH = 8,
    parameter ACC_WIDTH = 24,
    parameter SHIFT_AMOUNT = 12,
    parameter NUM_INPUTS = 196,
    parameter NUM_NEURONS = 64,
    parameter HAS_ACTIVATION = 1,
    parameter WAVE_SIZE = 48,
    // $readmemh paths, resolved relative to where vvp / yosys is run
    parameter WEIGHT_FILE = "",
    parameter BIAS_FILE = ""
) (
    input wire rst,
    input wire start_layer,
    input wire clk,

    input wire [DATA_WIDTH-1:0] x_in,
    output wire [$clog2(NUM_INPUTS+1)-1:0] x_addr,

    output reg layer_done,
    output reg [NUM_NEURONS*DATA_WIDTH-1:0] layer_out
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
    reg start_n;
    reg wave_done_prev;

    genvar i;
    integer k, w;

    // flat arrays (not per-instance hierarchical signals), so they can be
    // indexed with a real runtime variable from inside the always block
    // below -- this is what actually makes wave-to-wave re-routing
    // possible, a fixed generate-time `assign` per instance could not do
    // this, since which layer_out slot a physical instance's result
    // belongs to changes from wave to wave
    wire [DATA_WIDTH-1:0] stage_out [0:WAVE_SIZE-1];
    wire done_arr [0:WAVE_SIZE-1];

    // all WAVE_SIZE active neurons in a wave are lockstep (same shared
    // counter inside each, same start pulse, same NUM_INPUTS cycle
    // count), so checking one representative instance's done is enough
    wire wave_done = done_arr[0];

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

    wire [WAVE_SIZE*DATA_WIDTH-1:0] w_word;
    wire [WAVE_SIZE*ACC_WIDTH-1:0] b_word;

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

    generate
        for (i = 0; i < WAVE_SIZE; i = i + 1) begin : neuron_gen
            wire [DATA_WIDTH-1:0] neuron_out;
            wire neuron_done;

            neuron #(
                .DATA_WIDTH(DATA_WIDTH),
                .ACC_WIDTH(ACC_WIDTH),
                .SHIFT_AMOUNT(SHIFT_AMOUNT),
                .NUM_INPUTS(NUM_INPUTS)
            ) neuron_inst (
                .x_in(x_in),
                .w_in(w_word[i*DATA_WIDTH +: DATA_WIDTH]),
                .b_in(b_word[i*ACC_WIDTH +: ACC_WIDTH]),
                .clk(clk),
                .rst(rst),
                .start(start_n),
                .out(neuron_out),
                .done(neuron_done)
            );

            assign done_arr[i] = neuron_done;

            if (HAS_ACTIVATION == 1) begin : gen_relu
                relu #(.DATA_WIDTH(DATA_WIDTH)) relu_inst (
                    .in(neuron_out),
                    .out(stage_out[i])
                );
            end
            else begin : gen_passthrough
                assign stage_out[i] = neuron_out;
            end
        end
    endgenerate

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
            if (wave_done && !wave_done_prev) begin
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
                            if (wave_counter == w) begin
                                layer_out[(w * WAVE_SIZE + k) * DATA_WIDTH +: DATA_WIDTH] <= stage_out[k];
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
