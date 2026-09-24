// clk_reset_gen.v
//
// Wraps the board's 27 MHz oscillator (+ PLL if/when needed -- 2
// available). Whether a PLL is needed at all for v1, or the unpipelined
// datapath runs off the raw 27 MHz osc, is still open -- ties to Fmax
// once nextpnr's timing report exists.
//
// v1: clk = clk_in. rst is a registered, synchronous, active-high reset:
//   - power-on: the FPGA has no reset at power-up, so the flops below carry
//     initial values (honoured by Gowin/Yosys) -- rst starts high and the
//     stretcher counts it down
//   - button (rst_n_btn, async, active low, bouncy): 2-flop synchronizer,
//     then debounce (a new level is taken after DEBOUNCE_CYCLES stable
//     cycles), then the stretcher: rst stays high while the button is held
//     and POR_CYCLES+1 cycles after btn_clean goes high.
// rst is a register, so its release is synchronous to clk by construction.

module clk_reset_gen #(
    parameter POR_CYCLES = 16,
    parameter DEBOUNCE_CYCLES = 270000
)
(
    input wire clk_in,
    input wire rst_n_btn,
    output wire clk,
    output reg rst = 1'b1
);
    assign clk = clk_in;

    reg [1:0] btn_sync = 2'b11;
    reg btn_clean = 1'b1;
    reg [$clog2(DEBOUNCE_CYCLES+1)-1:0] db_cnt = 0;
    reg [$clog2(POR_CYCLES+1)-1:0] por_cnt = 0;

    wire btn_n = btn_sync[1];

    always @(posedge clk) begin
        btn_sync <= {btn_sync[0], rst_n_btn};

        if (btn_n == btn_clean) begin
            db_cnt <= 0;
        end
        else if (db_cnt == DEBOUNCE_CYCLES-1) begin
            btn_clean <= btn_n;
            db_cnt <= 0;
        end
        else begin
            db_cnt <= db_cnt + 1;
        end

        if (btn_clean == 0) begin
            por_cnt <= 0;
            rst <= 1;
        end
        else if (por_cnt != POR_CYCLES) begin
            por_cnt <= por_cnt + 1;
            rst <= 1;
        end
        else begin
            rst <= 0;
        end
    end

endmodule
