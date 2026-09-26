// clk_reset_gen.v
//
// Wraps the board's 27 MHz oscillator, optionally through one of the two
// rPLL hard blocks.
//
// Clock:
//   USE_PLL = 0: clk = clk_in (27 MHz), the default.
//   USE_PLL = 1: clk = rPLL output,
//                f = f_in * (FBDIV_SEL+1) / (IDIV_SEL+1), VCO = f * ODIV_SEL.
//                Datasheet limits (DS226, C8/I7): PFD = f_in/(IDIV_SEL+1)
//                3-500 MHz, VCO 500-1250 MHz, output 3.9-625 MHz. Defaults
//                give 27 * 11/3 = 99 MHz (PFD 9 MHz, VCO 792 MHz). The top
//                level derives CLK_HZ from the same parameters.
//                rPLL is a blackbox in Yosys' simulation library, so for
//                simulation (no `SYNTHESIS) a stand-in passes clk_in through
//                and raises lock after SIM_LOCK_CYCLES cycles.
//
// rst is a registered, synchronous, active-high reset:
//   - power-on: the FPGA has no reset at power-up, so the flops below carry
//     initial values (honoured by Gowin/Yosys) -- rst starts high and the
//     stretcher counts it down
//   - button (rst_n_btn, async, active low, bouncy): 2-flop synchronizer,
//     then debounce (a new level is taken after DEBOUNCE_CYCLES stable
//     cycles), then the stretcher: rst stays high while the button is held
//     and POR_CYCLES+1 cycles after btn_clean goes high.
//   - USE_PLL = 1 only: PLL lock, 2-flop synchronized (LOCK isn't generated
//     in the clk domain). While not locked, rst is held like a pressed
//     button; it releases POR_CYCLES+1 cycles after lock is seen. With
//     USE_PLL = 0 there is no lock path at all, so timing is unchanged.
// All counters run on clk, so DEBOUNCE_CYCLES must be given for the clk
// frequency (the top level derives it from CLK_HZ).
// rst is a register, so its release is synchronous to clk by construction.

module clk_reset_gen #(
    parameter POR_CYCLES = 16,
    parameter DEBOUNCE_CYCLES = 270000,
    parameter USE_PLL = 0,
    parameter IDIV_SEL = 2,
    parameter FBDIV_SEL = 10,
    parameter ODIV_SEL = 8,
    parameter SIM_LOCK_CYCLES = 20
)
(
    input wire clk_in,
    input wire rst_n_btn,
    output wire clk,
    output reg rst = 1'b1
);

    wire pll_ok;

    generate
        if (USE_PLL != 0) begin : g_pll
            wire lock;
`ifdef SYNTHESIS
            rPLL #(
                .FCLKIN("27"),
                .IDIV_SEL(IDIV_SEL),
                .FBDIV_SEL(FBDIV_SEL),
                .ODIV_SEL(ODIV_SEL),
                .DEVICE("GW2AR-18C")
            ) u_pll (
                .CLKIN(clk_in), .CLKFB(1'b0), .RESET(1'b0), .RESET_P(1'b0),
                .FBDSEL(6'd0), .IDSEL(6'd0), .ODSEL(6'd0),
                .PSDA(4'd0), .DUTYDA(4'd0), .FDLY(4'd0),
                .CLKOUT(clk), .LOCK(lock),
                .CLKOUTP(), .CLKOUTD(), .CLKOUTD3()
            );
`else
            // simulation stand-in: same frequency as clk_in, lock after a delay
            reg [$clog2(SIM_LOCK_CYCLES+1)-1:0] sim_cnt = 0;
            assign clk = clk_in;
            assign lock = (sim_cnt == SIM_LOCK_CYCLES);
            always @(posedge clk_in)
                if (sim_cnt != SIM_LOCK_CYCLES) sim_cnt <= sim_cnt + 1;
`endif
            reg [1:0] lock_sync = 2'b00;
            always @(posedge clk) lock_sync <= {lock_sync[0], lock};
            assign pll_ok = lock_sync[1];
        end
        else begin : g_nopll
            assign clk = clk_in;
            assign pll_ok = 1'b1;
        end
    endgenerate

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

        if (btn_clean == 0 || pll_ok == 0) begin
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
