// cycle_counter.v
//
// Free-running counter, started on first BRAM-loop input-valid, latched
// on last output-valid, read back over UART alongside results. Used to
// verify the identical-cycle-count-per-image determinism claim.


module cycle_counter #(
    parameter WIDTH=32
)
(
    input wire clk,
    input wire rst,
    input wire clear,
    output reg [WIDTH-1:0] now
);

    always @(posedge clk) begin 
        if (rst==1) begin
            now <= 0;
        end
        else begin
            if (clear==1) begin
                now <=0;
            end 
            else begin 
                now <= now +1;
            end
        end
    end


endmodule