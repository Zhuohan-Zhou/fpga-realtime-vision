// qr_verify_group.v -- post-frame finder verification + quad grouping FSM.
//
// Mirrors qr_lib.full_detect's post-frame stages:
//   1. capture up to 8 candidates emitted by qr_finder_track
//   2. merge duplicates (centers closer than max(w)/2 in both axes)
//   3. vertical 1:1:3:1:1 verification per candidate (averaged outer rings,
//      [2x,8x] band), refining the center y from the run pattern itself
//   4. group every triple into a right-isosceles quad, complete the 4th
//      corner, in-frame check, BR quiet-zone check
//   5. dedupe quads sharing finders, cap at MAX_QUADS
//   6. timing-pattern orientation check: flip TR/BL if transposed
//
// Linear FSM, no multi-cycle tasks; reads the completed frame through a
// 1-bit random-access port (1-cycle latency). Total work is a few thousand
// cycles per frame at 9 MHz.
//
// Output: up to MAX_QUADS quads, one per cycle when quad_valid pulses.

module qr_verify_group #(
    parameter H_PIX = 480,
    parameter V_PIX = 272,
    parameter AW    = 17,
    parameter MAX_CANDS = 8,
    parameter MAX_QUADS = 4
)(
    input             clk,
    input             rst_n,

    input             cand_valid,
    input      [9:0]  cand_x,
    input      [9:0]  cand_y,
    input      [9:0]  cand_w,

    input             verify_start,

    output reg  [AW-1:0] raddr,
    input              rdata,

    output reg         quad_valid,
    output reg  signed [11:0] quad_tlx, quad_tly, quad_trx, quad_try,
                             quad_blx, quad_bly, quad_w,
    output reg         busy
);

    // ------------------------------------------------------------------
    // storage
    // ------------------------------------------------------------------
    reg  signed [11:0] qx  [0:MAX_CANDS-1];
    reg  signed [11:0] qy  [0:MAX_CANDS-1];
    reg         [9:0]  qw  [0:MAX_CANDS-1];
    reg  signed [11:0] mx  [0:MAX_CANDS-1];
    reg  signed [11:0] my  [0:MAX_CANDS-1];
    reg         [9:0]  mw  [0:MAX_CANDS-1];
    reg  signed [11:0] vx  [0:MAX_CANDS-1];
    reg  signed [11:0] vy  [0:MAX_CANDS-1];
    reg         [9:0]  vw  [0:MAX_CANDS-1];

    reg  signed [11:0] ptlx [0:15], ptly [0:15];
    reg  signed [11:0] ptrx [0:15], ptry [0:15];
    reg  signed [11:0] pblx [0:15], pbly [0:15];
    reg         [9:0]  pqw  [0:15];
    reg  signed [11:0] stlx [0:MAX_QUADS-1], stly [0:MAX_QUADS-1];
    reg  signed [11:0] strx [0:MAX_QUADS-1], stry [0:MAX_QUADS-1];
    reg  signed [11:0] sblx [0:MAX_QUADS-1], sbly [0:MAX_QUADS-1];
    reg         [9:0]  sqw  [0:MAX_QUADS-1];

    reg  [3:0] n_capt, n_m, n_v, n_qc, n_sel;
    reg  [4:0] capt_idle;
    reg        vp_seen;     // frame pulse seen while capturing

    // ------------------------------------------------------------------
    // FSM
    // ------------------------------------------------------------------
    localparam S_CAPT    = 5'd0;
    localparam S_MERGE   = 5'd1;
    localparam S_VV_INIT = 5'd2;
    localparam S_VV_RUN  = 5'd3;
    localparam S_GROUP   = 5'd4;
    localparam S_GROUP2  = 5'd5;
    localparam S_BR_INIT = 5'd6;
    localparam S_BR_RD   = 5'd7;
    localparam S_BR_EVAL = 5'd8;
    localparam S_OR_INIT = 5'd9;
    localparam S_OR_RD   = 5'd10;
    localparam S_OR_EVAL = 5'd11;
    localparam S_SEL     = 5'd12;
    localparam S_EMIT    = 5'd13;

    reg [4:0] state;
    reg [3:0] k, j, mi, mj, ti, tj, tk;
    reg [2:0] sel_i;
    reg [3:0] step;
    reg       last_triple;

    // ---- vertical verify ----
    reg  signed [12:0] vv_y0, vv_y1, vv_y, vv_cum;
    reg         [10:0] vv_run_len;
    reg               vv_run_color;
    reg         [4:0]  vv_hc;
    reg         [10:0] vv_hl [0:4];
    reg               vv_found;
    reg  signed [12:0] vv_center;

    // ---- group ----
    reg  signed [23:0] gd01, gd02, gd12, ga2, gb2, gc2;

    // ---- BR quiet ----
    reg  signed [12:0] br_x, br_y;
    reg         [2:0]  br_white, br_total;
    reg         [3:0]  br_samp;
    reg         [7:0]  br_k;
    reg               br_axis;
    reg  signed [15:0] br_ux, br_uy;
    reg  signed [15:0] br_vx, br_vy;    // y-components (uy_y, ux_y)
    wire signed [12:0] br_x_c = (br_axis == 1'b0)
        ? (ptrx[k] + pblx[k] - ptlx[k]) + ((br_ux * br_k) >> 8)
        : (ptrx[k] + pblx[k] - ptlx[k]) + ((br_uy * br_k) >> 8);
    wire signed [12:0] br_y_c = (br_axis == 1'b0)
        ? (ptry[k] + pbly[k] - ptly[k]) + ((br_vy * br_k) >> 8)
        : (ptry[k] + pbly[k] - ptly[k]) + ((br_vx * br_k) >> 8);

    // ---- orientation ----
    reg  signed [12:0] or_x, or_y;
    reg         [3:0]  or_samp, or_eqh, or_eqv;
    reg         [1:0]  or_axis;
    reg               or_prev;
    reg  signed [15:0] or_ux, or_uy;
    reg  signed [15:0] or_vx, or_vy;    // y-components
    wire signed [12:0] or_x_c = (or_axis == 2'd0)
        ? ptlx[k] + (((or_uy * 3) + (or_ux * or_samp)) >> 8)
        : ptlx[k] + (((or_ux * 3) + (or_uy * or_samp)) >> 8);
    wire signed [12:0] or_y_c = (or_axis == 2'd0)
        ? ptly[k] + (((or_vx * 3) + (or_vy * or_samp)) >> 8)
        : ptly[k] + (((or_vy * 3) + (or_vx * or_samp)) >> 8);

    // ------------------------------------------------------------------
    // combinational helpers
    // ------------------------------------------------------------------
    function signed [11:0] abs12;
        input signed [11:0] a;
        begin
            abs12 = (a < 0) ? -a : a;
        end
    endfunction

    function signed [12:0] abs13;
        input signed [12:0] a;
        begin
            abs13 = (a < 0) ? -a : a;
        end
    endfunction

    function signed [12:0] absd13;
        input signed [12:0] a;
        input signed [12:0] b;
        begin
            absd13 = (a > b) ? (a - b) : (b - a);
        end
    endfunction

    function signed [23:0] absd24;
        input signed [23:0] a;
        input signed [23:0] b;
        begin
            absd24 = (a > b) ? (a - b) : (b - a);
        end
    endfunction

    function [9:0] maxw;
        input [9:0] a;
        input [9:0] b;
        begin
            maxw = (a > b) ? a : b;
        end
    endfunction

    function [9:0] minw;
        input [9:0] a;
        input [9:0] b;
        begin
            minw = (a < b) ? a : b;
        end
    endfunction

    function [AW-1:0] addr;
        input signed [11:0] x;
        input signed [12:0] y;
        begin
            addr = (y[11:0] * H_PIX) + x[11:0];
        end
    endfunction

    function in_frame;
        input signed [12:0] x;
        input signed [12:0] y;
        begin
            in_frame = (x >= 0) && (x < H_PIX) && (y >= 0) && (y < V_PIX);
        end
    endfunction

    function signed [23:0] sq;
        input signed [11:0] ax;
        input signed [11:0] ay;
        input signed [11:0] bx;
        input signed [11:0] by;
        reg signed [23:0] dx, dy;
        begin
            dx = ax - bx;
            dy = ay - by;
            sq = dx * dx + dy * dy;
        end
    endfunction

    function [10:0] absv11;
        input [10:0] a;
        input [10:0] b;
        begin
            absv11 = (a > b) ? (a - b) : (b - a);
        end
    endfunction

    // ratio_ok_avg on the next-state vertical window
    function vv_ratio_ok;
        input dummy;
        reg [10:0] r4, r3, r2, r1, r0, a;
        begin
            r4 = vv_hl[1];
            r3 = vv_hl[2];
            r2 = vv_hl[3];
            r1 = vv_hl[4];
            r0 = vv_run_len;
            a  = (r4 + r0 + 1) >> 1;
            vv_ratio_ok = (r2 >= (a << 1)) && (r2 <= (a << 3)) &&
                          (absv11(r4, r0) <= (a << 1)) &&
                          (absv11(r3, a) <= a) && (absv11(r1, a) <= a);
        end
    endfunction

    // ------------------------------------------------------------------
    // main FSM
    // ------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_CAPT;
            quad_valid <= 1'b0;
            busy       <= 1'b0;
            n_capt     <= 4'd0;
            n_m        <= 4'd0;
            n_v        <= 4'd0;
            n_qc       <= 4'd0;
            n_sel      <= 4'd0;
            capt_idle  <= 5'd0;
            vp_seen    <= 1'b0;
            k          <= 4'd0;
            j          <= 4'd0;
            mi         <= 4'd0;
            mj         <= 4'd0;
            ti         <= 4'd0;
            tj         <= 4'd1;
            tk         <= 4'd2;
            sel_i      <= 3'd0;
            step       <= 4'd0;
            raddr      <= {AW{1'b0}};
            vv_found   <= 1'b0;
            quad_tlx   <= 12'sd0;
            quad_tly   <= 12'sd0;
            quad_trx   <= 12'sd0;
            quad_try   <= 12'sd0;
            quad_blx   <= 12'sd0;
            quad_bly   <= 12'sd0;
            quad_w     <= 12'sd0;
        end
        else begin
            quad_valid <= 1'b0;
            busy       <= (state != S_CAPT);

            case (state)
                S_CAPT: begin
                    if (verify_start) begin
                        vp_seen   <= 1'b1;
                        capt_idle <= 5'd0;
                    end
                    if (cand_valid && n_capt < MAX_CANDS) begin
                        qx[n_capt] <= cand_x;
                        qy[n_capt] <= cand_y;
                        qw[n_capt] <= cand_w;
                        n_capt     <= n_capt + 1'b1;
                        capt_idle  <= 5'd0;
                    end
                    else begin
                        capt_idle <= capt_idle + 1'b1;
                    end
                    if (vp_seen && capt_idle >= 5'd12) begin
                        state  <= S_MERGE;
                        vp_seen <= 1'b0;
                        mi     <= 4'd0;
                        mj     <= 4'd0;
                        n_m    <= 4'd0;
                    end
                end

                // ---- merge duplicates (linear fold) ----
                S_MERGE: begin
                    if (mi < n_capt) begin
                        if (mj < n_m) begin
                            if (abs12(mx[mj] - qx[mi]) <= maxw(mw[mj], qw[mi]) / 2 &&
                                abs12(my[mj] - qy[mi]) <= maxw(mw[mj], qw[mi]) / 2) begin
                                mx[mj] <= (mx[mj] + qx[mi]) >> 1;
                                my[mj] <= (my[mj] + qy[mi]) >> 1;
                                mw[mj] <= (mw[mj] + qw[mi]) >> 1;
                                mi     <= mi + 1'b1;
                                mj     <= 4'd0;
                            end
                            else begin
                                mj <= mj + 1'b1;
                            end
                        end
                        else begin
                            mx[n_m] <= qx[mi];
                            my[n_m] <= qy[mi];
                            mw[n_m] <= qw[mi];
                            n_m     <= n_m + 1'b1;
                            mi      <= mi + 1'b1;
                            mj      <= 4'd0;
                        end
                    end
                    else begin
                        state <= S_VV_INIT;
                        k     <= 4'd0;
                        n_v   <= 4'd0;
                    end
                end

                // ---- vertical verify: init column scan ----
                S_VV_INIT: begin
                    if (k < n_m) begin
                        vv_y0       <= clamp_y(my[k] - {mw[k], 1'b0});
                        vv_y1       <= my[k] + {mw[k], 1'b0};
                        vv_y        <= clamp_y(my[k] - {mw[k], 1'b0});
                        vv_cum      <= 13'sd0;
                        vv_found    <= 1'b0;
                        vv_hc       <= 5'd0;
                        vv_hl[0]    <= 11'd0;
                        vv_hl[1]    <= 11'd0;
                        vv_hl[2]    <= 11'd0;
                        vv_hl[3]    <= 11'd0;
                        vv_hl[4]    <= 11'd0;
                        vv_run_len  <= 11'd0;
                        vv_run_color<= 1'b0;
                        raddr       <= addr(mx[k],
                                            clamp_y(my[k] - {mw[k], 1'b0}));
                        state       <= S_VV_RUN;
                    end
                    else begin
                        state <= S_GROUP;
                        ti    <= 4'd0;
                        tj    <= 4'd1;
                        tk    <= 4'd2;
                        n_qc  <= 4'd0;
                        step  <= 4'd0;
                    end
                end

                S_VV_RUN: begin
                    // rdata = pixel at (mx[k], vv_y) issued last cycle
                    if (in_frame(mx[k], vv_y)) begin
                        if (vv_run_len == 11'd0) begin
                            vv_run_color <= rdata;
                            vv_run_len   <= 11'd1;
                        end
                        else if (rdata == vv_run_color) begin
                            vv_run_len <= vv_run_len + 1'b1;
                        end
                        else begin
                            // push run into history, check window
                            vv_hl[0] <= vv_hl[1];
                            vv_hl[1] <= vv_hl[2];
                            vv_hl[2] <= vv_hl[3];
                            vv_hl[3] <= vv_hl[4];
                            vv_hl[4] <= vv_run_len;
                            vv_hc    <= {vv_run_color, vv_hc[4:1]};
                            vv_run_color <= rdata;
                            vv_run_len   <= 11'd1;
                            // window check on next-state history:
                            // window (oldest->newest) = {hl[1],hl[2],hl[3],
                            // hl[4],run_len}; colors = {run_color,hc[4:1]}
                            // must be 10101 (dark-light-dark-light-dark)
                            if ({vv_run_color, vv_hc[4:1]} == 5'b10101) begin
                                // r4=hl[1], r3=hl[2], r2=hl[3], r1=hl[4],
                                // r0=run_len; a = avg of the two outer rings
                                // (vertical crossings of a skewed finder
                                // compress one outer ring)
                                // ratio_ok_avg: [2x,8x] band, outers within
                                // 2a, rings within a of the average
                                if (vv_ratio_ok(1'b0) && !vv_found) begin
                                    vv_found  <= 1'b1;
                                    vv_center <= vv_y0 + vv_cum + vv_hl[0]
                                               + vv_hl[1] + vv_hl[2]
                                               + (vv_hl[3] >> 1);
                                end
                            end
                            vv_cum <= vv_cum + vv_hl[0];
                        end
                    end
                    else begin
                        // out of frame: treat as a run boundary? skip; keep
                        // scanning. Mirror Python which clamps y0/y1.
                    end

                    if (vv_y >= vv_y1) begin
                        // column done; keep candidate if a window matched
                        // near cy (tolerance w/4+1)
                        if (vv_found &&
                            abs13(vv_center - my[k]) <= ({mw[k], 1'b0} >> 2) + 13'sd1) begin
                            vx[n_v] <= mx[k];
                            vy[n_v] <= vv_center[11:0];
                            vw[n_v] <= mw[k];
                            n_v     <= n_v + 1'b1;
                        end
                        k     <= k + 1'b1;
                        state <= S_VV_INIT;
                    end
                    else begin
                        vv_y  <= vv_y + 13'sd1;
                        raddr <= addr(mx[k], clamp_y(vv_y + 13'sd1));
                    end
                end

                // ---- group triples ----
                S_GROUP: begin
                    if (n_v >= 3 && ti <= n_v - 3) begin
                        case (step)
                            4'd0: begin
                                gd01 <= sq(vx[ti], vy[ti], vx[tj], vy[tj]);
                                step <= 4'd1;
                            end
                            4'd1: begin
                                gd02 <= sq(vx[ti], vy[ti], vx[tk], vy[tk]);
                                step <= 4'd2;
                            end
                            4'd2: begin
                                gd12 <= sq(vx[tj], vy[tj], vx[tk], vy[tk]);
                                step <= 4'd3;
                            end
                            4'd3: begin
                                // sort
                                if (gd01 <= gd02 && gd01 <= gd12) begin
                                    ga2 <= gd01;
                                    if (gd02 <= gd12) begin
                                        gb2 <= gd02;
                                        gc2 <= gd12;
                                        set_short(1, 1, 0);
                                    end
                                    else begin
                                        gb2 <= gd12;
                                        gc2 <= gd02;
                                        set_short(1, 0, 1);
                                    end
                                end
                                else if (gd02 <= gd01 && gd02 <= gd12) begin
                                    ga2 <= gd02;
                                    if (gd01 <= gd12) begin
                                        gb2 <= gd01;
                                        gc2 <= gd12;
                                        set_short(1, 1, 0);
                                    end
                                    else begin
                                        gb2 <= gd12;
                                        gc2 <= gd01;
                                        set_short(0, 1, 1);
                                    end
                                end
                                else begin
                                    ga2 <= gd12;
                                    if (gd01 <= gd02) begin
                                        gb2 <= gd01;
                                        gc2 <= gd02;
                                        set_short(1, 0, 1);
                                    end
                                    else begin
                                        gb2 <= gd02;
                                        gc2 <= gd01;
                                        set_short(0, 1, 1);
                                    end
                                end
                                step <= 4'd4;
                            end
                            4'd4: begin
                                if (absd24(ga2, gb2) <= (ga2 >> 2) &&
                                    absd24(gc2, (ga2 << 1)) <= (ga2 >> 1) &&
                                    size_ok(1'b0)) begin
                                    state <= S_GROUP2;
                                    step  <= 4'd0;
                                end
                                else begin
                                    next_triple();
                                    if (last_triple)
                                        state <= S_BR_INIT;
                                    else
                                        step <= 4'd0;
                                end
                            end
                            default: begin
                                step <= 4'd0;
                            end
                        endcase
                    end
                    else begin
                        state <= S_BR_INIT;
                        k     <= 4'd0;
                    end
                end

                // ---- compute quad corners + BR quiet check ----
                S_GROUP2: begin
                    // uses short-side selection from set_short
                    // TL = common vertex; TR/BL = the other two endpoints
                    // of the two short sides; BR = TR + BL - TL
                    if (n_qc < 16) begin
                        ptlx[n_qc] <= tl_xv;
                        ptly[n_qc] <= tl_yv;
                        ptrx[n_qc] <= tr_xv;
                        ptry[n_qc] <= tr_yv;
                        pblx[n_qc] <= bl_xv;
                        pbly[n_qc] <= bl_yv;
                        pqw[n_qc]  <= maxw(maxw(vw[ti], vw[tj]), vw[tk]);
                        n_qc       <= n_qc + 1'b1;
                    end
                    next_triple();
                    if (last_triple)
                        state <= S_BR_INIT;
                    else begin
                        state <= S_GROUP;
                        step  <= 4'd0;
                    end
                end

                // ---- BR quiet-zone check ----
                S_BR_INIT: begin
                    if (k < n_qc) begin
                        // px/module vectors (leg/14, 8.8 fixed): ux=(TR-TL)/14
                        // along x and y; uy=(BL-TL)/14 along x and y
                        br_ux    <= ((ptrx[k] - ptlx[k]) * 4681) >> 8;  // ux.x
                        br_vy    <= ((ptry[k] - ptly[k]) * 4681) >> 8;  // ux.y
                        br_uy    <= ((pblx[k] - ptlx[k]) * 4681) >> 8;  // uy.x
                        br_vx    <= ((pbly[k] - ptly[k]) * 4681) >> 8;  // uy.y
                        br_samp  <= 4'd0;
                        br_white <= 3'd0;
                        br_total <= 3'd0;
                        br_k     <= 8'd5;
                        br_axis  <= 1'b0;
                        state    <= S_BR_RD;
                    end
                    else begin
                        state <= S_OR_INIT;
                        k     <= 4'd0;
                    end
                end

                S_BR_RD: begin
                    // sample BR + axis*(k) for k=5,6,7 along ux then uy
                    // BR = TR + BL - TL
                    br_x  <= br_x_c;
                    br_y  <= br_y_c;
                    raddr <= addr(clamp_x(br_x_c), clamp_y(br_y_c));
                    state <= S_BR_EVAL;
                end

                S_BR_EVAL: begin
                    br_total <= br_total + 1'b1;
                    if (!in_frame(br_x, br_y) || rdata == 1'b0)
                        br_white <= br_white + 1'b1;
                    if (br_k == 8'd7) begin
                        if (br_axis == 1'b0) begin
                            br_axis <= 1'b1;
                            br_k    <= 8'd5;
                            state   <= S_BR_RD;
                        end
                        else begin
                            if (br_white * 2 < br_total) begin
                                drop_quad(k);
                            end
                            else begin
                                k <= k + 1'b1;
                            end
                            state <= S_BR_INIT;
                        end
                    end
                    else begin
                        br_k   <= br_k + 1'b1;
                        state  <= S_BR_RD;
                    end
                end

                // ---- orientation check ----
                S_OR_INIT: begin
                    if (k < n_qc) begin
                        or_ux   <= ((ptrx[k] - ptlx[k]) * 4681) >> 8;  // ux.x
                        or_vy   <= ((ptry[k] - ptly[k]) * 4681) >> 8;  // ux.y
                        or_uy   <= ((pblx[k] - ptlx[k]) * 4681) >> 8;  // uy.x
                        or_vx   <= ((pbly[k] - ptly[k]) * 4681) >> 8;  // uy.y
                        or_samp <= 4'd5;
                        or_eqh  <= 4'd0;
                        or_eqv  <= 4'd0;
                        or_prev <= 1'b0;
                        or_axis <= 2'd0;
                        state   <= S_OR_RD;
                    end
                    else begin
                        state <= S_SEL;
                        sel_i <= 3'd0;
                        n_sel <= 3'd0;
                    end
                end

                S_OR_RD: begin
                    // hrow: base = TL + uy*3 ; sample along ux, k=5..11
                    // vcol: base = TL + ux*3 ; sample along uy
                    or_x  <= or_x_c;
                    or_y  <= or_y_c;
                    raddr <= addr(clamp_x(or_x_c), clamp_y(or_y_c));
                    state <= S_OR_EVAL;
                end

                S_OR_EVAL: begin
                    if (in_frame(or_x, or_y)) begin
                        if (or_samp > 4'd5) begin
                            if (rdata == or_prev) begin
                                if (or_axis == 2'd0)
                                    or_eqh <= or_eqh + 1'b1;
                                else
                                    or_eqv <= or_eqv + 1'b1;
                            end
                        end
                        or_prev <= rdata;
                    end
                    if (or_samp >= 4'd11) begin
                        if (or_axis == 2'd0) begin
                            or_axis <= 2'd1;
                            or_samp <= 4'd5;
                            state   <= S_OR_RD;
                        end
                        else begin
                            // transposed if vertical timing only
                            if (or_eqv == 4'd0 && or_eqh > 4'd0)
                                swap_tr_bl(k);
                            k     <= k + 1'b1;
                            state <= S_OR_INIT;
                        end
                    end
                    else begin
                        or_samp <= or_samp + 1'b1;
                        state   <= S_OR_RD;
                    end
                end

                // ---- selection: keep quads not sharing a finder ----
                S_SEL: begin
                    if (sel_i < n_qc && n_sel < MAX_QUADS) begin
                        if (!shares_finder(sel_i)) begin
                            stlx[n_sel] <= ptlx[sel_i];
                            stly[n_sel] <= ptly[sel_i];
                            strx[n_sel] <= ptrx[sel_i];
                            stry[n_sel] <= ptry[sel_i];
                            sblx[n_sel] <= pblx[sel_i];
                            sbly[n_sel] <= pbly[sel_i];
                            sqw[n_sel]  <= pqw[sel_i];
                            n_sel       <= n_sel + 1'b1;
                        end
                        sel_i <= sel_i + 1'b1;
                    end
                    else begin
                        state <= S_EMIT;
                        k     <= 4'd0;
                    end
                end

                S_EMIT: begin
                    if (k < n_sel) begin
                        quad_valid <= 1'b1;
                        quad_tlx   <= stlx[k];
                        quad_tly   <= stly[k];
                        quad_trx   <= strx[k];
                        quad_try   <= stry[k];
                        quad_blx   <= sblx[k];
                        quad_bly   <= sbly[k];
                        quad_w     <= sqw[k];
                        k          <= k + 1'b1;
                    end
                    else begin
                        state  <= S_CAPT;
                        n_capt <= 4'd0;
                    end
                end
            endcase
        end
    end

    // ------------------------------------------------------------------
    // support logic
    // ------------------------------------------------------------------

    function signed [12:0] clamp_x;
        input signed [12:0] x;
        begin
            clamp_x = (x < 0) ? 13'sd0 : ((x >= H_PIX) ? (H_PIX - 1) : x);
        end
    endfunction

    function signed [12:0] clamp_y;
        input signed [12:0] y;
        begin
            clamp_y = (y < 0) ? 13'sd0 : ((y >= V_PIX) ? (V_PIX - 1) : y);
        end
    endfunction

    // ---- short-side endpoint indices (for the current triple) ----
    reg [5:0] sa, sb;       // the two short sides as packed endpoint pairs
    reg signed [11:0] tl_xv, tl_yv, tr_xv, tr_yv, bl_xv, bl_yv;

    // set which side pairs are the short sides (a2/b2)
    task set_short;
        input short01;      // gd01 is short
        input short02;      // gd02 is short
        input short12;      // gd12 is short
        begin
            sa = 0;
            sb = 0;
            if (short01) begin
                sa = {ti, tj};
                if (short02) sb = {ti, tk};
                else          sb = {tj, tk};
            end
            else if (short02) begin
                sa = {ti, tk};
                sb = {tj, tk};
            end
        end
    endtask

    // compute TL/TR/BL for the current triple from the short sides
    always @(*) begin
        // default
        tl_xv = vx[ti]; tl_yv = vy[ti];
        tr_xv = vx[tj]; tr_yv = vy[tj];
        bl_xv = vx[tk]; bl_yv = vy[tk];
        // The short sides share one endpoint (the right-angle vertex).
        // sa = {i1,i2}, sb = {j1,j2} as packed endpoint indices.
        if (sa == {ti,tj} && sb == {ti,tk}) begin
            tl_xv = vx[ti]; tl_yv = vy[ti];
            tr_xv = vx[tj]; tr_yv = vy[tj];
            bl_xv = vx[tk]; bl_yv = vy[tk];
        end
        else if (sa == {ti,tj} && sb == {tj,tk}) begin
            tl_xv = vx[tj]; tl_yv = vy[tj];
            tr_xv = vx[ti]; tr_yv = vy[ti];
            bl_xv = vx[tk]; bl_yv = vy[tk];
        end
        else if (sa == {ti,tk} && sb == {tj,tk}) begin
            tl_xv = vx[tk]; tl_yv = vy[tk];
            tr_xv = vx[ti]; tr_yv = vy[ti];
            bl_xv = vx[tj]; bl_yv = vy[tj];
        end
    end

    function size_ok;
        input dummy;
        begin
            size_ok = (maxw(maxw(vw[ti], vw[tj]), vw[tk]) <=
                       (minw(minw(vw[ti], vw[tj]), vw[tk]) << 1) + 1);
        end
    endfunction

    task next_triple;
        begin
            last_triple = 1'b0;
            if (tk < n_v - 1) begin
                tk <= tk + 1'b1;
            end
            else if (tj < n_v - 2) begin
                tj <= tj + 1'b1;
                tk <= tj + 2'd2;
            end
            else if (ti < n_v - 3) begin
                ti <= ti + 1'b1;
                tj <= ti + 2'd2;
                tk <= ti + 2'd3;
            end
            else
                last_triple = 1'b1;
        end
    endtask

    task drop_quad;
        input [3:0] idx;
        reg [3:0] t;
        begin
            // constant loop bound (Quartus rule); runtime guard inside
            for (t = idx; t < 16; t = t + 1) begin
                if (t < n_qc - 1) begin
                    ptlx[t] <= ptlx[t+1];
                    ptly[t] <= ptly[t+1];
                    ptrx[t] <= ptrx[t+1];
                    ptry[t] <= ptry[t+1];
                    pblx[t] <= pblx[t+1];
                    pbly[t] <= pbly[t+1];
                    pqw[t]  <= pqw[t+1];
                end
            end
            n_qc <= n_qc - 1'b1;
        end
    endtask

    task swap_tr_bl;
        input [3:0] idx;
        reg signed [11:0] t;
        begin
            t        = ptrx[idx];
            ptrx[idx] <= pblx[idx];
            pblx[idx] <= t;
            t        = ptry[idx];
            ptry[idx] <= pbly[idx];
            pbly[idx] <= t;
        end
    endtask

    function shares_finder;
        input [3:0] idx;
        reg [2:0] s;
        begin
            shares_finder = 1'b0;
            for (s = 0; s < MAX_QUADS; s = s + 1) begin
                if (s < n_sel) begin
                if (ptlx[idx] == stlx[s] && ptly[idx] == stly[s]) shares_finder = 1'b1;
                if (ptrx[idx] == strx[s] && ptry[idx] == stry[s]) shares_finder = 1'b1;
                if (pblx[idx] == sblx[s] && pbly[idx] == sbly[s]) shares_finder = 1'b1;
            end
                if (ptrx[idx] == strx[s] && ptry[idx] == stry[s]) shares_finder = 1'b1;
                if (pblx[idx] == sblx[s] && pbly[idx] == sbly[s]) shares_finder = 1'b1;
            end
        end
    endfunction

endmodule
