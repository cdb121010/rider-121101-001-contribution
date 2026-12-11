//==============================================================================
// tb_subsidy.v
//   Directed self-checking verification for subsidy_top.
//
//   Drives four independent platform clocks (different periods/phases), one
//   independent fund-receipt clock and the collection clock.  Covers in one
//   run:
//     P1  single-source waiting -> two-source dispute -> unique city ruling
//         (mask selects source 1) -> partial arrival -> pre-close refund with
//         isolation to one batch.
//     P2  the headline collision: receipt + platform correction + window close
//         + rider query all pending at the same settlement moment, with the
//         host result reader stopped for exactly 48 collection beats; verifies
//         close-time ordering (receipt committed before freeze is in the
//         slip), frozen-slip immutability, late receipt from the rejected old
//         source cannot move attribution, post-close refund/correction index,
//         submission/receipt retransmit idempotency, FIFO retention and
//         storage occupancy.
//     P3  four-platform aggregation in one month (mask 0xF), per-party
//         confirmations, partial arrival and per-amount refund isolation,
//         decision/close immutability and release prerequisites.
//     P4  retention quota: 3 month slots full -> explicit DEFER_SLOTS before
//         the next amount; release frees a slot; 4-details/month ->
//         DEFER_DETAIL; cross-port duplicate detection; unknown batch and zero
//         amount error codes.
//
//   Outputs: build/subsidy.vcd and build/subsidy_summary.txt; prints
//   TEST_PASS / TEST_FAIL and exits with a status code.
//==============================================================================
`timescale 1ns/1ps
module tb_subsidy;

    localparam integer PLAT_N = 4;
    localparam integer PW     = 112;
    localparam integer RW     = 57;
    localparam integer QRW    = 648;
    localparam integer EVW    = 128;

    // Response / status / event codes (mirror settle_engine.v).
    localparam [3:0] RSP_OK=4'h0, RSP_DUP=4'h1, RSP_DEFER_SLOTS=4'h2,
                     RSP_DEFER_DETAIL=4'h3, RSP_ERR_AMOUNT=4'h5,
                     RSP_ERR_BATCH=4'h6, CMD_ERR_NOMONTH=4'h8,
                     CMD_ERR_MASK=4'h9, CMD_ERR_DECIDED=4'hA,
                     CMD_ERR_STATE=4'hB, CMD_ERR_NOTREADY=4'hC;
    localparam [2:0] ST_WAIT=3'd0, ST_ATTR=3'd1, ST_PAID=3'd2, ST_DISPUTE=3'd3;
    localparam [3:0] EV_SUBMIT=4'h1, EV_DUP=4'h2, EV_DECIDE=4'h3, EV_SLIP=4'h4,
                     EV_PAY=4'h5, EV_REFUND=4'h6, EV_CORR=4'h7, EV_LATE=4'h8,
                     EV_DEFER=4'h9, EV_MAINT=4'hA;
    localparam [3:0] F_POSTCLOSE=4'h2, F_REJECTED=4'h4, F_DUP=4'h8;
    localparam [1:0] PK_SUBMIT=2'd0, PK_CORR=2'd1;
    localparam [1:0] OP_ACK_SLIP=2'd1, OP_ACK_CORR=2'd2, OP_RELEASE=2'd3;

    // Query response offsets (mirror settle_engine.v).
    localparam integer Q_FOUND=0, Q_STATUS_L=1, Q_CLOSED=4, Q_DECIDED=5,
                      Q_ACK=6, Q_CVLD=7, Q_CMASK_L=8, Q_CCNT_L=16,
                      Q_MON_L=20, Q_TOK_L=36, Q_DCNT_L=68, Q_SLIPID_L=71,
                      Q_SAPR_L=87, Q_SARV_L=111, Q_SREF_L=135,
                      Q_TAPR_L=159, Q_TARV_L=183, Q_TREF_L=207, Q_DBASE=231;
    localparam integer D_VLD=0, D_ATTR=1, D_REJ=2, D_SRC_L=3, D_BAT_L=11,
                      D_APR_L=27, D_ARV_L=51, D_REF_L=75;

    //--------------------------------------------------------------------------
    // Clocks and resets: every clock has an independent period/phase.
    //--------------------------------------------------------------------------
    reg clk = 1'b0;
    always #5 clk = ~clk;                 // collection clock: 10 ns

    reg [PLAT_N-1:0] pclk = 4'b0000;
    always #6  pclk[0] = ~pclk[0];        // platform 0: 12 ns
    always #9  pclk[1] = ~pclk[1];        // platform 1: 18 ns
    always #7  pclk[2] = ~pclk[2];        // platform 2: 14 ns
    always #11 pclk[3] = ~pclk[3];        // platform 3: 22 ns

    reg rcv_clk = 1'b0;
    always #5.5 rcv_clk = ~rcv_clk;       // receipt clock: 11 ns

    reg rst_n = 1'b0;
    reg [PLAT_N-1:0] p_rst_n = 4'b0000;
    reg rcv_rst_n = 1'b0;
    initial begin
        #100 rst_n    = 1'b1;
        #20  p_rst_n  = 4'hF;
        #10  rcv_rst_n= 1'b1;
    end

    integer cyc = 0;
    always @(posedge clk) cyc = cyc + 1;

    //--------------------------------------------------------------------------
    // DUT wiring.
    //--------------------------------------------------------------------------
    reg  [PLAT_N-1:0]        p_valid = 4'b0000;
    wire [PLAT_N-1:0]        p_ready, p_done;
    reg  [PLAT_N*PW-1:0]     p_data = 0;
    wire [PLAT_N*4-1:0]      p_rsp;

    reg                      rcv_valid = 1'b0;
    wire                     rcv_ready, rcv_done;
    reg  [RW-1:0]            rcv_data = 0;
    wire [3:0]               rcv_rsp;

    reg                      dec_valid = 1'b0;
    reg [15:0]               dec_month = 0;
    reg [7:0]                dec_mask = 0;
    wire                     dec_ready, dec_rsp_vld;
    wire [3:0]               dec_rsp;

    reg                      cls_valid = 1'b0;
    reg [15:0]               cls_month = 0;
    wire                     cls_ready, cls_rsp_vld;
    wire [3:0]               cls_rsp;

    reg                      q_valid = 1'b0;
    reg [31:0]               q_token = 0;
    reg [15:0]               q_month = 0;
    wire                     q_ready, q_rsp_vld;
    wire [QRW-1:0]           q_resp;

    reg                      mnt_valid = 1'b0;
    reg [15:0]               mnt_month = 0;
    reg [1:0]                mnt_op = 0;
    wire                     mnt_ready, mnt_rsp_vld;
    wire [3:0]               mnt_rsp;

    reg                      res_rd = 1'b0;
    wire [EVW-1:0]           res_data;
    wire                     res_vld, res_full;
    wire [6:0]               res_count;

    wire [2:0]               stat_slots_used;
    wire [5:0]               stat_details;
    wire [2:0]               stat_corr_slots;
    wire [15:0]              stat_dup, stat_defer;
    wire                     stat_ovf;
    wire [4:0]               port_pending;
    wire                     win_tick;

    subsidy_top #(.PLAT_N(PLAT_N)) dut (
        .clk(clk), .rst_n(rst_n),
        .pclk(pclk), .p_rst_n(p_rst_n), .p_valid(p_valid),
        .p_ready(p_ready), .p_data(p_data), .p_done(p_done), .p_rsp(p_rsp),
        .rcv_clk(rcv_clk), .rcv_rst_n(rcv_rst_n), .rcv_valid(rcv_valid),
        .rcv_ready(rcv_ready), .rcv_data(rcv_data),
        .rcv_done(rcv_done), .rcv_rsp(rcv_rsp),
        .dec_valid(dec_valid), .dec_month(dec_month), .dec_mask(dec_mask),
        .dec_ready(dec_ready), .dec_rsp_vld(dec_rsp_vld), .dec_rsp(dec_rsp),
        .cls_valid(cls_valid), .cls_month(cls_month),
        .cls_ready(cls_ready), .cls_rsp_vld(cls_rsp_vld), .cls_rsp(cls_rsp),
        .q_valid(q_valid), .q_token(q_token), .q_month(q_month),
        .q_ready(q_ready), .q_rsp_vld(q_rsp_vld), .q_resp(q_resp),
        .mnt_valid(mnt_valid), .mnt_month(mnt_month), .mnt_op(mnt_op),
        .mnt_ready(mnt_ready), .mnt_rsp_vld(mnt_rsp_vld), .mnt_rsp(mnt_rsp),
        .res_rd(res_rd), .res_data(res_data), .res_vld(res_vld),
        .res_count(res_count), .res_full(res_full),
        .stat_slots_used(stat_slots_used), .stat_details(stat_details),
        .stat_corr_slots(stat_corr_slots), .stat_dup(stat_dup),
        .stat_defer(stat_defer), .stat_ovf(stat_ovf),
        .port_pending(port_pending), .win_tick(win_tick)
    );

    initial begin
        $dumpfile("build/subsidy.vcd");
        $dumpvars(0, tb_subsidy);
    end
    initial begin
        #5_000_000;
        $display("WATCHDOG TIMEOUT at %0t", $time);
        $finish_and_return(99);
    end

    //--------------------------------------------------------------------------
    // Check framework + scoreboard storage.
    //--------------------------------------------------------------------------
    integer errors = 0;
    integer checks = 0;
    task check;
        input        cond;
        input [1023:0] tag;
        begin
            checks = checks + 1;
            if (cond !== 1'b1) begin
                errors = errors + 1;
                $display("  [FAIL #%0d] %0s  @%0t", checks, tag, $time);
            end else begin
                $display("  [ok   #%0d] %0s", checks, tag);
            end
        end
    endtask

    // Captured host event queue.
    reg [EVW-1:0] cap [0:127];
    integer cap_n;
    integer max_occ;
    always @(posedge clk)
        if (res_count > max_occ) max_occ = res_count;

    // Latched CDC responses for transactions launched without blocking wait.
    reg [3:0] prsp_lat [0:3];
    reg       pdone_seen [0:3];
    reg [3:0] rrsp_lat;
    reg       rdone_seen;
    always @(posedge pclk[0]) if (p_done[0]) begin
        prsp_lat[0] <= p_rsp[0*4 +: 4]; pdone_seen[0] <= 1'b1; end
    always @(posedge pclk[1]) if (p_done[1]) begin
        prsp_lat[1] <= p_rsp[1*4 +: 4]; pdone_seen[1] <= 1'b1; end
    always @(posedge pclk[2]) if (p_done[2]) begin
        prsp_lat[2] <= p_rsp[2*4 +: 4]; pdone_seen[2] <= 1'b1; end
    always @(posedge pclk[3]) if (p_done[3]) begin
        prsp_lat[3] <= p_rsp[3*4 +: 4]; pdone_seen[3] <= 1'b1; end
    always @(posedge rcv_clk) if (rcv_done) begin
        rrsp_lat <= rcv_rsp; rdone_seen <= 1'b1; end

    // Window timer cadence monitor (detect tick at stable negedge).
    integer last_tick_cyc;
    reg     tick_seen;
    integer tick_gap_bad;
    always @(negedge clk) begin
        if (win_tick) begin
            if (tick_seen && (cyc - last_tick_cyc) != 256) begin
                tick_gap_bad = tick_gap_bad + 1;
                $display("  [TICK] gap=%0d expected 256", cyc - last_tick_cyc);
            end
            last_tick_cyc = cyc;
            tick_seen = 1'b1;
        end
    end

    //--------------------------------------------------------------------------
    // Transaction drivers.
    //--------------------------------------------------------------------------
    task automatic pack_p;
        input integer ch;
        input [1:0]   kind;
        input [31:0]  tok;
        input [15:0]  mon;
        input [7:0]   src;
        input [15:0]  bat;
        input [23:0]  amt;
        input [7:0]   seq;
        integer b;
        begin
            b = ch * PW;
            p_data[b + 110 +: 2]  = kind;
            p_data[b + 78  +: 32] = tok;
            p_data[b + 62  +: 16] = mon;
            p_data[b + 54  +: 8]  = src;
            p_data[b + 38  +: 16] = bat;
            p_data[b + 14  +: 24] = amt;
            p_data[b + 6   +: 8]  = seq;
        end
    endtask

    // One source-domain push handshake; returns after the launch edge.
    task automatic launch_p;
        input integer ch;
        begin
            @(negedge pclk[ch]);
            p_valid[ch] = 1'b1;
            @(posedge pclk[ch]);
            @(negedge pclk[ch]);
            p_valid[ch] = 1'b0;
        end
    endtask

    task automatic send_p;
        input integer ch;
        input [1:0]   kind;
        input [31:0]  tok;
        input [15:0]  mon;
        input [7:0]   src;
        input [15:0]  bat;
        input [23:0]  amt;
        input [7:0]   seq;
        output [3:0]  rsp;
        begin
            pack_p(ch, kind, tok, mon, src, bat, amt, seq);
            launch_p(ch);
            wait (p_done[ch] === 1'b1);
            rsp = p_rsp[ch*4 +: 4];
            @(negedge pclk[ch]);
        end
    endtask

    task automatic pack_r;
        input [7:0]  src;
        input [15:0] bat;
        input [23:0] amt;
        input        refund;
        input [7:0]  seq;
        begin
            rcv_data[49 +: 8]  = seq;
            rcv_data[48]       = refund;
            rcv_data[40 +: 8]  = src;
            rcv_data[24 +: 16] = bat;
            rcv_data[0  +: 24] = amt;
        end
    endtask

    task automatic launch_r;
        begin
            @(negedge rcv_clk);
            rcv_valid = 1'b1;
            @(posedge rcv_clk);
            @(negedge rcv_clk);
            rcv_valid = 1'b0;
        end
    endtask

    task automatic send_r;
        input [7:0]  src;
        input [15:0] bat;
        input [23:0] amt;
        input        refund;
        input [7:0]  seq;
        output [3:0] rsp;
        begin
            pack_r(src, bat, amt, refund, seq);
            launch_r;
            wait (rcv_done === 1'b1);
            rsp = rcv_rsp;
            @(negedge rcv_clk);
        end
    endtask

    task automatic send_dec;
        input [15:0] m;
        input [7:0]  mask;
        output [3:0] sr;
        begin
            @(negedge clk);
            dec_month = m; dec_mask = mask; dec_valid = 1'b1;
            wait (dec_ready === 1'b1);
            @(posedge clk);
            @(negedge clk);
            dec_valid = 1'b0;
            wait (dec_rsp_vld === 1'b1);
            sr = dec_rsp;
            @(negedge clk);
        end
    endtask

    task automatic send_close;
        input [15:0] m;
        output [3:0] sr;
        begin
            @(negedge clk);
            cls_month = m; cls_valid = 1'b1;
            wait (cls_ready === 1'b1);
            @(posedge clk);
            @(negedge clk);
            cls_valid = 1'b0;
            wait (cls_rsp_vld === 1'b1);
            sr = cls_rsp;
            @(negedge clk);
        end
    endtask

    task automatic send_mnt;
        input [15:0] m;
        input [1:0]  op;
        output [3:0] sr;
        begin
            @(negedge clk);
            mnt_month = m; mnt_op = op; mnt_valid = 1'b1;
            wait (mnt_ready === 1'b1);
            @(posedge clk);
            @(negedge clk);
            mnt_valid = 1'b0;
            wait (mnt_rsp_vld === 1'b1);
            sr = mnt_rsp;
            @(negedge clk);
        end
    endtask

    // Decoded query state.
    reg        qf, qc, qd, qa, qcv;
    reg [2:0]  qs;
    reg [7:0]  qcmask;
    reg [3:0]  qccnt;
    reg [15:0] qmon, qslip;
    reg [31:0] qtok;
    reg [2:0]  qdcnt;
    reg [23:0] qsapr, qsarv, qsref, qtapr, qtarv, qtref;
    reg        qdvld [0:3], qdattr [0:3], qdrej [0:3];
    reg [7:0]  qdsrc [0:3];
    reg [15:0] qdbat [0:3];
    reg [23:0] qdapr [0:3], qdarv [0:3], qdref [0:3];
    integer qk;

    task decode_q;
        input [QRW-1:0] q;
        begin
            qf    = q[Q_FOUND];
            qs    = q[Q_STATUS_L +: 3];
            qc    = q[Q_CLOSED];
            qd    = q[Q_DECIDED];
            qa    = q[Q_ACK];
            qcv   = q[Q_CVLD];
            qcmask= q[Q_CMASK_L +: 8];
            qccnt = q[Q_CCNT_L +: 4];
            qmon  = q[Q_MON_L +: 16];
            qtok  = q[Q_TOK_L +: 32];
            qdcnt = q[Q_DCNT_L +: 3];
            qslip = q[Q_SLIPID_L +: 16];
            qsapr = q[Q_SAPR_L +: 24];
            qsarv = q[Q_SARV_L +: 24];
            qsref = q[Q_SREF_L +: 24];
            qtapr = q[Q_TAPR_L +: 24];
            qtarv = q[Q_TARV_L +: 24];
            qtref = q[Q_TREF_L +: 24];
            for (qk = 0; qk < 4; qk = qk + 1) begin
                qdvld[qk]  = q[Q_DBASE + qk*104 + D_VLD];
                qdattr[qk] = q[Q_DBASE + qk*104 + D_ATTR];
                qdrej[qk]  = q[Q_DBASE + qk*104 + D_REJ];
                qdsrc[qk]  = q[Q_DBASE + qk*104 + D_SRC_L +: 8];
                qdbat[qk]  = q[Q_DBASE + qk*104 + D_BAT_L +: 16];
                qdapr[qk]  = q[Q_DBASE + qk*104 + D_APR_L +: 24];
                qdarv[qk]  = q[Q_DBASE + qk*104 + D_ARV_L +: 24];
                qdref[qk]  = q[Q_DBASE + qk*104 + D_REF_L +: 24];
            end
        end
    endtask

    task automatic do_query;
        input [31:0] tok;
        input [15:0] m;
        begin
            @(negedge clk);
            q_token = tok; q_month = m; q_valid = 1'b1;
            wait (q_ready === 1'b1);
            @(posedge clk);
            @(negedge clk);
            q_valid = 1'b0;
            wait (q_rsp_vld === 1'b1);
            decode_q(q_resp);
            @(negedge clk);
        end
    endtask

    // Event decode globals.
    reg [3:0]  ekind, eflags, ecode;
    reg [15:0] emon, ebat, ecyc;
    reg [31:0] etok;
    reg [7:0]  esrc;
    reg [23:0] eamt;
    task decode_evt;
        input [EVW-1:0] e;
        begin
            ekind  = e[127:124];
            eflags = e[123:120];
            emon   = e[119:104];
            etok   = e[103:72];
            esrc   = e[71:64];
            ebat   = e[63:48];
            eamt   = e[47:24];
            ecode  = e[23:16];
            ecyc   = e[15:0];
        end
    endtask

    // Pop every currently available result event into cap[].
    task automatic drain_fifo;
        begin
            res_rd = 1'b0;
            while (res_vld === 1'b1) begin
                @(negedge clk);
                if (res_vld === 1'b1) begin
                    cap[cap_n] = res_data;
                    cap_n = cap_n + 1;
                    res_rd = 1'b1;
                    @(posedge clk);
                    @(negedge clk);
                    res_rd = 1'b0;
                end
            end
        end
    endtask

    function integer evt_index_of;
        input [3:0] kind;
        input [15:0] month;
        integer k;
        begin
            evt_index_of = -1;
            for (k = 0; k < cap_n; k = k + 1)
                if (cap[k][127:124] == kind && cap[k][119:104] == month)
                    evt_index_of = k;
        end
    endfunction

    //--------------------------------------------------------------------------
    // Main scenario.
    //--------------------------------------------------------------------------
    reg [31:0] TOK;
    reg [15:0] M;
    reg [3:0]  rsp;
    reg [3:0]  drsp, crsp, mrsp, q_unused;
    reg [QRW-1:0] qr_coll;
    integer t0;
    reg stop48;

    initial begin : main
        TOK = 32'hC0FF_EE01;
        M   = 16'd12;
        cap_n = 0; max_occ = 0; errors = 0; checks = 0;
        stop48 = 1'b0;
        tick_seen = 1'b0; tick_gap_bad = 0; last_tick_cyc = 0;
        for (qk=0;qk<4;qk=qk+1) begin pdone_seen[qk]=1'b0; prsp_lat[qk]=0; end
        rdone_seen = 1'b0; rrsp_lat = 0;

        wait (rst_n === 1'b1 && p_rst_n === 4'hF && rcv_rst_n === 1'b1);
        repeat (6) @(posedge clk);
        $display("==== TB start @%0t ====", $time);

        //======================================================================
        // P1: waiting -> dispute -> unique attribution -> partial + refund
        //======================================================================
        $display("---- P1: conflict formation and unique decision ----");
        send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd100, 24'd10000, 8'd1, rsp);
        check(rsp === RSP_OK, "P1 E1 platform1 batch100 accepted");
        check(stat_slots_used === 3'd1 && stat_details === 6'd1,
              "P1 storage: 1 slot / 1 detail");

        do_query(TOK, M);
        check(qf === 1'b1 && qs === ST_WAIT && qdcnt === 3'd1,
              "P1 Q1: month waiting with one claim");
        check(qdsrc[0] === 8'd1 && qdbat[0] === 16'd100 &&
              qdapr[0] === 24'd10000 && qtapr === 24'd0,
              "P1 Q1: detail tuple correct, nothing attributed yet");

        send_p(1, PK_SUBMIT, TOK, M, 8'd2, 16'd101, 24'd20000, 8'd1, rsp);
        check(rsp === RSP_OK, "P1 E2 platform2 batch101 accepted on pclk1");
        check(stat_slots_used === 3'd1 && stat_details === 6'd2,
              "P1 storage: 1 slot / 2 details (same month aggregation)");

        do_query(TOK, M);
        check(qs === ST_DISPUTE && qdcnt === 3'd2,
              "P1 Q2: two sources same month -> source dispute, not countable");

        send_dec(M, 8'h01, drsp);          // unique ruling: source 1 wins
        check(drsp === RSP_OK, "P1 decision mask=0x01 accepted");
        do_query(TOK, M);
        check(qs === ST_ATTR && qdattr[0] === 1'b1 && qdrej[0] === 1'b0 &&
              qdattr[1] === 1'b0 && qdrej[1] === 1'b1,
              "P1 Q3: unique attribution marks src1 won, src2 rejected");
        check(qtapr === 24'd10000 && qdapr[1] === 24'd20000,
              "P1 Q3: attributed total only winner 10000; loser amount retained");

        send_r(8'd1, 16'd100, 24'd6000, 1'b0, 8'd1, rsp);
        check(rsp === RSP_OK, "P1 receipt R1 partial arrival 6000");
        do_query(TOK, M);
        check(qdarv[0] === 24'd6000 && qs === ST_ATTR,
              "P1 Q4: partial arrival 6000 visible, still attributed/open");

        send_r(8'd1, 16'd100, 24'd1000, 1'b1, 8'd2, rsp);
        check(rsp === RSP_OK, "P1 pre-close refund 1000 against batch100");
        do_query(TOK, M);
        check(qdarv[0] === 24'd6000 && qdref[0] === 24'd1000,
              "P1 Q5: refund isolated to batch100 amount; arrived stays 6000");

        cap_n = 0;
        drain_fifo;
        check(cap_n === 5, "P1 result FIFO holds 5 ordered events");
        decode_evt(cap[0]); check(ekind===EV_SUBMIT && esrc===8'd1 && ebat===16'd100, "P1 evt0 submit src1");
        decode_evt(cap[1]); check(ekind===EV_SUBMIT && esrc===8'd2 && ebat===16'd101, "P1 evt1 submit src2");
        decode_evt(cap[2]); check(ekind===EV_DECIDE && emon===M && ecode===8'h01, "P1 evt2 decision mask");
        decode_evt(cap[3]); check(ekind===EV_PAY && eamt===24'd6000 && ecode===8'd1, "P1 evt3 pay 6000");
        decode_evt(cap[4]); check(ekind===EV_REFUND && eamt===24'd1000 && ecode===8'd2, "P1 evt4 refund 1000");

        //======================================================================
        // P2: 48-beat host stop + simultaneous close/receipt/correction/query
        //======================================================================
        $display("---- P2: 48-beat read stop with collision and late events ----");
        cap_n = 0;
        res_rd = 1'b0;
        for (qk=0;qk<4;qk=qk+1) pdone_seen[qk]=1'b0;
        rdone_seen = 1'b0;
        t0 = $time;

        fork
        begin : stop_window
            repeat (48) @(posedge clk);
            stop48 = 1'b1;
        end
        begin : collision_burst
            // R2: completing receipt 3000 (seq3), launched on rcv domain.
            pack_r(8'd1, 16'd100, 24'd3000, 1'b0, 8'd3);
            launch_r;
            wait (port_pending[4] === 1'b1);   // synchronized into core

            // C1: platform correction for month M / source 2 on pclk1.
            pack_p(1, PK_CORR, TOK, M, 8'd2, 16'd101, 24'd0, 8'd1);
            launch_p(1);
            wait (port_pending[1] === 1'b1);

            // Close and query asserted together while receipt+correction pending.
            fork
            begin : close_driver
                @(negedge clk);
                cls_month = M; cls_valid = 1'b1;
                wait (cls_ready === 1'b1);
                @(posedge clk);
                @(negedge clk);
                cls_valid = 1'b0;
                wait (cls_rsp_vld === 1'b1);
                crsp = cls_rsp;
            end
            begin : query_driver
                @(negedge clk);
                q_token = TOK; q_month = M; q_valid = 1'b1;
                wait (q_ready === 1'b1);
                @(posedge clk);
                @(negedge clk);
                q_valid = 1'b0;
                wait (q_rsp_vld === 1'b1);
                qr_coll = q_resp;
                decode_q(q_resp);
            end
            join

            wait (rdone_seen === 1'b1);
            wait (pdone_seen[1] === 1'b1);

            check(crsp === RSP_OK, "P2 close collision serviced OK");
            check(qf===1'b1 && qc===1'b1 && qs===ST_PAID,
                  "P2 Qcoll: closed month reports paid");
            check(qsapr===24'd10000 && qsarv===24'd9000 && qsref===24'd1000,
                  "P2 slip frozen WITH colliding R2: apr=10000 arv=9000 ref=1000");
            check(qdarv[0]===24'd9000 && qdref[0]===24'd1000,
                  "P2 live winner detail: arrived 9000 refund 1000");
            check(qcv===1'b1 && qccnt===4'd1 && qcmask===8'h02,
                  "P2 correction index: C1 src2 pending (count1 mask02)");
            check(rrsp_lat===RSP_OK && prsp_lat[1]===RSP_OK,
                  "P2 crossing CDC responses for R2 and C1 OK");

            // Post-freeze events while host still not reading.
            send_r(8'd1, 16'd100, 24'd2000, 1'b1, 8'd4, rsp);
            check(rsp === RSP_OK, "P2 R3 post-close refund 2000");
            send_r(8'd2, 16'd101, 24'd20000, 1'b0, 8'd2, rsp);
            check(rsp === RSP_OK, "P2 R4 late receipt from rejected old source2");
            send_p(0, PK_CORR, TOK, M, 8'd1, 16'd100, 24'd5000, 8'd2, rsp);
            check(rsp === RSP_OK, "P2 C2 late correction src1");
            send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd100, 24'd10000, 8'd1, rsp);
            check(rsp === RSP_DUP, "P2 retransmit E1 rejected as duplicate");
            send_r(8'd1, 16'd100, 24'd6000, 1'b0, 8'd1, rsp);
            check(rsp === RSP_DUP, "P2 retransmit R1 receipt deduplicated");
        end
        join
        $display("  [P2] stop window elapsed; burst wall time=%0t ns (48 beats=480 ns), stop48=%0d",
                 $time - t0, stop48);
        check(stop48 === 1'b1, "P2 host read stopped for 48 collection beats");
        check(res_rd === 1'b0, "P2 result read remained de-asserted during stall");

        // Host recovers and drains: every confirmation and correction survives.
        drain_fifo;
        check(cap_n === 8, "P2 recovery drains exactly 8 retained events");
        decode_evt(cap[0]);
        check(ekind===EV_PAY && eamt===24'd3000 && esrc===8'd1 && ecode===8'd3,
              "P2 evt0 = colliding R2 pay 3000 (ordered before close)");
        decode_evt(cap[1]);
        check(ekind===EV_CORR && esrc===8'd2 && ecode===8'd1, "P2 evt1 = C1 correction src2");
        decode_evt(cap[2]);
        check(ekind===EV_SLIP && emon===M && eamt===24'd10000 && ebat===16'd0,
              "P2 evt2 = frozen slip id0 approved 10000");
        decode_evt(cap[3]);
        check(ekind===EV_REFUND && eflags===F_POSTCLOSE && eamt===24'd2000,
              "P2 evt3 = post-close refund 2000 flagged");
        decode_evt(cap[4]);
        check(ekind===EV_PAY && eflags===(F_POSTCLOSE|F_REJECTED) &&
              esrc===8'd2 && eamt===24'd20000,
              "P2 evt4 = late old-source receipt flagged postclose+rejected");
        decode_evt(cap[5]);
        check(ekind===EV_CORR && esrc===8'd1 && ecode===8'd2, "P2 evt5 = C2 correction src1");
        decode_evt(cap[6]);
        check(ekind===EV_DUP && eflags===F_DUP && ecode===RSP_DUP, "P2 evt6 = duplicate submission notice");
        decode_evt(cap[7]);
        check(ekind===EV_DUP && ecode===RSP_DUP, "P2 evt7 = duplicate receipt notice");

        do_query(TOK, M);
        check(qf===1'b1 && qc===1'b1 && qs===ST_PAID, "P2 final query still closed/paid");
        check(qsapr===24'd10000 && qsarv===24'd9000 && qsref===24'd1000,
              "P2 OLD SLIP UNCHANGED after late refund/receipt/correction");
        check(qtapr===24'd10000 && qtarv===24'd9000 && qtref===24'd3000,
              "P2 live attributed totals: apr10000 arv9000 ref3000");
        check(qdarv[0]===24'd9000 && qdref[0]===24'd3000,
              "P2 winner detail live amounts (1000 pre + 2000 post refund)");
        check(qdattr[1]===1'b0 && qdrej[1]===1'b1 &&
              qdarv[1]===24'd20000,
              "P2 rejected source2 receipt kept on ledger but excluded from attribution");
        check(qcv===1'b1 && qccnt===4'd4 && qcmask===8'h03,
              "P2 correction index pending: 4 items, sources {1,2} for next verification");
        check(stat_dup===16'd2, "P2 duplicate counter = 2");
        check(stat_ovf===1'b0 && res_full===1'b0, "P2 no FIFO overflow");
        check(max_occ <= 10, "P2 FIFO peak occupancy <= 10 during stall");
        $display("  [STAT] max FIFO occupancy seen = %0d (depth 64)", max_occ);

        //======================================================================
        // P3: release M, then four-platform aggregation + per-party confirm
        //======================================================================
        $display("---- P3: maintenance release and 4-platform aggregation ----");
        send_mnt(M, OP_ACK_CORR, mrsp);
        check(mrsp===RSP_OK, "P3 ack correction index clears review");
        check(stat_corr_slots===3'd0, "P3 correction slot count drops");
        send_mnt(M, OP_ACK_SLIP, mrsp);
        check(mrsp===RSP_OK, "P3 ack slip (used by verification)");
        send_mnt(M, OP_RELEASE, mrsp);
        check(mrsp===RSP_OK, "P3 release month M slot");
        check(stat_slots_used===3'd0 && stat_details===6'd0,
              "P3 storage fully released after verified close");
        cap_n = 0;
        drain_fifo;
        check(cap_n===3, "P3 three MAINT events drained");

        send_mnt(16'd9999, OP_RELEASE, mrsp);
        check(mrsp===CMD_ERR_NOMONTH, "P3 release unknown month -> NOMONTH");
        send_dec(16'd7777, 8'h01, drsp);
        check(drsp===CMD_ERR_NOMONTH, "P3 decision unknown month -> NOMONTH");
        send_close(16'd7777, crsp);
        check(crsp===CMD_ERR_NOMONTH, "P3 close unknown month -> NOMONTH");

        M = 16'd30;
        for (qk=0; qk<4; qk=qk+1) begin
            send_p(qk, PK_SUBMIT, TOK, M, qk[7:0]+8'd1,
                   16'd200 + qk[15:0], 24'd1000, 8'd1, rsp);
            check(rsp===RSP_OK, "P3 four platform submissions accepted on separate clocks");
        end
        check(stat_slots_used===3'd1 && stat_details===6'd4,
              "P3 month30: one slot with exactly 4 details");
        do_query(TOK, M);
        check(qs===ST_DISPUTE && qdcnt===3'd4,
              "P3 before ruling: four distinct sources shown as dispute/pending");

        send_dec(M, 8'h0F, drsp);
        check(drsp===RSP_OK, "P3 decision mask 0x0F attributes all four");
        do_query(TOK, M);
        check(qs===ST_ATTR && qtapr===24'd4000 &&
              qdattr[0]&&qdattr[1]&&qdattr[2]&&qdattr[3],
              "P3 all four details attributed, total approved 4000");

        send_r(8'd1, 16'd200, 24'd1000, 1'b0, 8'd1, rsp); // full
        send_r(8'd2, 16'd201, 24'd500,  1'b0, 8'd1, rsp); // partial
        send_r(8'd3, 16'd202, 24'd1000, 1'b0, 8'd1, rsp); // full then return
        send_r(8'd3, 16'd202, 24'd400,  1'b1, 8'd2, rsp); // partial refund
        check(rsp===RSP_OK, "P3 four fund confirmations processed");

        send_close(M, crsp);
        check(crsp===RSP_OK, "P3 close month30");
        do_query(TOK, M);
        check(qc===1'b1 && qs===ST_PAID, "P3 closed with arrivals -> paid");
        check(qsapr===24'd4000 && qsarv===24'd2500 && qsref===24'd400,
              "P3 slip totals apr4000 arv2500 ref400");
        check(qdarv[0]===1000 && qdref[0]===0,    "P3 batch200 full arrival untouched");
        check(qdarv[1]===500  && qdref[1]===0,    "P3 batch201 partial 500");
        check(qdarv[2]===1000 && qdref[2]===400,  "P3 batch202 refund 400 isolated");
        check(qdarv[3]===0    && qdref[3]===0,    "P3 batch203 pending confirmation");
        check(qtref===24'd400 && qtarv===24'd2500, "P3 aggregate arrived/refund");

        send_dec(M, 8'h0F, drsp);
        check(drsp===CMD_ERR_DECIDED, "P3 second decision rejected (first ruling final)");
        send_close(M, crsp);
        check(crsp===CMD_ERR_STATE, "P3 second close rejected (one slip per month)");
        send_mnt(M, OP_RELEASE, mrsp);
        check(mrsp===CMD_ERR_NOTREADY, "P3 release before slip ack rejected");
        send_mnt(M, OP_ACK_SLIP, mrsp);
        check(mrsp===RSP_OK, "P3 ack slip");
        send_mnt(M, OP_RELEASE, mrsp);
        check(mrsp===RSP_OK, "P3 release month30");
        check(stat_slots_used===3'd0 && stat_details===6'd0, "P3 slots empty again");

        cap_n = 0;
        drain_fifo;
        // 3 unknown-command defers + 4 submit + decide + 4 receipts + slip
        // + ack_slip + release = 15
        check(cap_n===15, "P3 FIFO drained 15 events (auditable stream)");
        begin : find_slip30
            integer idx;
            idx = evt_index_of(EV_SLIP, 16'd30);
            check(idx >= 0, "P3 slip event for month30 present");
            if (idx >= 0) begin
                decode_evt(cap[idx]);
                check(eamt===24'd4000 && ebat===16'd1, "P3 slip30 frozen approved 4000 id1");
            end
        end

        //======================================================================
        // P4: retention quota, detail quota, cross-port dedup, error codes
        //======================================================================
        $display("---- P4: storage quotas and explicit deferral reasons ----");
        for (qk=0; qk<3; qk=qk+1) begin
            M = 16'd100 + qk[15:0];
            send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd500 + qk[15:0],
                   24'd1000, 8'd1, rsp);
            check(rsp===RSP_OK, "P4 fill retained month");
            send_close(M, crsp);
            check(crsp===RSP_OK, "P4 close retained month (slip unacked)");
        end
        check(stat_slots_used===3'd3, "P4 all 3 month slots retained");

        // A retained 16-bit month number must not be reused by another token.
        send_p(0, PK_SUBMIT, 32'hDEAD_BEEF, 16'd101, 8'd1, 16'd700,
               24'd1000, 8'd1, rsp);
        check(rsp===RSP_DEFER_SLOTS,
              "P4 reuse retained month101 under other token -> DEFER_SLOTS");
        check(stat_slots_used===3'd3, "P4 month-number reuse refusal allocates nothing");

        M = 16'd103;
        send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd900, 24'd1000, 8'd1, rsp);
        check(rsp===RSP_DEFER_SLOTS,
              "P4 new month while slots full -> explicit DEFER_SLOTS before amount");
        check(stat_slots_used===3'd3, "P4 deferred submission allocated nothing");
        do_query(TOK, M);
        check(qf===1'b0, "P4 deferred month unqueryable");

        // Zero-amount invalid submission is rejected with a precise code.
        send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd901, 24'd0, 8'd1, rsp);
        check(rsp===RSP_ERR_AMOUNT, "P4 zero approved amount -> ERR_AMOUNT");

        // Clear one retained month through the full ack/release flow.
        send_mnt(16'd100, OP_ACK_SLIP, mrsp);
        check(mrsp===RSP_OK, "P4 ack slip month100");
        send_mnt(16'd100, OP_RELEASE, mrsp);
        check(mrsp===RSP_OK, "P4 release month100 frees slot");
        check(stat_slots_used===3'd2, "P4 two slots remain");

        send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd900, 24'd1000, 8'd1, rsp);
        check(rsp===RSP_OK, "P4 month103 accepted after slot free");
        check(stat_slots_used===3'd3, "P4 three slots used again");

        // Fill month103 to the four-detail limit.
        send_p(0, PK_SUBMIT, TOK, M, 8'd2, 16'd901, 24'd1000, 8'd1, rsp);
        send_p(0, PK_SUBMIT, TOK, M, 8'd3, 16'd902, 24'd1000, 8'd1, rsp);
        send_p(0, PK_SUBMIT, TOK, M, 8'd4, 16'd903, 24'd1000, 8'd1, rsp);
        do_query(TOK, M);
        check(qdcnt===3'd4, "P4 month103 holds 4 details (max)");

        send_p(0, PK_SUBMIT, TOK, M, 8'd5, 16'd904, 24'd1000, 8'd1, rsp);
        check(rsp===RSP_DEFER_DETAIL,
              "P4 fifth detail -> explicit DEFER_DETAIL before accepting");
        do_query(TOK, M);
        check(qdcnt===3'd4, "P4 detail count still 4 after deferral");

        send_p(0, PK_SUBMIT, TOK, M, 8'd1, 16'd900, 24'd1000, 8'd1, rsp);
        check(rsp===RSP_DUP, "P4 exact retransmit on ch0 -> DUP no double entry");
        send_p(1, PK_SUBMIT, TOK, M, 8'd1, 16'd900, 24'd1000, 8'd1, rsp);
        check(rsp===RSP_DUP, "P4 same retransmit via independent pclk1 -> DUP");
        check(stat_dup===16'd4, "P4 global duplicate counter = 4");

        send_r(8'd9, 16'd777, 24'd100, 1'b0, 8'd1, rsp);
        check(rsp===RSP_ERR_BATCH, "P4 receipt for unknown batch -> ERR_BATCH");

        drain_fifo;
        check(stat_ovf===1'b0, "P4 never overflowed event FIFO");
        check(tick_gap_bad===0 && tick_seen===1'b1,
              "P4 256-beat window timer cadence correct");

        $display("==== FINAL STATS slots=%0d details=%0d corr_slots=%0d dup=%0d defer=%0d ovf=%0d maxfifo=%0d tickbad=%0d ====",
                 stat_slots_used, stat_details, stat_corr_slots, stat_dup,
                 stat_defer, stat_ovf, max_occ, tick_gap_bad);

        begin : summary_file
            integer fd;
            fd = $fopen("build/subsidy_summary.txt", "w");
            $fdisplay(fd, "checks=%0d errors=%0d", checks, errors);
            $fdisplay(fd, "slots_used=%0d details=%0d corr_slots=%0d",
                      stat_slots_used, stat_details, stat_corr_slots);
            $fdisplay(fd, "dup=%0d defer=%0d ovf=%0d max_fifo_occ=%0d tick_gap_bad=%0d",
                      stat_dup, stat_defer, stat_ovf, max_occ, tick_gap_bad);
            $fclose(fd);
        end

        if (errors === 0) begin
            $display("TEST_PASS tb_subsidy checks=%0d", checks);
            $finish_and_return(0);
        end else begin
            $display("TEST_FAIL tb_subsidy errors=%0d checks=%0d", errors, checks);
            $finish_and_return(1);
        end
    end
endmodule
