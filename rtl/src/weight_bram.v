// weight_bram.v
//
// Generic $readmemh-initialized memory wrapper (weights + wide/ACC_WIDTH
// biases), writable from day one (write-enable/addr/data port present
// even though v1 never drives it live). Parameterized by depth/width so
// layer.v can instantiate one sized for its own NUM_INPUTS x NUM_NEURONS.
//
// Knows nothing about neurons/waves -- layer.v decides what a word means.
// Intended use (see docs/rtl_guidelines.private.md): two instances per
// layer --
//   weights: WIDTH = WAVE_SIZE*DATA_WIDTH, DEPTH = TOTAL_WAVES*NUM_INPUTS,
//            address = wave*NUM_INPUTS + input_index
//   biases:  WIDTH = WAVE_SIZE*ACC_WIDTH,  DEPTH = TOTAL_WAVES,
//            address = wave
// Slot k of a word (neuron k of the wave) is word[k*SLOT +: SLOT], i.e.
// slot 0 is the RIGHTMOST hex digits of each line in the .hex file.
//
// Read is synchronous: rd_addr sampled at edge n, rd_data valid after
// edge n (1-cycle latency). Required for Gowin BSRAM inference -- an
// asynchronous read would synthesize to flip-flops + muxes instead.
//
// Read and write to the same address in the same cycle: rd_data is
// undefined (old or new data, tool-dependent). Harmless in v1, since the
// write port is never driven.

module weight_bram #(
    parameter WIDTH = 8,
    parameter DEPTH = 196,
    parameter INIT_FILE = "",
    // Yosys ram_style: "block" (BSRAM) by default; "logic" for wide,
    // shallow memories where BSRAM would waste whole blocks on width
    parameter RAM_STYLE = "block",
    // derived, don't override -- declared here rather than as a localparam
    // because the port list below needs it, and Verilog-2005 only allows
    // localparam in the module body. $clog2(1) == 0 would give a zero-width
    // address bus, which is illegal -- happens for the bias memory whenever
    // a layer fits in one wave (TOTAL_WAVES == 1), so clamp to >= 1 bit
    parameter ADDR_WIDTH = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input wire clk,

    // write port -- tied off (we = 0) in v1, reserved for UART weight reload
    input wire we,
    input wire [ADDR_WIDTH-1:0] wr_addr,
    input wire [WIDTH-1:0] wr_data,

    // read port
    input wire [ADDR_WIDTH-1:0] rd_addr,
    output reg [WIDTH-1:0] rd_data
);

    // no reset on mem on purpose: BRAM contents can't be reset, and a reset
    // loop here would stop Yosys from mapping this to BSRAM.
    // no_rw_check: tells Yosys the same-address read/write collision case
    // doesn't matter (see header). Without it, Yosys builds bypass logic to
    // emulate exact collision behavior -- measured at layer-1 size (384 x
    // 392): 11 BSRAM + 779 DFFs without it, 11 BSRAM + 0 DFFs with it.
    (* ram_style = RAM_STYLE, no_rw_check *)
    reg [WIDTH-1:0] mem [0:DEPTH-1];

    // $readmemh path is resolved relative to the directory vvp / yosys is
    // run from, not relative to this file
    initial begin
        if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
    end

    always @(posedge clk) begin
        if (we == 1) mem[wr_addr] <= wr_data;
        rd_data <= mem[rd_addr];
    end

endmodule
