//==============================================================================
// sync_fifo.v
//   Small first-word-fall-through synchronous FIFO used as the host result
//   / event queue.  The host may keep res_rd de-asserted for up to 48
//   settlement beats (and the queue is sized with margin for the stated event
//   rate); every state-change event is retained until the host drains it.
//
//   Depth is 2**AW (default 64), width parameterizable.  dout is the head
//   word combinationally (FWFT); asserting rd for one clk cycle pops it.
//==============================================================================
module sync_fifo #(
    parameter integer WIDTH = 128,
    parameter integer AW    = 6          // depth = 2**AW = 64
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              wr,
    input  wire [WIDTH-1:0]  din,
    input  wire              rd,
    output wire [WIDTH-1:0]  dout,
    output wire              empty,
    output wire              full,
    output wire [AW:0]       count
);
    localparam integer DEPTH = (1 << AW);

    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [AW:0]      cnt;
    reg [AW-1:0]    wp;
    reg [AW-1:0]    rp;

    assign empty = (cnt == {(AW+1){1'b0}});
    assign full  = (cnt == DEPTH[AW:0]);
    assign count = cnt;
    assign dout  = mem[rp];

    wire do_wr = wr && !full;
    wire do_rd = rd && !empty;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cnt <= {(AW+1){1'b0}};
            wp  <= {AW{1'b0}};
            rp  <= {AW{1'b0}};
        end else begin
            case ({do_wr, do_rd})
                2'b10: begin
                    mem[wp] <= din;
                    wp      <= wp + 1'b1;
                    cnt     <= cnt + 1'b1;
                end
                2'b01: begin
                    rp  <= rp + 1'b1;
                    cnt <= cnt - 1'b1;
                end
                2'b11: begin
                    // Simultaneous push and pop: occupancy unchanged.
                    mem[wp] <= din;
                    wp      <= wp + 1'b1;
                    rp      <= rp + 1'b1;
                end
                default: ;
            endcase
        end
    end
endmodule

//==============================================================================
// window_timer.v
//   Models the protocol rule that a settlement window closes every 256
//   collection beats.  The actual close action for a month is issued by the
//   acceptance/close command path; this free-running tick gives the window
//   cadence and a observable beat reference.
//==============================================================================
module window_timer #(
    parameter integer PERIOD = 256
) (
    input  wire clk,
    input  wire rst_n,
    output reg  tick
);
    reg [15:0] cnt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cnt  <= 16'd0;
            tick <= 1'b0;
        end else if (cnt == PERIOD - 1) begin
            cnt  <= 16'd0;
            tick <= 1'b1;
        end else begin
            cnt  <= cnt + 16'd1;
            tick <= 1'b0;
        end
    end
endmodule
