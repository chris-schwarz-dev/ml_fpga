// clk_reset_gen.v
//
// Wraps the board's 27 MHz oscillator (+ PLL if/when needed -- 2
// available). Whether a PLL is needed at all for v1, or the unpipelined
// datapath runs off the raw 27 MHz osc, is still open -- ties to Fmax
// once nextpnr's timing report exists.
