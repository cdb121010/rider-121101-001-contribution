//==============================================================================
// subsidy_top.v
//   Product top: cross-platform rider pension-subsidy collection and staged
//   confirmation terminal.
//
//   Clock domains (no phase relationship assumed):
//     clk       : collection / settlement clock -- engine, ledger, host iface
//     pclk[3:0] : one independent clock per attached platform batch port
//     rcv_clk   : fund-side receipt return clock
//
//   The four platform ports are uniform reusable CDC transaction channels;
//   instantiate the same top (or widen PLAT_N) to attach more platform
//   batches.  Each month settlement holds at most four platform details,
//   matching MAXD inside the engine.
//
//   The host query / result-stream / maintenance ports are synchronous to
//   clk.  res_rd is the result-FIFO pop; the host may leave it de-asserted
//   for up to 48 settlement beats without losing events (FIFO depth 64 plus
//   the persistent three-month ledger).
//
//   Synthesizable Verilog-2001.  Example synthesis (see run.sh):
//     sh run.sh synth subsidy_top \
//        rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v
//==============================================================================
module subsidy_top #(
    parameter integer PLAT_N  = 4,     // independent platform ports
    parameter integer PW      = 112,  // platform transaction width
    parameter integer RW      = 57,   // receipt transaction width
    parameter integer QRW     = 648,  // query response width
    parameter integer EVW     = 128,
    parameter integer WIN_PER = 256
) (
    // ---- collection clock / async reset ----
    input  wire                  clk,
    input  wire                  rst_n,

    // ---- platform ingress: one independent clock per channel ----
    input  wire [PLAT_N-1:0]    pclk,
    input  wire [PLAT_N-1:0]    p_rst_n,
    input  wire [PLAT_N-1:0]    p_valid,
    output wire [PLAT_N-1:0]     p_ready,
    input  wire [PLAT_N*PW-1:0]  p_data,
    output wire [PLAT_N-1:0]     p_done,
    output wire [PLAT_N*4-1:0]  p_rsp,

    // ---- fund receipt return clock domain ----
    input  wire                  rcv_clk,
    input  wire                  rcv_rst_n,
    input  wire                  rcv_valid,
    output wire                  rcv_ready,
    input  wire [RW-1:0]         rcv_data,
    output wire                  rcv_done,
    output wire [3:0]            rcv_rsp,

    // ---- city attribution decision (clk domain) ----
    input  wire                  dec_valid,
    input  wire [15:0]           dec_month,
    input  wire [7:0]            dec_mask,
    output wire                  dec_ready,
    output wire                  dec_rsp_vld,
    output wire [3:0]            dec_rsp,

    // ---- window close ----
    input  wire                  cls_valid,
    input  wire [15:0]          cls_month,
    output wire                  cls_ready,
    output wire                  cls_rsp_vld,
    output wire [3:0]            cls_rsp,

    // ---- rider query ----
    input  wire                  q_valid,
    input  wire [31:0]          q_token,
    input  wire [15:0]          q_month,
    output wire                  q_ready,
    output wire                  q_rsp_vld,
    output wire [QRW-1:0]       q_resp,

    // ---- host maintenance ----
    input  wire                  mnt_valid,
    input  wire [15:0]          mnt_month,
    input  wire [1:0]           mnt_op,
    output wire                  mnt_ready,
    output wire                  mnt_rsp_vld,
    output wire [3:0]            mnt_rsp,

    // ---- host result stream ----
    input  wire                  res_rd,
    output wire [EVW-1:0]        res_data,
    output wire                  res_vld,
    output wire [6:0]            res_count,
    output wire                  res_full,

    // ---- storage / health status ----
    output wire [2:0]            stat_slots_used,
    output wire [5:0]            stat_details,
    output wire [2:0]            stat_corr_slots,
    output wire [15:0]           stat_dup,
    output wire [15:0]           stat_defer,
    output wire                  stat_ovf,
    output wire [4:0]            port_pending,
    output wire                  win_tick
);

    // Core-domain synchronized reset.
    wire rst_core_n;
    reset_sync u_reset_sync (
        .clk(clk), .rst_n_async(rst_n), .rst_n_sync(rst_core_n)
    );

    // 256-beat settlement window cadence reference.
    window_timer #(.PERIOD(WIN_PER)) u_win (
        .clk(clk), .rst_n(rst_core_n), .tick(win_tick)
    );

    // --------------------------------------------------------------------------
    // Platform CDC channels.
    // --------------------------------------------------------------------------
    wire [PLAT_N-1:0]           p_req_vld;
    wire [PLAT_N*PW-1:0]        p_req_data;
    wire [8:0]                  eng_ack;
    wire [3:0]                  eng_rsp;

    genvar gi;
    generate
        for (gi = 0; gi < PLAT_N; gi = gi + 1) begin : g_pcdc
            cdc_req_rsp #(
                .DATA_W(PW),
                .RSP_W(4)
            ) u_pcdc (
                .s_clk     (pclk[gi]),
                .s_rst_n   (p_rst_n[gi]),
                .s_valid   (p_valid[gi]),
                .s_data    (p_data[gi*PW +: PW]),
                .s_ready   (p_ready[gi]),
                .s_done    (p_done[gi]),
                .s_rsp     (p_rsp[gi*4 +: 4]),

                .d_clk     (clk),
                .d_rst_n   (rst_core_n),
                .d_req     (p_req_vld[gi]),
                .d_data    (p_req_data[gi*PW +: PW]),
                .d_ack     (eng_ack[gi]),
                .d_rsp     (eng_rsp)
            );
        end
    endgenerate

    // --------------------------------------------------------------------------
    // Fund receipt CDC channel.
    // --------------------------------------------------------------------------
    wire        r_req_vld;
    wire [RW-1:0] r_req_data;

    cdc_req_rsp #(
        .DATA_W(RW),
        .RSP_W(4)
    ) u_rcv_cdc (
        .s_clk     (rcv_clk),
        .s_rst_n   (rcv_rst_n),
        .s_valid   (rcv_valid),
        .s_data    (rcv_data),
        .s_ready   (rcv_ready),
        .s_done    (rcv_done),
        .s_rsp     (rcv_rsp),

        .d_clk     (clk),
        .d_rst_n   (rst_core_n),
        .d_req     (r_req_vld),
        .d_data    (r_req_data),
        .d_ack     (eng_ack[4]),
        .d_rsp     (eng_rsp)
    );

    // Core-side pending request indicators (diagnostic / alignment).
    assign port_pending = {r_req_vld, p_req_vld};

    // --------------------------------------------------------------------------
    // Settlement engine.
    // --------------------------------------------------------------------------
    settle_engine #(
        .M(3), .MAXD(4), .PW(PW), .RW(RW),
        .QRW(QRW), .EVW(EVW), .FIFO_AW(6)
    ) u_engine (
        .clk(clk),
        .rst_n(rst_core_n),

        .p_req(p_req_vld),
        .p_data(p_req_data),
        .ack_vec(eng_ack),
        .rsp_q(eng_rsp),

        .r_req(r_req_vld),
        .r_data(r_req_data),

        .dec_valid(dec_valid),
        .dec_month(dec_month),
        .dec_mask(dec_mask),
        .dec_ready(dec_ready),
        .dec_rsp_vld(dec_rsp_vld),
        .dec_rsp(dec_rsp),

        .cls_valid(cls_valid),
        .cls_month(cls_month),
        .cls_ready(cls_ready),
        .cls_rsp_vld(cls_rsp_vld),
        .cls_rsp(cls_rsp),

        .q_valid(q_valid),
        .q_token(q_token),
        .q_month(q_month),
        .q_ready(q_ready),
        .q_rsp_vld(q_rsp_vld),
        .q_resp(q_resp),

        .mnt_valid(mnt_valid),
        .mnt_month(mnt_month),
        .mnt_op(mnt_op),
        .mnt_ready(mnt_ready),
        .mnt_rsp_vld(mnt_rsp_vld),
        .mnt_rsp(mnt_rsp),

        .res_rd(res_rd),
        .res_data(res_data),
        .res_vld(res_vld),
        .res_count(res_count),
        .res_full(res_full),

        .stat_slots_used(stat_slots_used),
        .stat_details(stat_details),
        .stat_corr_slots(stat_corr_slots),
        .stat_dup(stat_dup),
        .stat_defer(stat_defer),
        .stat_ovf(stat_ovf)
    );

endmodule
