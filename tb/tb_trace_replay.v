//==============================================================================
// tb_trace_replay.v
//   Replays the repository's synthetic event batches (samples/*.hex, decoded
//   exactly like fixture/trace_tb.v: {delay[63:56], type[47:40], A[39:24],
//   B[23:8]}) through the REAL subsidy_top product, instead of the neutral
//   trace-only fixture.
//
//   The trace words intentionally carry only timing/order plus type/A/B (see
//   protocol.md): the full platform tuple (32-bit token, amount, batch for
//   arrivals) is supplied by this reference driver through the product ports
//   using a per-record augmentation table.  All events still cross the real
//   independent pclk / rcv_clk CDC channels.
//
//   Build per case (CASE_ID 1=normal, 2=boundary):
//     iverilog -g2012 -o build/sim/replay_normal.vvp \
//       rtl/*.v fixture/trace_rom.v tb/tb_trace_replay.v \
//       -P tb_trace_replay.FILE='"samples/normal.hex"' \
//       -P tb_trace_replay.CASE_ID=1 \
//       -P tb_trace_replay.DUMP='"build/replay_normal.vcd"'
//==============================================================================
`timescale 1ns/1ps
module tb_trace_replay #(
    parameter FILE    = "samples/normal.hex",
    parameter integer PROFILE = 0,        // 0=auto-detect from trace; 1=conflict M8; 2=timing M15
    parameter DUMP    = "build/replay.vcd"
) ();

    localparam integer PLAT_N = 4;
    localparam integer PW     = 112;
    localparam integer RW     = 57;
    localparam integer QRW    = 648;
    localparam integer EVW    = 128;

    localparam [3:0] RSP_OK=4'h0, RSP_DUP=4'h1;
    localparam [2:0] ST_WAIT=3'd0, ST_ATTR=3'd1, ST_PAID=3'd2, ST_DISPUTE=3'd3;
    localparam [3:0] EV_SUBMIT=4'h1, EV_DECIDE=4'h3, EV_SLIP=4'h4,
                     EV_PAY=4'h5, EV_REFUND=4'h6, EV_CORR=4'h7;
    localparam [3:0] F_POSTCLOSE=4'h2;
    localparam [1:0] PK_SUBMIT=2'd0, PK_CORR=2'd1;

    localparam integer Q_FOUND=0, Q_STATUS_L=1, Q_CLOSED=4, Q_DECIDED=5,
                      Q_CVLD=7, Q_CMASK_L=8, Q_CCNT_L=16, Q_MON_L=20,
                      Q_TOK_L=36, Q_DCNT_L=68, Q_SAPR_L=87, Q_SARV_L=111,
                      Q_SREF_L=135, Q_TAPR_L=159, Q_TARV_L=183, Q_TREF_L=207,
                      Q_DBASE=231;
    localparam integer D_VLD=0, D_ATTR=1, D_REJ=2, D_SRC_L=3, D_BAT_L=11,
                      D_APR_L=27, D_ARV_L=51, D_REF_L=75;

    // ---- reference trace ROM (the same fixture ROM shipped in the repo) ----
    reg [4:0]  addr = 5'd0;
    wire [63:0] word;
    trace_rom #(.FILE(FILE)) u_rom (.address(addr), .word(word));

    // ---- clocks / resets (independent phases) ----
    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg [PLAT_N-1:0] pclk = 4'b0000;
    always #6  pclk[0] = ~pclk[0];
    always #9  pclk[1] = ~pclk[1];
    always #7  pclk[2] = ~pclk[2];
    always #11 pclk[3] = ~pclk[3];
    reg rcv_clk = 1'b0;
    always #5.5 rcv_clk = ~rcv_clk;

    reg rst_n = 1'b0;
    reg [PLAT_N-1:0] p_rst_n = 4'b0000;
    reg rcv_rst_n = 1'b0;
    initial begin
        #100 rst_n = 1'b1;
        #20  p_rst_n = 4'hF;
        #10  rcv_rst_n = 1'b1;
    end

    // ---- DUT wiring ----
    reg  [PLAT_N-1:0] p_valid = 4'b0000;
    wire [PLAT_N-1:0] p_ready, p_done;
    reg  [PLAT_N*PW-1:0] p_data = 0;
    wire [PLAT_N*4-1:0] p_rsp;
    reg  rcv_valid = 1'b0;
    wire rcv_ready, rcv_done;
    reg  [RW-1:0] rcv_data = 0;
    wire [3:0] rcv_rsp;
    reg  dec_valid = 1'b0; reg [15:0] dec_month = 0; reg [7:0] dec_mask = 0;
    wire dec_ready, dec_rsp_vld; wire [3:0] dec_rsp;
    reg  cls_valid = 1'b0; reg [15:0] cls_month = 0;
    wire cls_ready, cls_rsp_vld; wire [3:0] cls_rsp;
    reg  q_valid = 1'b0; reg [31:0] q_token = 0; reg [15:0] q_month = 0;
    wire q_ready, q_rsp_vld; wire [QRW-1:0] q_resp;
    reg  mnt_valid = 1'b0; reg [15:0] mnt_month = 0; reg [1:0] mnt_op = 0;
    wire mnt_ready, mnt_rsp_vld; wire [3:0] mnt_rsp;
    reg  res_rd = 1'b0;
    wire [EVW-1:0] res_data; wire res_vld, res_full; wire [6:0] res_count;
    wire [2:0] stat_slots_used; wire [5:0] stat_details; wire [2:0] stat_corr_slots;
    wire [15:0] stat_dup, stat_defer; wire stat_ovf; wire [4:0] port_pending;
    wire win_tick;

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
        $dumpfile(DUMP);
        $dumpvars(0, tb_trace_replay);
    end
    initial begin
        #5_000_000;
        $display("REPLAY WATCHDOG TIMEOUT");
        $finish_and_return(99);
    end

    integer errors = 0; integer checks = 0;
    task check;
        input cond; input [1023:0] tag;
        begin
            checks = checks + 1;
            if (cond !== 1'b1) begin
                errors = errors + 1;
                $display("  [REPLAY FAIL #%0d] %0s @%0t", checks, tag, $time);
            end else begin
                $display("  [replay ok #%0d] %0s", checks, tag);
            end
        end
    endtask

    // ---- host result reader with the type-7 48-beat stop ----
    reg host_pause = 1'b0;
    integer pause_cnt;
    always @(posedge clk) if (host_pause) pause_cnt = pause_cnt + 1;

    reg [EVW-1:0] cap [0:127];
    integer cap_n;
    initial begin : host_reader
        res_rd = 1'b0; cap_n = 0; pause_cnt = 0;
        forever begin
            @(negedge clk);
            if (!host_pause && res_vld) begin
                cap[cap_n] = res_data;
                cap_n = cap_n + 1;
                res_rd = 1'b1;
                @(posedge clk);
                @(negedge clk);
                res_rd = 1'b0;
            end
        end
    end

    // ---- drivers (compact copies) ----
    task automatic pack_p;
        input integer ch; input [1:0] kind; input [31:0] tok;
        input [15:0] mon; input [7:0] src; input [15:0] bat;
        input [23:0] amt; input [7:0] seq;
        integer b;
        begin
            b = ch*PW;
            p_data[b+110 +:2]=kind; p_data[b+78 +:32]=tok;
            p_data[b+62 +:16]=mon;  p_data[b+54 +:8]=src;
            p_data[b+38 +:16]=bat;  p_data[b+14 +:24]=amt;
            p_data[b+6  +:8]=seq;
        end
    endtask
    task automatic send_p;
        input integer ch; input [1:0] kind; input [31:0] tok;
        input [15:0] mon; input [7:0] src; input [15:0] bat;
        input [23:0] amt; input [7:0] seq;
        output [3:0] rsp;
        begin
            pack_p(ch,kind,tok,mon,src,bat,amt,seq);
            @(negedge pclk[ch]); p_valid[ch]=1'b1;
            @(posedge pclk[ch]); @(negedge pclk[ch]); p_valid[ch]=1'b0;
            wait (p_done[ch] === 1'b1);
            rsp = p_rsp[ch*4 +: 4];
            @(negedge pclk[ch]);
        end
    endtask
    task automatic send_r;
        input [7:0] src; input [15:0] bat; input [23:0] amt;
        input refund; input [7:0] seq; output [3:0] rsp;
        begin
            rcv_data[49+:8]=seq; rcv_data[48]=refund;
            rcv_data[40+:8]=src;  rcv_data[24+:16]=bat; rcv_data[0+:24]=amt;
            @(negedge rcv_clk); rcv_valid=1'b1;
            @(posedge rcv_clk); @(negedge rcv_clk); rcv_valid=1'b0;
            wait (rcv_done === 1'b1);
            rsp = rcv_rsp;
            @(negedge rcv_clk);
        end
    endtask
    task automatic send_dec;
        input [15:0] m; input [7:0] mask; output [3:0] sr;
        begin
            @(negedge clk); dec_month=m; dec_mask=mask; dec_valid=1'b1;
            wait (dec_ready===1'b1); @(posedge clk); @(negedge clk); dec_valid=1'b0;
            wait (dec_rsp_vld===1'b1); sr=dec_rsp; @(negedge clk);
        end
    endtask
    task automatic send_close;
        input [15:0] m; output [3:0] sr;
        begin
            @(negedge clk); cls_month=m; cls_valid=1'b1;
            wait (cls_ready===1'b1); @(posedge clk); @(negedge clk); cls_valid=1'b0;
            wait (cls_rsp_vld===1'b1); sr=cls_rsp; @(negedge clk);
        end
    endtask
    task automatic query_out;
        input [31:0] tok; input [15:0] m; output [QRW-1:0] q;
        begin
            @(negedge clk); q_token=tok; q_month=m; q_valid=1'b1;
            wait (q_ready===1'b1); @(posedge clk); @(negedge clk); q_valid=1'b0;
            wait (q_rsp_vld===1'b1); q=q_resp; @(negedge clk);
        end
    endtask

    localparam [31:0] TOK = 32'h51D0_0001;

    // Decode helpers for the final assertions.
    function [0:0] qf_of; input [QRW-1:0] q; qf_of = q[Q_FOUND]; endfunction
    function [2:0] qs_of; input [QRW-1:0] q; qs_of = q[Q_STATUS_L +: 3]; endfunction
    function [0:0] qc_of; input [QRW-1:0] q; qc_of = q[Q_CLOSED]; endfunction
    function [0:0] qd_of; input [QRW-1:0] q; qd_of = q[Q_DECIDED]; endfunction
    function [3:0] qcc_of; input [QRW-1:0] q; qcc_of = q[Q_CCNT_L +: 4]; endfunction
    function [7:0] qcm_of; input [QRW-1:0] q; qcm_of = q[Q_CMASK_L +: 8]; endfunction
    function [2:0] qdc_of; input [QRW-1:0] q; qdc_of = q[Q_DCNT_L +: 3]; endfunction
    function [23:0] qsv_of; input [QRW-1:0] q; input integer off;
        qsv_of = q[off +: 24]; endfunction
    function [7:0] qdsrc; input [QRW-1:0] q; input integer k;
        qdsrc = q[Q_DBASE + k*104 + D_SRC_L +: 8]; endfunction
    function [15:0] qdbat; input [QRW-1:0] q; input integer k;
        qdbat = q[Q_DBASE + k*104 + D_BAT_L +: 16]; endfunction
    function [23:0] qdapr; input [QRW-1:0] q; input integer k;
        qdapr = q[Q_DBASE + k*104 + D_APR_L +: 24]; endfunction
    function [23:0] qdarv; input [QRW-1:0] q; input integer k;
        qdarv = q[Q_DBASE + k*104 + D_ARV_L +: 24]; endfunction
    function [23:0] qdref; input [QRW-1:0] q; input integer k;
        qdref = q[Q_DBASE + k*104 + D_REF_L +: 24]; endfunction
    function qdattr; input [QRW-1:0] q; input integer k;
        qdattr = q[Q_DBASE + k*104 + D_ATTR]; endfunction

    integer rec_count;
    integer idx;
    integer prof;
    reg [7:0]  typ;
    reg [15:0] A, B;
    reg [3:0]  rsp;
    reg [QRW-1:0] q;
    integer k;

    task automatic dispatch;
        input integer didx;
        input [63:0] w;
        integer ch;
        begin
            typ = w[47:40]; A = w[39:24]; B = w[23:8];
            case (typ)
            8'd1: begin // platform arrival; full tuple augmented per profile
                if (prof == 2) begin
                    // timing M15 profile: single src1 batch52 / 10000
                    send_p(0, PK_SUBMIT, TOK, A, B[7:0], 16'd52, 24'd10000, 8'd1, rsp);
                end else if (didx == 0) begin
                    // conflict M8 profile: src1 batch41 / 10000
                    send_p(0, PK_SUBMIT, TOK, A, B[7:0], 16'd41, 24'd10000, 8'd1, rsp);
                end else begin
                    // conflict M8 profile: src2 batch42 / 20000
                    send_p(1, PK_SUBMIT, TOK, A, B[7:0], 16'd42, 24'd20000, 8'd1, rsp);
                end
                if (rsp !== RSP_OK)
                    $display("  [replay] arrival rsp=%0d at idx=%0d", rsp, didx);
            end
            8'd2: send_dec(A, B[7:0], rsp);
            8'd3: begin // fund receipt: A=batch, B=0 success / B=1 return
                if (prof == 2) begin
                    // timing M15: idx2 success 8000 seq1; idx6 return 3000 seq2
                    if (didx == 2)
                        send_r(8'd1, A, 24'd8000, 1'b0, 8'd1, rsp);
                    else
                        send_r(8'd1, A, 24'd3000, 1'b1, 8'd2, rsp);
                end else begin
                    // conflict M8: batch41 success 10000
                    send_r(8'd1, A, 24'd10000, 1'b0, 8'd1, rsp);
                end
            end
            8'd4: send_close(A, rsp);
            8'd5: query_out(TOK, A, q);
            8'd6: begin // platform correction A=month B=source
                ch = B[7:0] - 8'd1;
                if (ch < 0) ch = 0;
                send_p(ch, PK_CORR, TOK, A, B[7:0], 16'd0, 24'd0, 8'd1, rsp);
            end
            8'd7: begin // host stop/resume: B = stop beats
                host_pause = 1'b1;
                repeat (B[15:0]) @(posedge clk);
                host_pause = 1'b0;
            end
            default: $display("  [replay] unknown type %0d idx=%0d", typ, didx);
            endcase
        end
    endtask

    // ---- replay loop, identical decode cadence to fixture/trace_tb.v ----
    initial begin : replay_main
        wait (rst_n === 1'b1 && p_rst_n === 4'hF && rcv_rst_n === 1'b1);
        repeat (6) @(posedge clk);

        // Auto-detect the shipped trace profile from its event vocabulary:
        // the timing M15 batch contains a type-7 host stop record.
        prof = PROFILE;
        if (prof == 0) begin
            prof = 1; // default: conflict M8 profile
            for (idx = 0; idx < 32; idx = idx + 1) begin
                addr = idx[4:0];
                #1;
                if (word[47:40] == 8'd7) prof = 2;
            end
        end

        $display("==== trace replay FILE=%s PROFILE=%0d ====", FILE, prof);
        rec_count = 0;
        for (idx = 0; idx < 32; idx = idx + 1) begin
            addr = idx[4:0];
            #1;
            if (word[47:40] != 8'd0) begin
                repeat (word[63:56]) @(posedge clk);
                dispatch(idx, word);
                rec_count = rec_count + 1;
                $display("  replay idx=%0d type=%0d A=%0d B=%0d done @%0t",
                         idx, word[47:40], word[39:24], word[23:8], $time);
            end
        end

        // Let the background host reader drain the result queue.
        repeat (400) @(posedge clk);
        k = 0;
        while (res_vld === 1'b1 && k < 100) begin
            repeat (20) @(posedge clk);
            k = k + 1;
        end
        repeat (50) @(posedge clk);

        if (prof == 2) begin : timing_checks
            check(rec_count === 8, "timing M15: 8 synthetic records replayed");
            check(pause_cnt >= 48, "normal: type7 host stop lasted 48 beats");
            query_out(TOK, 16'd15, q);
            check(qf_of(q)===1'b1 && qc_of(q)===1'b1 && qd_of(q)===1'b1,
                  "normal M15: found, decided and closed");
            check(qs_of(q)===ST_PAID, "normal M15: rider status paid");
            check(qdc_of(q)===3'd1, "normal M15: one platform detail");
            check(qdsrc(q,0)===8'd1 && qdbat(q,0)===16'd52,
                  "normal M15: detail src1 batch52");
            check(qdapr(q,0)===24'd10000, "normal M15: approved 10000");
            check(qdarv(q,0)===24'd8000,
                  "normal M15: live arrived 8000 (pre-close receipt)");
            check(qdref(q,0)===24'd3000,
                  "normal M15: live refund 3000 (post-close return)");
            check(qsv_of(q,Q_SAPR_L)===24'd10000 &&
                  qsv_of(q,Q_SARV_L)===24'd8000 &&
                  qsv_of(q,Q_SREF_L)===24'd0,
                  "normal M15: frozen slip apr10000 arv8000 ref0 (later refund not rewritten)");
            check(qsv_of(q,Q_TREF_L)===24'd3000,
                  "normal M15: live attributed refund 3000");
            check(qcc_of(q)===4'd2 && qcm_of(q)===8'h03,
                  "normal M15: correction index count2 mask{src1,src2} pending");
            check(cap_n === 6, "normal: host captured exactly 6 result events");
            check(stat_dup===16'd0 && stat_ovf===1'b0,
                  "normal: no duplicates, no FIFO overflow");
            // Key events survived the 48-beat host stop.
            begin : n_ev
                integer si; integer found_slip, found_corr, found_ref;
                found_slip=0; found_corr=0; found_ref=0;
                for (si=0; si<cap_n; si=si+1) begin
                    if (cap[si][127:124]==EV_SLIP && cap[si][119:104]==16'd15)
                        found_slip = found_slip + 1;
                    if (cap[si][127:124]==EV_CORR && cap[si][71:64]==8'd2)
                        found_corr = found_corr + 1;
                    if (cap[si][127:124]==EV_REFUND && cap[si][47:24]==24'd3000)
                        found_ref = found_ref + 1;
                end
                check(found_slip===1, "normal: slip event for M15 retained after stop");
                check(found_corr===1, "normal: src2 correction event retained");
                check(found_ref===1, "normal: post-close refund event retained");
            end
        end else begin : conflict_checks
            check(rec_count === 6, "conflict M8: 6 synthetic records replayed");
            query_out(TOK, 16'd8, q);
            check(qf_of(q)===1'b1 && qc_of(q)===1'b1 && qd_of(q)===1'b1,
                  "boundary M8: found, decided and closed");
            check(qs_of(q)===ST_PAID, "boundary M8: status paid (partial aggregation)");
            check(qdc_of(q)===3'd2, "boundary M8: two platform details");
            check(qdsrc(q,0)===8'd1 && qdbat(q,0)===16'd41 &&
                  qdapr(q,0)===24'd10000 && qdarv(q,0)===24'd10000 &&
                  qdattr(q,0)===1'b1,
                  "boundary M8: src1 batch41 fully arrived and attributed");
            check(qdsrc(q,1)===8'd2 && qdbat(q,1)===16'd42 &&
                  qdapr(q,1)===24'd20000 && qdarv(q,1)===24'd0 &&
                  qdattr(q,1)===1'b1,
                  "boundary M8: src2 batch42 attributed, awaiting confirmation");
            check(qsv_of(q,Q_SAPR_L)===24'd30000 &&
                  qsv_of(q,Q_SARV_L)===24'd10000,
                  "boundary M8: slip frozen apr30000 arv10000 (separate confirmations)");
            check(qcc_of(q)===4'd0 && qcm_of(q)===8'h00,
                  "boundary M8: no correction index entries");
            check(cap_n === 5, "boundary: host captured exactly 5 result events");
            check(stat_dup===16'd0 && stat_ovf===1'b0,
                  "boundary: no duplicates, no FIFO overflow");
        end

        $display("REPLAY_RESULT file=%s profile=%0d records=%0d events=%0d checks=%0d errors=%0d",
                 FILE, prof, rec_count, cap_n, checks, errors);
        if (errors === 0) begin
            $display("REPLAY_PASS profile=%0d file=%s", prof, FILE);
            $finish_and_return(0);
        end else begin
            $display("REPLAY_FAIL profile=%0d errors=%0d", prof, errors);
            $finish_and_return(1);
        end
    end
endmodule
