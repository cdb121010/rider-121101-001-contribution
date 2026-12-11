//==============================================================================
// cdc_sync.v
//   Clock-domain crossing primitives for the pension-subsidy collector.
//
//   sync2        : classic two-flop level synchronizer.
//   reset_sync   : asynchronous assert, synchronous de-assert reset.
//   cdc_req_rsp  : single-flight asynchronous request/response transaction
//                  channel.  The source side (a platform clock or the fund
//                  receipt clock) presents a payload and a valid/ready push; the
//                  request toggle crosses into the collection clock domain,
//                  the engine services the sticky core request and returns a
//                  4-bit reason code on a second toggle handshake.  Data is
//                  held stable by the source until the response returns, so the
//                  toggle handshake guarantees safe multi-bit transfer.
//
//   The channel is deliberately single-flight per physical port: a platform
//   never has two outstanding batches on one clock domain.  The product top
//   instantiates one channel per independent platform clock and one for the
//   fund-receipt clock.  All code is synthesizable Verilog-2001.
//==============================================================================

module sync2 #(
    parameter integer WIDTH = 1
) (
    input  wire             clk,
    input  wire             rst_n,
    input  wire [WIDTH-1:0] d,
    output reg  [WIDTH-1:0] q
);
    reg [WIDTH-1:0] s1;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1 <= {WIDTH{1'b0}};
            q  <= {WIDTH{1'b0}};
        end else begin
            s1 <= d;
            q  <= s1;
        end
    end
endmodule

//------------------------------------------------------------------------------
// Reset synchronizer: reset is asserted asynchronously and released
// synchronously to the destination clock.
//------------------------------------------------------------------------------
module reset_sync (
    input  wire clk,
    input  wire rst_n_async,
    output wire rst_n_sync
);
    reg q1;
    reg q2;
    always @(posedge clk or negedge rst_n_async) begin
        if (!rst_n_async) begin
            q1 <= 1'b0;
            q2 <= 1'b0;
        end else begin
            q1 <= 1'b1;
            q2 <= q1;
        end
    end
    assign rst_n_sync = q2;
endmodule

//------------------------------------------------------------------------------
// Asynchronous request/response channel.
//
// Source-side transaction (s_clk domain):
//   * drive s_data while s_valid is asserted;
//   * the push is accepted on the first s_clk edge where s_ready is high;
//   * s_done pulses for one s_clk cycle when the core response arrives and
//     s_rsp holds the 4-bit result code.
//
// Destination-side (collection clk domain):
//   * d_req is a sticky level: a new request is pending until the engine
//     pulses d_ack;
//   * d_data is the latched payload;
//   * d_rsp is sampled by the channel on the d_ack edge.
//------------------------------------------------------------------------------
module cdc_req_rsp #(
    parameter integer DATA_W = 96,
    parameter integer RSP_W  = 4
) (
    // ---- source (platform / receipt) clock domain ----
    input  wire              s_clk,
    input  wire              s_rst_n,
    input  wire              s_valid,
    input  wire [DATA_W-1:0] s_data,
    output wire               s_ready,
    output reg                s_done,
    output reg  [RSP_W-1:0]   s_rsp,

    // ---- destination (collection) clock domain ----
    input  wire              d_clk,
    input  wire              d_rst_n,
    output wire               d_req,
    output wire [DATA_W-1:0] d_data,
    input  wire               d_ack,
    input  wire [RSP_W-1:0]   d_rsp
);

    //--------------------------------------------------------------------------
    // Source side: launch register + request toggle.
    //--------------------------------------------------------------------------
    reg               s_busy;
    reg               s_req_tog;
    reg [DATA_W-1:0]  s_data_q;

    assign s_ready = ~s_busy;

    // Destination response toggle and held response code (d_clk domain).
    reg               d_rsp_tog;
    reg [RSP_W-1:0]   d_rsp_q;

    // Response toggle synchronizer back into the source domain.
    reg               rr1;
    reg               rr2;
    wire              s_rsp_edge = rr1 ^ rr2;

    always @(posedge s_clk or negedge s_rst_n) begin
        if (!s_rst_n) begin
            s_busy    <= 1'b0;
            s_req_tog <= 1'b0;
            s_data_q  <= {DATA_W{1'b0}};
            s_done    <= 1'b0;
            s_rsp     <= {RSP_W{1'b0}};
            rr1       <= 1'b0;
            rr2       <= 1'b0;
        end else begin
            s_done <= 1'b0;
            rr1    <= d_rsp_tog;
            rr2    <= rr1;

            if (s_rsp_edge) begin
                // Core response has crossed back: complete the transaction.
                s_busy <= 1'b0;
                s_done <= 1'b1;
                s_rsp  <= d_rsp_q;
            end else if (s_valid && !s_busy) begin
                // Accept the push and cross the request toggle.
                s_busy    <= 1'b1;
                s_req_tog <= ~s_req_tog;
                s_data_q  <= s_data;
            end
        end
    end

    //--------------------------------------------------------------------------
    // Destination side: synchronize request toggle, latch payload, present a
    // sticky request, and return the response toggle on ack.
    //--------------------------------------------------------------------------
    reg               rq1;
    reg               rq2;
    reg               d_req_q;
    reg [DATA_W-1:0]  d_data_q;

    wire              d_req_edge = rq1 ^ rq2;

    assign d_req  = d_req_q;
    assign d_data = d_data_q;

    always @(posedge d_clk or negedge d_rst_n) begin
        if (!d_rst_n) begin
            rq1        <= 1'b0;
            rq2        <= 1'b0;
            d_req_q    <= 1'b0;
            d_data_q   <= {DATA_W{1'b0}};
            d_rsp_tog  <= 1'b0;
            d_rsp_q    <= {RSP_W{1'b0}};
        end else begin
            rq1 <= s_req_tog;
            rq2 <= rq1;

            if (d_req_edge) begin
                d_req_q  <= 1'b1;
                d_data_q <= s_data_q;
            end else if (d_ack) begin
                d_req_q <= 1'b0;
            end

            if (d_ack) begin
                d_rsp_q   <= d_rsp;
                d_rsp_tog <= ~d_rsp_tog;
            end
        end
    end

endmodule
