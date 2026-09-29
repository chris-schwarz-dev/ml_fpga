// sequencer.v
//
// Walks the preloaded image_bram.v batch back-to-back with no host
// round-trip, feeds network.v, latches results into result_buffer.v.
// Fixed counter-driven schedule -- must stay data-independent to
// preserve the determinism claim (identical cycle count per image).
//
// single: sampled when run is accepted. 1 = run exactly one image (UART-
// streamed mode, cmd_ctrl.v), 0 = the whole NUM_IMAGES batch. Timing per
// image is the same either way.


module sequencer #(
    parameter NUM_IMAGES = 50,
    parameter NUM_LAYERS = 3
)
(
    input wire clk,
    input wire rst,
    input wire run,
    input wire single,
    input wire [NUM_LAYERS-1:0] l_done,
    
    output reg [NUM_LAYERS-1:0] l_start,
    output reg [NUM_LAYERS-1:0] l_done_evt,
    output reg next_image,
    output reg clear,
    output reg run_done,
    output wire busy,
    output reg in_flight,
    output wire [$clog2(NUM_LAYERS)-1:0] active_layer,
    // layer-1 output ping-pong bank, image parity within a run (0 for the
    // first image); changes only between images
    output reg bank
);

    localparam IDLE = 3'd0, CLEAR = 3'd1, START = 3'd2, WAIT = 3'd3, FINISH = 3'd4;
    reg [2:0] state;
    reg [$clog2(NUM_LAYERS)-1:0] layer;
    reg [NUM_LAYERS-1:0] l_done_prev;
    reg [$clog2(NUM_IMAGES):0] img;
    reg single_r;

    assign busy = (state!= IDLE);
    assign active_layer = layer;

    always @(posedge clk) begin
        if (rst==1) begin
            state <= IDLE;
            next_image <= 0;
            clear <= 0;
            run_done <= 0;

            in_flight <= 0;
            l_start <= 0;
            l_done_evt <= 0;
            layer <= 0;
            bank <= 0;
            img <= 0;
            l_done_prev <=0;
            single_r <= 0;



        end
        else begin
            next_image <= 0;
            clear <= 0;
            run_done <= 0;
            l_done_prev <= l_done;
            l_start <=0 ;
            l_done_evt <=0;

            case (state)
                default : state <= IDLE;
                IDLE: begin
                    if (run==1) begin
                        single_r <= single;
                        state <= CLEAR;
                    end
                end
                CLEAR: begin
                    clear <=1;
                    layer <=0;
                    bank <= 0;
                    img <= 0;
                    state <= START;
                end
                START: begin
                    l_start[layer]<=1;
                    if (layer==0) begin 
                        in_flight<=1;
                    end
                    state <=WAIT;
                end
                WAIT: begin
                    if (l_done[layer]==1 && !l_done_prev[layer]) begin
                        l_done_evt[layer] <=1;
                        if (layer != NUM_LAYERS - 1) begin
                            layer <= layer +1;
                            state <= START;
                        end
                        else begin
                            in_flight <= 0;
                            next_image <= 1;
                            if (single_r==1 || img==NUM_IMAGES-1) begin
                                state <= FINISH;
                            end
                            else begin
                                img <= img +1; 
                                bank <= ~bank;
                                layer <= 0;
                                state <= START;
                            end
                        end
                    end
                end
                FINISH: begin
                    run_done <= 1;
                    state <= IDLE;
                end

            endcase
        end
            
    end

endmodule