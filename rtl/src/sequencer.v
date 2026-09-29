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
//
// Two-track overlap (v2 M3): track A runs layer 1 of image i on pool A while
// track B runs layers 2 and 3 of image i-1 on pool B. B takes image i once A
// finishes layer 1 and B is free; A starts image i+1 only after that hand-off,
// so bank (i+1)%2 of the layer-1 output is no longer being read. next_image
// fires at layer-1 done (the image memory is no longer needed by then).
// Per stage, start/done events stay in image order.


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
    // layer that owns pool B (1 or 2)
    output reg [$clog2(NUM_LAYERS)-1:0] active_layer,
    // layer-1 output ping-pong banks: A writes bank_a (parity of the image
    // in layer 1), layer 2 reads bank_b (parity of the image in B)
    output reg bank_a,
    output reg bank_b
);

    localparam IDLE = 2'd0, CLEAR = 2'd1, RUN = 2'd2, FINISH = 2'd3;
    localparam CW = $clog2(NUM_IMAGES) + 1;
    reg [1:0] state;
    reg [NUM_LAYERS-1:0] l_done_prev;
    reg single_r;
    reg [CW-1:0] a_img;     // images whose layer 1 has been started
    reg [CW-1:0] b_img;     // images that finished layer 3
    reg a_busy;             // layer 1 running
    reg a_ready;            // layer 1 done, waiting for B to take the image
    reg b_busy;             // layer 2 or 3 running

    wire [CW-1:0] total = single_r ? {{(CW-1){1'b0}}, 1'b1} : NUM_IMAGES;
    wire a_more = (a_img != total);
    wire a_edge = l_done[0] && !l_done_prev[0];
    wire b_edge = l_done[active_layer] && !l_done_prev[active_layer];

    assign busy = (state != IDLE);

    always @(posedge clk) begin
        if (rst==1) begin
            state <= IDLE;
            next_image <= 0;
            clear <= 0;
            run_done <= 0;
            in_flight <= 0;
            l_start <= 0;
            l_done_evt <= 0;
            active_layer <= 1;
            bank_a <= 0;
            bank_b <= 0;
            a_img <= 0;
            b_img <= 0;
            a_busy <= 0;
            a_ready <= 0;
            b_busy <= 0;
            l_done_prev <= 0;
            single_r <= 0;
        end
        else begin
            next_image <= 0;
            clear <= 0;
            run_done <= 0;
            l_done_prev <= l_done;
            l_start <= 0;
            l_done_evt <= 0;

            case (state)
                default : state <= IDLE;
                IDLE: begin
                    if (run==1) begin
                        single_r <= single;
                        state <= CLEAR;
                    end
                end
                CLEAR: begin
                    clear <= 1;
                    active_layer <= 1;
                    bank_a <= 0;
                    bank_b <= 0;
                    a_img <= 0;
                    b_img <= 0;
                    a_busy <= 0;
                    a_ready <= 0;
                    b_busy <= 0;
                    state <= RUN;
                end
                RUN: begin
                    // track A: layer 1
                    if (a_busy && a_edge) begin
                        l_done_evt[0] <= 1;
                        next_image <= 1;
                        a_busy <= 0;
                        a_ready <= 1;
                    end
                    else if (!a_busy && !a_ready && a_more) begin
                        l_start[0] <= 1;
                        a_busy <= 1;
                        bank_a <= a_img[0];
                        a_img <= a_img + 1;
                        in_flight <= 1;
                    end

                    // hand-off A -> B
                    if (a_ready && !b_busy) begin
                        l_start[1] <= 1;
                        active_layer <= 1;
                        bank_b <= bank_a;
                        b_busy <= 1;
                        a_ready <= 0;
                    end

                    // track B: layers 2 then 3
                    if (b_busy && b_edge) begin
                        l_done_evt[active_layer] <= 1;
                        if (active_layer == 1) begin
                            active_layer <= 2;
                            l_start[2] <= 1;
                        end
                        else begin
                            b_busy <= 0;
                            b_img <= b_img + 1;
                            if (b_img + 1 == total) begin
                                in_flight <= 0;
                                state <= FINISH;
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
