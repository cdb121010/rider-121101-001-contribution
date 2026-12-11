//==============================================================================
// settle_engine.v
//   The collection / attribution / confirmation engine for the cross-platform
//   rider pension subsidy terminal.  All state lives in the collection clock
//   domain; external transactions arrive through cdc_req_rsp channels.
//
//   Ledger model (see docs/DESIGN.md for the full contract):
//     * At most M=3 retained month records ("results kept for three months").
//     * Each month record is keyed by (personnel token, month) for platform
//       submissions; city/host commands address a month alone, and retained
//       month numbers are unique while un-cleared (the allocator refuses a
//       fourth concurrent month with RSP_DEFER_SLOTS).
//     * Each month holds at most MAXD=4 platform details (one per platform
//       submission, identity = source + batch inside the month) plus one
//       correction/review index (source bitmap + count).
//     * A city decision stores an 8-bit approved-source bitmap and marks the
//       matching details ATTRIBUTED and the others REJECTED.  The first
//       decision is final; a later decision is rejected with CMD_ERR_DECIDED.
//     * A window close freezes the personal slip totals (approved / arrived /
//       refunded over ATTRIBUTED details) and issues an EV_SLIP event.  Later
//       receipts/corrections never rewrite the frozen slip; they update the
//       live ledger and are attached to the month correction/review index for
//       the next verification.
//     * Submission retransmits are recognized by (token,month,source,batch)
//       and return RSP_DUP without adding a detail.  Receipt retransmits are
//       recognized by (source,batch,receipt-seq) in a 16-entry log and do
//       not re-credit.
//     * Every serviced event is appended to the host result FIFO with a
//       128-bit audit/result word.
//
//   Service timing: IDLE arbitrates one pending source per cycle and latches
//   the payload; S_DO performs the read-modify-write and computes the response;
//   S_DONE presents the one-cycle CDC acknowledge pulse / command response.
//   One event therefore takes three collection beats; the input budget
//   (at most one event per two beats per feed) is far inside capacity.
//==============================================================================
module settle_engine #(
    parameter integer M       = 3,    // retained month slots
    parameter integer MAXD    = 4,     // platform details per month
    parameter integer PW      = 112,   // packed platform transaction width
    parameter integer RW      = 57,    // packed receipt transaction width
    parameter integer QRW     = 648,   // packed query response width
    parameter integer EVW     = 128,   // event/result word width
    parameter integer FIFO_AW = 6     // event FIFO depth = 64
) (
    input  wire              clk,
    input  wire              rst_n,

    // Platform CDC core side: 4 channels, request levels + packed payloads.
    input  wire [3:0]        p_req,
    input  wire [4*PW-1:0]   p_data,
    output reg  [8:0]        ack_vec,   // one-cycle ack per source id 0..8
    output reg  [3:0]        rsp_q,      // response code sampled with ack
    // Receipt CDC core side (source id 4 in the arbiter).
    input  wire              r_req,
    input  wire [RW-1:0]    r_data,

    // City attribution decision (collection-clock command).
    input  wire              dec_valid,
    input  wire [15:0]       dec_month,
    input  wire [7:0]        dec_mask,
    output wire              dec_ready,
    output reg               dec_rsp_vld,
    output reg  [3:0]        dec_rsp,

    // Window close / slip freeze.
    input  wire              cls_valid,
    input  wire [15:0]       cls_month,
    output wire              cls_ready,
    output reg               cls_rsp_vld,
    output reg  [3:0]        cls_rsp,

    // Rider query.
    input  wire              q_valid,
    input  wire [31:0]       q_token,
    input  wire [15:0]       q_month,
    output wire              q_ready,
    output reg               q_rsp_vld,
    output reg  [QRW-1:0]    q_resp,

    // Host maintenance (ack slip / ack correction index / release slot).
    input  wire              mnt_valid,
    input  wire [15:0]       mnt_month,
    input  wire [1:0]        mnt_op,
    output wire              mnt_ready,
    output reg               mnt_rsp_vld,
    output reg  [3:0]        mnt_rsp,

    // Host result FIFO read side.
    input  wire              res_rd,
    output wire [EVW-1:0]    res_data,
    output wire              res_vld,
    output wire [6:0]        res_count,
    output wire              res_full,

    // Storage / health status.
    output reg  [2:0]        stat_slots_used,
    output reg  [5:0]        stat_details,
    output reg  [2:0]        stat_corr_slots,
    output reg  [15:0]       stat_dup,
    output reg  [15:0]       stat_defer,
    output reg               stat_ovf
);

    //--------------------------------------------------------------------------
    // Response / status / event encodings (mirrored by the testbenches).
    //--------------------------------------------------------------------------
    localparam [3:0] RSP_OK            = 4'h0;
    localparam [3:0] RSP_DUP            = 4'h1;
    localparam [3:0] RSP_DEFER_SLOTS   = 4'h2;
    localparam [3:0] RSP_DEFER_DETAIL  = 4'h3;
    localparam [3:0] RSP_DEFER_Q       = 4'h4;
    localparam [3:0] RSP_ERR_AMOUNT    = 4'h5;
    localparam [3:0] RSP_ERR_BATCH     = 4'h6;
    localparam [3:0] RSP_ERR_KIND      = 4'h7;
    localparam [3:0] CMD_ERR_NOMONTH  = 4'h8;
    localparam [3:0] CMD_ERR_MASK     = 4'h9;
    localparam [3:0] CMD_ERR_DECIDED  = 4'hA;
    localparam [3:0] CMD_ERR_STATE    = 4'hB;
    localparam [3:0] CMD_ERR_NOTREADY = 4'hC;
    localparam [3:0] CMD_ERR_OP       = 4'hD;

    localparam [2:0] ST_WAIT     = 3'd0; // 等待：单一来源、未决定
    localparam [2:0] ST_ATTR     = 3'd1; // 已归属：决定已下
    localparam [2:0] ST_PAID     = 3'd2; // 已到账：关窗且有已归属到账
    localparam [2:0] ST_DISPUTE  = 3'd3; // 来源争议：多来源未决定

    localparam [3:0] EV_SUBMIT  = 4'h1;
    localparam [3:0] EV_DUP     = 4'h2;
    localparam [3:0] EV_DECIDE  = 4'h3;
    localparam [3:0] EV_SLIP    = 4'h4;
    localparam [3:0] EV_PAY     = 4'h5;
    localparam [3:0] EV_REFUND  = 4'h6;
    localparam [3:0] EV_CORR    = 4'h7;
    localparam [3:0] EV_LATE    = 4'h8;
    localparam [3:0] EV_DEFER   = 4'h9;
    localparam [3:0] EV_MAINT   = 4'hA;

    localparam [3:0] F_POSTCLOSE = 4'h2;
    localparam [3:0] F_REJECTED  = 4'h4;
    localparam [3:0] F_DUP       = 4'h8;

    localparam [1:0] PK_SUBMIT = 2'd0;
    localparam [1:0] PK_CORR   = 2'd1;

    localparam [1:0] OP_ACK_SLIP  = 2'd1;
    localparam [1:0] OP_ACK_CORR  = 2'd2;
    localparam [1:0] OP_RELEASE   = 2'd3;

    //--------------------------------------------------------------------------
    // Slot record packing.  Header is 200 bits; each detail is 104 bits.
    //   header fields (LSB offsets)
    //--------------------------------------------------------------------------
    localparam integer S_VLD      = 0;
    localparam integer S_DEC      = 1;
    localparam integer S_CLS      = 2;
    localparam integer S_ACK      = 3;
    localparam integer S_CVLD     = 4;
    localparam integer S_CMASK_L  = 8;    // [15:8]  correction source bitmap
    localparam integer S_CCNT_L   = 16;   // [19:16] review-item count
    localparam integer S_CSEQ_L   = 20;   // [27:20] latest correction seq
    localparam integer S_CAMT_L   = 28;   // [51:28] latest correction amount
    localparam integer S_MON_L    = 52;   // [67:52] month
    localparam integer S_TOK_L    = 68;   // [99:68] personnel token
    localparam integer S_DCNT_L  = 100;  // [102:100] detail count
    localparam integer S_SLIPID_L= 103;  // [118:103] frozen slip id
    localparam integer S_SAPR_L   = 119;  // [142:119] slip approved total
    localparam integer S_SARV_L   = 143;  // [166:143] slip arrived total
    localparam integer S_SREF_L   = 167;  // [190:167] slip refund total
    localparam integer S_DMASK_L  = 192;  // [199:192] decision mask
    localparam integer HEADER_W   = 200;

    // detail fields (same layout is reused in the query response)
    localparam integer D_VLD  = 0;
    localparam integer D_ATTR = 1;
    localparam integer D_REJ  = 2;
    localparam integer D_SRC_L = 3;     // [10:3]
    localparam integer D_BAT_L = 11;    // [26:11]
    localparam integer D_APR_L = 27;    // [50:27]
    localparam integer D_ARV_L = 51;     // [74:51]
    localparam integer D_REF_L = 75;     // [98:75]
    localparam integer DW      = 104;
    localparam integer DB      = HEADER_W;                 // 200
    localparam integer SLOT_W = HEADER_W + MAXD*DW;       // 616

    // Query response packing (see tb/tb_subsidy.v mirrors).
    localparam integer Q_FOUND   = 0;
    localparam integer Q_STATUS_L = 1;    // [3:1]
    localparam integer Q_CLOSED  = 4;
    localparam integer Q_DECIDED = 5;
    localparam integer Q_ACK     = 6;
    localparam integer Q_CVLD    = 7;
    localparam integer Q_CMASK_L = 8;
    localparam integer Q_CCNT_L  = 16;
    localparam integer Q_MON_L   = 20;
    localparam integer Q_TOK_L   = 36;
    localparam integer Q_DCNT_L  = 68;
    localparam integer Q_SLIPID_L= 71;
    localparam integer Q_SAPR_L  = 87;
    localparam integer Q_SARV_L  = 111;
    localparam integer Q_SREF_L  = 135;
    localparam integer Q_TAPR_L  = 159;
    localparam integer Q_TARV_L  = 183;
    localparam integer Q_TREF_L  = 207;
    localparam integer Q_DBASE   = 231;

    // Platform transaction slice layout inside p_data (PW=112):
    //   [111:110] kind, [109:78] token, [77:62] month, [61:54] source,
    //   [53:38] batch, [37:14] amount, [13:6] seq
    localparam integer P_KIND_L = 110;
    localparam integer P_TOK_L  = 78;
    localparam integer P_MON_L  = 62;
    localparam integer P_SRC_L  = 54;
    localparam integer P_BAT_L  = 38;
    localparam integer P_AMT_L  = 14;
    localparam integer P_SEQ_L  = 6;

    // Receipt slice layout inside r_data (RW=57):
    //   [56:49] seq, [48] refund, [47:40] source, [39:24] batch, [23:0] amount
    localparam integer R_SEQ_L  = 49;
    localparam integer R_REF    = 48;
    localparam integer R_SRC_L  = 40;
    localparam integer R_BAT_L  = 24;
    localparam integer R_AMT_L  = 0;

    //--------------------------------------------------------------------------
    // Arbiter: source ids
    //   0..3 platform channels, 4 receipt, 5 decision, 6 close, 7 query,
    //   8 maintenance.  Priority puts an already-synchronized receipt before a
    //   simultaneous close so the documented close/handshake ordering holds.
    //--------------------------------------------------------------------------
    wire [8:0] req = {mnt_valid, q_valid, cls_valid, dec_valid,
                      r_req, p_req[3], p_req[2], p_req[1], p_req[0]};

    function [3:0] arb_pick;
        input [8:0] r;
        begin
            if      (r[4]) arb_pick = 4'd4; // fund receipt first
            else if (r[0]) arb_pick = 4'd0;
            else if (r[1]) arb_pick = 4'd1;
            else if (r[2]) arb_pick = 4'd2;
            else if (r[3]) arb_pick = 4'd3;
            else if (r[5]) arb_pick = 4'd5; // decision
            else if (r[6]) arb_pick = 4'd6; // close
            else if (r[8]) arb_pick = 4'd8; // maintenance
            else if (r[7]) arb_pick = 4'd7; // query last
            else           arb_pick = 4'd15;
        end
    endfunction

    function [7:0] src_bit;
        input [7:0] s;
        begin
            // Bitmap geometry agreed with protocol samples: source code s
            // (1..8) maps to mask bit s-1.  Unmappable codes use the top bit
            // so the review index still records the source.
            if (s >= 8'd1 && s <= 8'd8) src_bit = 8'b1 << (s - 8'd1);
            else                        src_bit = 8'h80;
        end
    endfunction

    function [2:0] calc_status;
        input [SLOT_W-1:0] s;
        integer k, m;
        reg        is_new;
        reg [2:0]  nd;
        reg [25:0] arv_sum;
        begin
            if (!s[S_VLD]) begin
                calc_status = ST_WAIT;
            end else if (!s[S_DEC]) begin
                nd = 3'd0;
                for (k = 0; k < MAXD; k = k + 1) begin
                    if (s[DB + k*DW + D_VLD]) begin
                        is_new = 1'b1;
                        for (m = 0; m < k; m = m + 1)
                            if (s[DB + m*DW + D_VLD] &&
                                s[DB + m*DW + D_SRC_L +: 8] ==
                                s[DB + k*DW + D_SRC_L +: 8])
                                is_new = 1'b0;
                        if (is_new) nd = nd + 3'd1;
                    end
                end
                calc_status = (nd >= 3'd2) ? ST_DISPUTE : ST_WAIT;
            end else begin
                arv_sum = 26'd0;
                for (k = 0; k < MAXD; k = k + 1)
                    if (s[DB + k*DW + D_VLD] && s[DB + k*DW + D_ATTR])
                        arv_sum = arv_sum + {2'b0, s[DB + k*DW + D_ARV_L +: 24]};
                if (s[S_CLS] && arv_sum != 26'd0)
                    calc_status = ST_PAID;
                else
                    calc_status = ST_ATTR;
            end
        end
    endfunction

    wire [3:0] sel_id = arb_pick(req);
    localparam [1:0] S_IDLE = 2'd0, S_DO = 2'd1, S_DONE = 2'd2;
    reg [1:0] fsm;
    wire      idle_grant = (fsm == S_IDLE) && (|req);
    wire [8:0] gnt_oh    = idle_grant ? (9'b1 << sel_id) : 9'b0;
    wire [8:0] ready_vec = gnt_oh;

    assign dec_ready = ready_vec[5];
    assign cls_ready = ready_vec[6];
    assign q_ready   = ready_vec[7];
    assign mnt_ready= ready_vec[8];

    //--------------------------------------------------------------------------
    // Ledger storage: 3 packed month records + 16-entry receipt dedup log.
    //--------------------------------------------------------------------------
    reg [SLOT_W-1:0] slot_mem [0:M-1];
    reg [31:0]       rlog_key [0:15];
    reg [15:0]       rlog_vld;
    reg [3:0]        rlog_ptr;
    reg [15:0]       slip_seq;
    reg [31:0]       cycle_cnt;

    // Event FIFO.
    wire              fifo_full;
    wire              fifo_empty;
    wire [FIFO_AW:0]  fifo_cnt;
    reg               fifo_wr;
    reg [EVW-1:0]     fifo_din;

    sync_fifo #(.WIDTH(EVW), .AW(FIFO_AW)) u_evt_fifo (
        .clk(clk), .rst_n(rst_n),
        .wr(fifo_wr), .din(fifo_din), .rd(res_rd),
        .dout(res_data), .empty(fifo_empty), .full(fifo_full),
        .count(fifo_cnt)
    );
    assign res_vld   = ~fifo_empty;
    assign res_count = fifo_cnt[6:0];
    assign res_full  = fifo_full;

    //--------------------------------------------------------------------------
    // Latched event payload (captured in IDLE, processed in S_DO).
    //--------------------------------------------------------------------------
    reg [3:0]  ev_src;
    reg [1:0]  ev_kind;
    reg [31:0] ev_token;
    reg [15:0] ev_month, ev_batch;
    reg [7:0]  ev_source, ev_seq, ev_mask;
    reg [23:0] ev_amount;
    reg        ev_refund;
    reg [1:0]  ev_op;

    // Working temporaries for the S_DO read-modify-write.
    integer    i, j, ri, chb;
    reg        found;
    reg        month_dupe;
    reg [1:0]  sid;
    reg [2:0]  didx;
    reg [SLOT_W-1:0] cur, nxt;
    reg [26:0]       sum27;
    reg [31:0]       rkey;
    reg        rdup;
    reg [7:0]  sbit;
    reg [3:0]  eresp;
    reg        push_evt;
    reg [EVW-1:0] evt;
    reg [QRW-1:0] qr;

    // Build one 128-bit result/audit word.
    task make_evt;
        input [3:0]   ekind;
        input [3:0]   eflags;
        input [15:0]  emonth;
        input [31:0]  etoken;
        input [7:0]   esource;
        input [15:0]  ebatch;
        input [23:0]  eamount;
        input [7:0]   ecode;
        begin
            evt[127:124] = ekind;
            evt[123:120] = eflags;
            evt[119:104] = emonth;
            evt[103:72]  = etoken;
            evt[71:64]   = esource;
            evt[63:48]   = ebatch;
            evt[47:24]   = eamount;
            evt[23:16]   = ecode;
            evt[15:0]    = cycle_cnt[15:0];
            push_evt = 1'b1;
        end
    endtask

    // Attach one correction/review notice to the month's single index.
    // Operates on the working record nxt (which starts as a copy of cur).
    task add_corr_index;
        input [7:0]  csource;
        input [7:0]  cseq;
        input [23:0] camount;
        begin
            sbit = src_bit(csource);
            nxt[S_CVLD] = 1'b1;
            nxt[S_CMASK_L +: 8] = nxt[S_CMASK_L +: 8] | sbit;
            if (nxt[S_CCNT_L +: 4] < 4'd15)
                nxt[S_CCNT_L +: 4] = nxt[S_CCNT_L +: 4] + 4'd1;
            nxt[S_CSEQ_L +: 8]  = cseq;
            nxt[S_CAMT_L +: 24] = camount;
            if (!cur[S_CVLD])
                stat_corr_slots <= stat_corr_slots + 1'b1;
        end
    endtask

    //--------------------------------------------------------------------------
    // Main service FSM.
    //--------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm <= S_IDLE;
            ack_vec <= 9'b0;
            rsp_q <= RSP_OK;
            dec_rsp_vld <= 1'b0; dec_rsp <= RSP_OK;
            cls_rsp_vld <= 1'b0; cls_rsp <= RSP_OK;
            q_rsp_vld   <= 1'b0; q_resp <= {QRW{1'b0}};
            mnt_rsp_vld <= 1'b0; mnt_rsp <= RSP_OK;
            fifo_wr <= 1'b0; fifo_din <= {EVW{1'b0}};
            stat_slots_used <= 3'd0;
            stat_details    <= 6'd0;
            stat_corr_slots <= 3'd0;
            stat_dup    <= 16'd0;
            stat_defer  <= 16'd0;
            stat_ovf    <= 1'b0;
            slip_seq    <= 16'd0;
            cycle_cnt   <= 32'd0;
            rlog_vld    <= 16'd0;
            rlog_ptr    <= 4'd0;
            for (i = 0; i < M; i = i + 1) slot_mem[i] <= {SLOT_W{1'b0}};
            for (i = 0; i < 16; i = i + 1) rlog_key[i] <= 32'd0;
            ev_src <= 4'd0; ev_kind <= PK_SUBMIT;
            ev_token <= 32'd0; ev_month <= 16'd0; ev_batch <= 16'd0;
            ev_source <= 8'd0; ev_seq <= 8'd0; ev_mask <= 8'd0;
            ev_amount <= 24'd0; ev_refund <= 1'b0; ev_op <= 2'd0;
        end else begin
            cycle_cnt <= cycle_cnt + 32'd1;
            fifo_wr   <= 1'b0;

            case (fsm)
            //------------------------------------------------------------------
            S_IDLE: begin
                if (idle_grant) begin
                    ev_src <= sel_id;
                    if (sel_id <= 4'd3) begin
                        chb = sel_id * PW;
                        ev_kind   <= p_data[chb + P_KIND_L +: 2];
                        ev_token  <= p_data[chb + P_TOK_L  +: 32];
                        ev_month  <= p_data[chb + P_MON_L  +: 16];
                        ev_source <= p_data[chb + P_SRC_L  +: 8];
                        ev_batch  <= p_data[chb + P_BAT_L  +: 16];
                        ev_amount <= p_data[chb + P_AMT_L  +: 24];
                        ev_seq    <= p_data[chb + P_SEQ_L  +: 8];
                        ev_refund <= 1'b0;
                        ev_op     <= 2'd0;
                    end else if (sel_id == 4'd4) begin
                        ev_source <= r_data[R_SRC_L +: 8];
                        ev_batch  <= r_data[R_BAT_L +: 16];
                        ev_amount <= r_data[R_AMT_L +: 24];
                        ev_seq    <= r_data[R_SEQ_L +: 8];
                        ev_refund <= r_data[R_REF];
                        ev_month  <= 16'd0;
                        ev_token  <= 32'd0;
                    end else if (sel_id == 4'd5) begin
                        ev_month <= dec_month;
                        ev_mask  <= dec_mask;
                    end else if (sel_id == 4'd6) begin
                        ev_month <= cls_month;
                    end else if (sel_id == 4'd7) begin
                        ev_token <= q_token;
                        ev_month <= q_month;
                    end else if (sel_id == 4'd8) begin
                        ev_month <= mnt_month;
                        ev_op    <= mnt_op;
                    end
                    fsm <= S_DO;
                end
            end

            //------------------------------------------------------------------
            S_DO: begin
                eresp     = RSP_OK;
                push_evt  = 1'b0;
                evt       = {EVW{1'b0}};

                case (ev_src)
                //--------------------------------------------------------------
                // 0..3: platform transaction (submission or correction)
                //--------------------------------------------------------------
                4'd0, 4'd1, 4'd2, 4'd3: begin
                    if (ev_kind == PK_SUBMIT && ev_amount == 24'd0) begin
                        // A platform 来件 with no approved amount is invalid;
                        // reject with a precise reason before any storage use.
                        eresp = RSP_ERR_AMOUNT;
                        stat_defer <= stat_defer + 16'd1;
                        make_evt(EV_DEFER, 4'h0, ev_month, ev_token,
                                 ev_source, ev_batch, 24'd0, RSP_ERR_AMOUNT);
                    end else if (ev_kind == PK_SUBMIT) begin
                        // Find the month record by (token, month).
                        found = 1'b0; sid = 2'd0;
                        for (i = 0; i < M; i = i + 1) begin
                            if (slot_mem[i][S_VLD] &&
                                slot_mem[i][S_MON_L +: 16] == ev_month &&
                                slot_mem[i][S_TOK_L +: 32] == ev_token) begin
                                found = 1'b1;
                                sid   = i[1:0];
                            end
                        end

                        if (found) begin
                            cur = slot_mem[sid];
                            nxt = cur;

                            // Retransmit of an existing (source,batch) detail.
                            rdup = 1'b0;
                            for (j = 0; j < MAXD; j = j + 1) begin
                                if (cur[DB + j*DW + D_VLD] &&
                                    cur[DB + j*DW + D_SRC_L +: 8] == ev_source &&
                                    cur[DB + j*DW + D_BAT_L +: 16] == ev_batch)
                                    rdup = 1'b1;
                            end

                            if (rdup) begin
                                eresp = RSP_DUP;
                                stat_dup <= stat_dup + 16'd1;
                                make_evt(EV_DUP, F_DUP, ev_month, ev_token,
                                         ev_source, ev_batch, ev_amount,
                                         RSP_DUP);
                            end else if (cur[S_DCNT_L +: 3] >= MAXD) begin
                                // Quota exhausted: explicit reason BEFORE the
                                // next amount is accepted.
                                eresp = RSP_DEFER_DETAIL;
                                stat_defer <= stat_defer + 16'd1;
                                make_evt(EV_DEFER, 4'h0, ev_month, ev_token,
                                         ev_source, ev_batch, ev_amount,
                                         RSP_DEFER_DETAIL);
                            end else begin
                                didx = cur[S_DCNT_L +: 3];
                                nxt[DB + didx*DW + D_VLD]      = 1'b1;
                                nxt[DB + didx*DW + D_ATTR]     = 1'b0;
                                nxt[DB + didx*DW + D_REJ]      = 1'b0;
                                nxt[DB + didx*DW + D_SRC_L +: 8]  = ev_source;
                                nxt[DB + didx*DW + D_BAT_L +: 16] = ev_batch;
                                nxt[DB + didx*DW + D_APR_L +: 24] = ev_amount;
                                nxt[DB + didx*DW + D_ARV_L +: 24] = 24'd0;
                                nxt[DB + didx*DW + D_REF_L +: 24] = 24'd0;

                                // A decision already exists: classify the new
                                // report against the ruling bitmap.
                                if (cur[S_DEC]) begin
                                    sbit = src_bit(ev_source);
                                    if ((cur[S_DMASK_L +: 8] & sbit) != 8'd0)
                                        nxt[DB + didx*DW + D_ATTR] = 1'b1;
                                    else
                                        nxt[DB + didx*DW + D_REJ]  = 1'b1;
                                end
                                nxt[S_DCNT_L +: 3] = didx + 3'd1;
                                slot_mem[sid] <= nxt;
                                stat_details  <= stat_details + 6'd1;

                                if (cur[S_CLS]) begin
                                    // Late report after the slip is frozen:
                                    // keep the ledger, flag the review index,
                                    // never touch the frozen slip totals.
                                    add_corr_index(ev_source, ev_seq, ev_amount);
                                    make_evt(EV_SUBMIT, F_POSTCLOSE, ev_month,
                                             ev_token, ev_source, ev_batch,
                                             ev_amount, ev_seq);
                                end else begin
                                    make_evt(EV_SUBMIT, 4'h0, ev_month,
                                             ev_token, ev_source, ev_batch,
                                             ev_amount, ev_seq);
                                end
                            end
                        end else begin
                            // New (token,month): allocate a retained slot.
                            // The 16-bit month number is cyclic and must not be
                            // reused while any retained slip for that number is
                            // unsettled, even if the token differs.
                            month_dupe = 1'b0;
                            for (i = 0; i < M; i = i + 1)
                                if (slot_mem[i][S_VLD] &&
                                    slot_mem[i][S_MON_L +: 16] == ev_month)
                                    month_dupe = 1'b1;

                            found = 1'b0; sid = 2'd0;
                            for (i = 0; i < M; i = i + 1)
                                if (!slot_mem[i][S_VLD]) begin
                                    found = 1'b1;
                                    sid   = i[1:0];
                                end
                            if (month_dupe || !found) begin
                                // Month number still retained (reuse forbidden)
                                // or all three month slots occupied: return the
                                // explicit deferral reason before taking amount.
                                eresp = RSP_DEFER_SLOTS;
                                stat_defer <= stat_defer + 16'd1;
                                make_evt(EV_DEFER, 4'h0, ev_month, ev_token,
                                         ev_source, ev_batch, ev_amount,
                                         RSP_DEFER_SLOTS);
                            end else begin
                                nxt = {SLOT_W{1'b0}};
                                nxt[S_VLD]          = 1'b1;
                                nxt[S_MON_L +: 16]  = ev_month;
                                nxt[S_TOK_L +: 32]  = ev_token;
                                nxt[S_DCNT_L +: 3]  = 3'd1;
                                nxt[DB + 0*DW + D_VLD]      = 1'b1;
                                nxt[DB + 0*DW + D_SRC_L +: 8]  = ev_source;
                                nxt[DB + 0*DW + D_BAT_L +: 16] = ev_batch;
                                nxt[DB + 0*DW + D_APR_L +: 24] = ev_amount;
                                slot_mem[sid] <= nxt;
                                stat_slots_used <= stat_slots_used + 3'd1;
                                stat_details    <= stat_details + 6'd1;
                                make_evt(EV_SUBMIT, 4'h0, ev_month, ev_token,
                                         ev_source, ev_batch, ev_amount, ev_seq);
                            end
                        end
                    end else begin // PK_CORR: platform correction
                        found = 1'b0; sid = 2'd0;
                        for (i = 0; i < M; i = i + 1) begin
                            if (slot_mem[i][S_VLD] &&
                                slot_mem[i][S_MON_L +: 16] == ev_month &&
                                slot_mem[i][S_TOK_L +: 32] == ev_token) begin
                                found = 1'b1;
                                sid   = i[1:0];
                            end
                        end
                        if (!found) begin
                            eresp = CMD_ERR_NOMONTH;
                            make_evt(EV_DEFER, 4'h0, ev_month, ev_token,
                                     ev_source, ev_batch, ev_amount,
                                     CMD_ERR_NOMONTH);
                        end else begin
                            cur = slot_mem[sid];
                            nxt = cur;
                            add_corr_index(ev_source, ev_seq, ev_amount);
                            slot_mem[sid] <= nxt;
                            // Corrections only index the affected month; the
                            // issued slip and detail amounts are untouched.
                            make_evt(EV_CORR, 4'h0, ev_month, ev_token,
                                     ev_source, ev_batch, ev_amount, ev_seq);
                        end
                    end
                end

                //--------------------------------------------------------------
                // 4: fund receipt (success arrival or return) in rcv domain
                //--------------------------------------------------------------
                4'd4: begin
                    rkey = {ev_source, ev_batch, ev_seq};
                    rdup = 1'b0;
                    for (ri = 0; ri < 16; ri = ri + 1)
                        if (rlog_vld[ri] && rlog_key[ri] == rkey)
                            rdup = 1'b1;

                    if (rdup) begin
                        eresp = RSP_DUP;
                        stat_dup <= stat_dup + 16'd1;
                        make_evt(EV_DUP, F_DUP, 16'd0, 32'd0,
                                 ev_source, ev_batch, ev_amount, ev_seq);
                    end else begin
                        // Match by (source,batch); the receipt does not carry
                        // a month/token, the batch directory is the ledger.
                        found = 1'b0; sid = 2'd0; didx = 3'd0;
                        for (i = 0; i < M; i = i + 1) begin
                            for (j = 0; j < MAXD; j = j + 1) begin
                                if (!found &&
                                    slot_mem[i][S_VLD] &&
                                    slot_mem[i][DB + j*DW + D_VLD] &&
                                    slot_mem[i][DB + j*DW + D_SRC_L +: 8] == ev_source &&
                                    slot_mem[i][DB + j*DW + D_BAT_L +: 16] == ev_batch) begin
                                    found = 1'b1;
                                    sid   = i[1:0];
                                    didx  = j[2:0];
                                end
                            end
                        end

                        if (!found) begin
                            eresp = RSP_ERR_BATCH;
                            stat_defer <= stat_defer + 16'd1;
                            make_evt(EV_DEFER, 4'h0, 16'd0, 32'd0,
                                     ev_source, ev_batch, ev_amount,
                                     RSP_ERR_BATCH);
                        end else begin
                            rlog_key[rlog_ptr] <= rkey;
                            rlog_vld[rlog_ptr] <= 1'b1;
                            rlog_ptr <= rlog_ptr + 4'd1;

                            cur = slot_mem[sid];
                            nxt = cur;
                            sbit = src_bit(ev_source);

                            if (!ev_refund) begin
                                sum27 = {3'b0,
                                         cur[DB + didx*DW + D_ARV_L +: 24]}
                                      + {3'b0, ev_amount};
                                if (sum27 > 27'hFFFFFF) sum27 = 27'hFFFFFF;
                                nxt[DB + didx*DW + D_ARV_L +: 24] =
                                    sum27[23:0];

                                // A receipt against a rejected conflict loser
                                // or after slip freeze is a late confirmation:
                                // it is recorded on the detail but can never
                                // move the determined month's attributed totals
                                // or rewrite the frozen slip.
                                if (cur[S_CLS] || cur[DB + didx*DW + D_REJ]) begin
                                    add_corr_index(ev_source, ev_seq, ev_amount);
                                    make_evt(EV_PAY,
                                             (cur[S_CLS] ? F_POSTCLOSE : 4'h0)
                                             | (cur[DB + didx*DW + D_REJ]
                                                ? F_REJECTED : 4'h0),
                                             cur[S_MON_L +: 16],
                                             cur[S_TOK_L +: 32],
                                             ev_source, ev_batch, ev_amount,
                                             ev_seq);
                                end else begin
                                    make_evt(EV_PAY, 4'h0,
                                             cur[S_MON_L +: 16],
                                             cur[S_TOK_L +: 32],
                                             ev_source, ev_batch, ev_amount,
                                             ev_seq);
                                end
                            end else begin
                                sum27 = {3'b0,
                                         cur[DB + didx*DW + D_REF_L +: 24]}
                                      + {3'b0, ev_amount};
                                if (sum27 > 27'hFFFFFF) sum27 = 27'hFFFFFF;
                                nxt[DB + didx*DW + D_REF_L +: 24] =
                                    sum27[23:0];

                                // A return only changes this detail's refund
                                // field; every other arrived portion survives.
                                if (cur[S_CLS]) begin
                                    add_corr_index(ev_source, ev_seq, ev_amount);
                                    make_evt(EV_REFUND, F_POSTCLOSE,
                                             cur[S_MON_L +: 16],
                                             cur[S_TOK_L +: 32],
                                             ev_source, ev_batch, ev_amount,
                                             ev_seq);
                                end else begin
                                    make_evt(EV_REFUND, 4'h0,
                                             cur[S_MON_L +: 16],
                                             cur[S_TOK_L +: 32],
                                             ev_source, ev_batch, ev_amount,
                                             ev_seq);
                                end
                            end
                            slot_mem[sid] <= nxt;
                        end // end of if(!found) ... else (matched detail)
                    end // end of duplicate-check else (new receipt path)
                end // end of case item 4'd4 (fund receipt)

                //--------------------------------------------------------------
                // 5: city attribution decision (unique ruling bitmap)
                //--------------------------------------------------------------
                4'd5: begin
                    found = 1'b0; sid = 2'd0;
                    for (i = 0; i < M; i = i + 1)
                        if (slot_mem[i][S_VLD] &&
                            slot_mem[i][S_MON_L +: 16] == ev_month) begin
                            found = 1'b1; sid = i[1:0];
                        end
                    if (!found) begin
                        eresp = CMD_ERR_NOMONTH;
                        dec_rsp_vld <= 1'b1; dec_rsp <= eresp;
                        make_evt(EV_DEFER, 4'h0, ev_month, 32'd0,
                                 8'd0, 16'd0, 24'd0, CMD_ERR_NOMONTH);
                    end else begin
                        cur = slot_mem[sid]; nxt = cur;
                        if (cur[S_DEC]) begin
                            eresp = CMD_ERR_DECIDED;
                            dec_rsp_vld <= 1'b1; dec_rsp <= eresp;
                        end else if (ev_mask == 8'd0) begin
                            eresp = CMD_ERR_MASK;
                            dec_rsp_vld <= 1'b1; dec_rsp <= eresp;
                        end else begin
                            nxt[S_DEC]       = 1'b1;
                            nxt[S_DMASK_L +: 8] = ev_mask;
                            for (j = 0; j < MAXD; j = j + 1) begin
                                if (cur[DB + j*DW + D_VLD]) begin
                                    sbit = src_bit(cur[DB + j*DW + D_SRC_L +: 8]);
                                    if ((ev_mask & sbit) != 8'd0) begin
                                        nxt[DB + j*DW + D_ATTR] = 1'b1;
                                        nxt[DB + j*DW + D_REJ]  = 1'b0;
                                    end else begin
                                        nxt[DB + j*DW + D_ATTR] = 1'b0;
                                        nxt[DB + j*DW + D_REJ]  = 1'b1;
                                    end
                                end
                            end
                            slot_mem[sid] <= nxt;
                            dec_rsp_vld <= 1'b1; dec_rsp <= RSP_OK;
                            make_evt(EV_DECIDE, 4'h0, ev_month,
                                     cur[S_TOK_L +: 32], 8'd0, 16'd0,
                                     24'd0, ev_mask);
                        end
                    end
                end

                //--------------------------------------------------------------
                // 6: window close -> freeze personal slip
                //--------------------------------------------------------------
                4'd6: begin
                    found = 1'b0; sid = 2'd0;
                    for (i = 0; i < M; i = i + 1)
                        if (slot_mem[i][S_VLD] &&
                            slot_mem[i][S_MON_L +: 16] == ev_month) begin
                            found = 1'b1; sid = i[1:0];
                        end
                    if (!found) begin
                        eresp = CMD_ERR_NOMONTH;
                        cls_rsp_vld <= 1'b1; cls_rsp <= eresp;
                        make_evt(EV_DEFER, 4'h0, ev_month, 32'd0,
                                 8'd0, 16'd0, 24'd0, CMD_ERR_NOMONTH);
                    end else begin
                        cur = slot_mem[sid]; nxt = cur;
                        if (cur[S_CLS]) begin
                            eresp = CMD_ERR_STATE;
                            cls_rsp_vld <= 1'b1; cls_rsp <= eresp;
                        end else begin
                            sum27 = 27'd0;
                            for (j = 0; j < MAXD; j = j + 1)
                                if (cur[DB + j*DW + D_VLD] &&
                                    cur[DB + j*DW + D_ATTR])
                                    sum27 = sum27 +
                                        {3'b0, cur[DB + j*DW + D_APR_L +: 24]};
                            nxt[S_SAPR_L +: 24] = sum27[23:0];

                            sum27 = 27'd0;
                            for (j = 0; j < MAXD; j = j + 1)
                                if (cur[DB + j*DW + D_VLD] &&
                                    cur[DB + j*DW + D_ATTR])
                                    sum27 = sum27 +
                                        {3'b0, cur[DB + j*DW + D_ARV_L +: 24]};
                            nxt[S_SARV_L +: 24] = sum27[23:0];

                            sum27 = 27'd0;
                            for (j = 0; j < MAXD; j = j + 1)
                                if (cur[DB + j*DW + D_VLD] &&
                                    cur[DB + j*DW + D_ATTR])
                                    sum27 = sum27 +
                                        {3'b0, cur[DB + j*DW + D_REF_L +: 24]};
                            nxt[S_SREF_L +: 24] = sum27[23:0];

                            nxt[S_CLS]           = 1'b1;
                            nxt[S_SLIPID_L +: 16] = slip_seq;
                            slot_mem[sid] <= nxt;
                            slip_seq <= slip_seq + 16'd1;

                            cls_rsp_vld <= 1'b1; cls_rsp <= RSP_OK;
                            // Event batch field carries the slip id; amount the
                            // frozen approved total; code the review count.
                            make_evt(EV_SLIP, 4'h0, ev_month,
                                     cur[S_TOK_L +: 32], 8'd0, slip_seq,
                                     nxt[S_SAPR_L +: 24],
                                     {4'b0, cur[S_CCNT_L +: 4]});
                        end
                    end
                end

                //--------------------------------------------------------------
                // 7: rider query -> full packed status (no state change)
                //--------------------------------------------------------------
                4'd7: begin
                    found = 1'b0; sid = 2'd0;
                    for (i = 0; i < M; i = i + 1) begin
                        if (slot_mem[i][S_VLD] &&
                            slot_mem[i][S_MON_L +: 16] == ev_month &&
                            slot_mem[i][S_TOK_L +: 32] == ev_token) begin
                            found = 1'b1; sid = i[1:0];
                        end
                    end
                    qr = {QRW{1'b0}};
                    if (found) begin
                        cur = slot_mem[sid];
                        qr[Q_FOUND] = 1'b1;
                        qr[Q_STATUS_L +: 3] = calc_status(cur);
                        qr[Q_CLOSED]  = cur[S_CLS];
                        qr[Q_DECIDED] = cur[S_DEC];
                        qr[Q_ACK]     = cur[S_ACK];
                        qr[Q_CVLD]    = cur[S_CVLD];
                        qr[Q_CMASK_L +: 8]  = cur[S_CMASK_L +: 8];
                        qr[Q_CCNT_L +: 4]   = cur[S_CCNT_L +: 4];
                        qr[Q_MON_L +: 16]   = cur[S_MON_L +: 16];
                        qr[Q_TOK_L +: 32]   = cur[S_TOK_L +: 32];
                        qr[Q_DCNT_L +: 3]   = cur[S_DCNT_L +: 3];
                        qr[Q_SLIPID_L +: 16]= cur[S_SLIPID_L +: 16];
                        qr[Q_SAPR_L +: 24]  = cur[S_SAPR_L +: 24];
                        qr[Q_SARV_L +: 24]  = cur[S_SARV_L +: 24];
                        qr[Q_SREF_L +: 24]  = cur[S_SREF_L +: 24];

                        sum27 = 27'd0;
                        for (j = 0; j < MAXD; j = j + 1)
                            if (cur[DB + j*DW + D_VLD] &&
                                cur[DB + j*DW + D_ATTR])
                                sum27 = sum27 +
                                    {3'b0, cur[DB + j*DW + D_APR_L +: 24]};
                        qr[Q_TAPR_L +: 24] = sum27[23:0];
                        sum27 = 27'd0;
                        for (j = 0; j < MAXD; j = j + 1)
                            if (cur[DB + j*DW + D_VLD] &&
                                cur[DB + j*DW + D_ATTR])
                                sum27 = sum27 +
                                    {3'b0, cur[DB + j*DW + D_ARV_L +: 24]};
                        qr[Q_TARV_L +: 24] = sum27[23:0];
                        sum27 = 27'd0;
                        for (j = 0; j < MAXD; j = j + 1)
                            if (cur[DB + j*DW + D_VLD] &&
                                cur[DB + j*DW + D_ATTR])
                                sum27 = sum27 +
                                    {3'b0, cur[DB + j*DW + D_REF_L +: 24]};
                        qr[Q_TREF_L +: 24] = sum27[23:0];

                        for (j = 0; j < MAXD; j = j + 1) begin
                            qr[Q_DBASE + j*104 + D_VLD]  =
                                cur[DB + j*DW + D_VLD];
                            qr[Q_DBASE + j*104 + D_ATTR] =
                                cur[DB + j*DW + D_ATTR];
                            qr[Q_DBASE + j*104 + D_REJ]  =
                                cur[DB + j*DW + D_REJ];
                            qr[Q_DBASE + j*104 + D_SRC_L +: 8]  =
                                cur[DB + j*DW + D_SRC_L +: 8];
                            qr[Q_DBASE + j*104 + D_BAT_L +: 16] =
                                cur[DB + j*DW + D_BAT_L +: 16];
                            qr[Q_DBASE + j*104 + D_APR_L +: 24] =
                                cur[DB + j*DW + D_APR_L +: 24];
                            qr[Q_DBASE + j*104 + D_ARV_L +: 24] =
                                cur[DB + j*DW + D_ARV_L +: 24];
                            qr[Q_DBASE + j*104 + D_REF_L +: 24] =
                                cur[DB + j*DW + D_REF_L +: 24];
                        end
                    end
                    q_resp <= qr;
                    q_rsp_vld <= 1'b1;
                end

                //--------------------------------------------------------------
                // 8: host maintenance / retention release
                //--------------------------------------------------------------
                4'd8: begin
                    found = 1'b0; sid = 2'd0;
                    for (i = 0; i < M; i = i + 1)
                        if (slot_mem[i][S_VLD] &&
                            slot_mem[i][S_MON_L +: 16] == ev_month) begin
                            found = 1'b1; sid = i[1:0];
                        end
                    if (!found) begin
                        eresp = CMD_ERR_NOMONTH;
                        mnt_rsp_vld <= 1'b1; mnt_rsp <= eresp;
                        make_evt(EV_DEFER, 4'h0, ev_month, 32'd0,
                                 8'd0, 16'd0, 24'd0, CMD_ERR_NOMONTH);
                    end else begin
                        cur = slot_mem[sid]; nxt = cur;
                        case (ev_op)
                        OP_ACK_SLIP: begin
                            if (!cur[S_CLS]) begin
                                eresp = CMD_ERR_STATE;
                            end else begin
                                nxt[S_ACK] = 1'b1;
                                slot_mem[sid] <= nxt;
                                eresp = RSP_OK;
                                make_evt(EV_MAINT, 4'h0, ev_month,
                                         cur[S_TOK_L +: 32], 8'd0,
                                         {8'd0, ev_op}, 24'd0, {6'd0, ev_op});
                            end
                        end
                        OP_ACK_CORR: begin
                            if (cur[S_CVLD]) stat_corr_slots <=
                                stat_corr_slots - 3'd1;
                            nxt[S_CVLD]      = 1'b0;
                            nxt[S_CMASK_L +:8] = 8'd0;
                            nxt[S_CCNT_L +:4]  = 4'd0;
                            nxt[S_CSEQ_L +:8]  = 8'd0;
                            nxt[S_CAMT_L +:24] = 24'd0;
                            slot_mem[sid] <= nxt;
                            eresp = RSP_OK;
                            make_evt(EV_MAINT, 4'h0, ev_month,
                                     cur[S_TOK_L +: 32], 8'd0,
                                     {8'd0, ev_op}, 24'd0, {6'd0, ev_op});
                        end
                        OP_RELEASE: begin
                            if (!(cur[S_CLS] && cur[S_ACK] && !cur[S_CVLD]))
                                eresp = CMD_ERR_NOTREADY;
                            else begin
                                slot_mem[sid] <= {SLOT_W{1'b0}};
                                stat_slots_used <= stat_slots_used - 3'd1;
                                stat_details <= stat_details -
                                    {3'b0, cur[S_DCNT_L +: 3]};
                                if (cur[S_CVLD])
                                    stat_corr_slots <= stat_corr_slots - 3'd1;
                                eresp = RSP_OK;
                                make_evt(EV_MAINT, 4'h0, ev_month,
                                         cur[S_TOK_L +: 32], 8'd0,
                                         {8'd0, ev_op}, 24'd0, {6'd0, ev_op});
                            end
                        end
                        default: eresp = CMD_ERR_OP;
                        endcase
                        mnt_rsp_vld <= 1'b1;
                        mnt_rsp     <= eresp;
                    end
                end

                default: begin
                    eresp = RSP_ERR_KIND;
                end
                endcase // ev_src

                rsp_q   <= eresp;
                ack_vec <= (9'b1 << ev_src);
                fsm     <= S_DONE;

                if (push_evt) begin
                    fifo_wr  <= 1'b1;
                    fifo_din <= evt;
                    if (fifo_full) stat_ovf <= 1'b1;
                end
            end

            //------------------------------------------------------------------
            S_DONE: begin
                ack_vec     <= 9'b0;
                dec_rsp_vld <= 1'b0;
                cls_rsp_vld <= 1'b0;
                q_rsp_vld   <= 1'b0;
                mnt_rsp_vld <= 1'b0;
                fifo_wr     <= 1'b0;
                fsm         <= S_IDLE;
            end

            default: fsm <= S_IDLE;
            endcase
        end
    end
endmodule
