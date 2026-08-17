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

    // Only one triple is verified at a time.  Valid results flow directly
    // into the MAX_QUADS output store instead of a 16-entry intermediate
    // array, avoiding a large runtime-indexed mux network in Quartus.
    reg  signed [11:0] ctlx, ctly, ctrx, ctry, cblx, cbly;
    reg         [9:0]  cqw;
    reg  signed [11:0] stlx [0:MAX_QUADS-1], stly [0:MAX_QUADS-1];
    reg  signed [11:0] strx [0:MAX_QUADS-1], stry [0:MAX_QUADS-1];
    reg  signed [11:0] sblx [0:MAX_QUADS-1], sbly [0:MAX_QUADS-1];
    reg         [9:0]  sqw  [0:MAX_QUADS-1];

    reg  [3:0] n_capt, n_m, n_v, n_sel;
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
    localparam S_SEL_SCAN  = 5'd14;
    localparam S_SEL_STORE = 5'd15;

    reg [4:0] state;
    reg [3:0] k, mi, mj, ti, tj, tk;
    reg [3:0] sel_scan;
    reg [3:0] step;

    // Right-angle vertex and the other two endpoints for the current triple.
    // Keeping explicit indices avoids the old 8-bit endpoint pairs being
    // silently truncated into 6-bit registers.
    reg [3:0] right_idx, leg_a_idx, leg_b_idx;
    wire signed [11:0] tl_xv = vx[right_idx];
    wire signed [11:0] tl_yv = vy[right_idx];
    wire signed [11:0] tr_xv = vx[leg_a_idx];
    wire signed [11:0] tr_yv = vy[leg_a_idx];
    wire signed [11:0] bl_xv = vx[leg_b_idx];
    wire signed [11:0] bl_yv = vy[leg_b_idx];
    wire triple_last = (tk >= n_v - 1'b1) &&
                       (tj >= n_v - 2'd2) &&
                       (ti >= n_v - 2'd3);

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
    reg         [7:0]  br_k;
    reg               br_axis;
    reg  signed [15:0] br_ux, br_uy;
    reg  signed [15:0] br_vx, br_vy;    // y-components (uy_y, ux_y)
    wire signed [12:0] br_x_c = (br_axis == 1'b0)
        ? (ctrx + cblx - ctlx) + ((br_ux * br_k) >> 8)
        : (ctrx + cblx - ctlx) + ((br_uy * br_k) >> 8);
    wire signed [12:0] br_y_c = (br_axis == 1'b0)
        ? (ctry + cbly - ctly) + ((br_vy * br_k) >> 8)
        : (ctry + cbly - ctly) + ((br_vx * br_k) >> 8);

    // ---- orientation ----
    reg  signed [12:0] or_x, or_y;
    reg         [3:0]  or_samp, or_eqh, or_eqv;
    reg         [1:0]  or_axis;
    reg               or_prev;
    reg  signed [15:0] or_ux, or_uy;
    reg  signed [15:0] or_vx, or_vy;    // y-components
    wire signed [12:0] or_x_c = (or_axis == 2'd0)
        ? ctlx + (((or_uy * 3) + (or_ux * or_samp)) >> 8)
        : ctlx + (((or_ux * 3) + (or_uy * or_samp)) >> 8);
    wire signed [12:0] or_y_c = (or_axis == 2'd0)
        ? ctly + (((or_vx * 3) + (or_vy * or_samp)) >> 8)
        : ctly + (((or_vy * 3) + (or_vx * or_samp)) >> 8);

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
            n_sel      <= 4'd0;
            capt_idle  <= 5'd0;
            vp_seen    <= 1'b0;
            k          <= 4'd0;
            mi         <= 4'd0;
            mj         <= 4'd0;
            ti         <= 4'd0;
            tj         <= 4'd1;
            tk         <= 4'd2;
            sel_scan   <= 4'd0;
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
                        n_sel <= 4'd0;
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
                                        right_idx <= ti;
                                        leg_a_idx <= tj;
                                        leg_b_idx <= tk;
                                    end
                                    else begin
                                        gb2 <= gd12;
                                        gc2 <= gd02;
                                        right_idx <= tj;
                                        leg_a_idx <= ti;
                                        leg_b_idx <= tk;
                                    end
                                end
                                else if (gd02 <= gd01 && gd02 <= gd12) begin
                                    ga2 <= gd02;
                                    if (gd01 <= gd12) begin
                                        gb2 <= gd01;
                                        gc2 <= gd12;
                                        right_idx <= ti;
                                        leg_a_idx <= tj;
                                        leg_b_idx <= tk;
                                    end
                                    else begin
                                        gb2 <= gd12;
                                        gc2 <= gd01;
                                        right_idx <= tk;
                                        leg_a_idx <= ti;
                                        leg_b_idx <= tj;
                                    end
                                end
                                else begin
                                    ga2 <= gd12;
                                    if (gd01 <= gd02) begin
                                        gb2 <= gd01;
                                        gc2 <= gd02;
                                        right_idx <= tj;
                                        leg_a_idx <= ti;
                                        leg_b_idx <= tk;
                                    end
                                    else begin
                                        gb2 <= gd02;
                                        gc2 <= gd01;
                                        right_idx <= tk;
                                        leg_a_idx <= ti;
                                        leg_b_idx <= tj;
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
                                    if (triple_last) begin
                                        state <= S_EMIT;
                                        k     <= 4'd0;
                                    end
                                    else begin
                                        advance_triple();
                                        step <= 4'd0;
                                    end
                                end
                            end
                            default: begin
                                step <= 4'd0;
                            end
                        endcase
                    end
                    else begin
                        state <= S_EMIT;
                        k     <= 4'd0;
                    end
                end

                // ---- compute quad corners + BR quiet check ----
                S_GROUP2: begin
                    // TL is the shared endpoint of the two short sides.
                    // TL = common vertex; TR/BL = the other two endpoints
                    // of the two short sides; BR = TR + BL - TL
                    ctlx  <= tl_xv;
                    ctly  <= tl_yv;
                    ctrx  <= tr_xv;
                    ctry  <= tr_yv;
                    cblx  <= bl_xv;
                    cbly  <= bl_yv;
                    cqw   <= maxw(maxw(vw[ti], vw[tj]), vw[tk]);
                    state <= S_BR_INIT;
                end

                // ---- BR quiet-zone check ----
                S_BR_INIT: begin
                    // px/module vectors (leg/14, 8.8 fixed): ux=(TR-TL)/14
                    // along x and y; uy=(BL-TL)/14 along x and y
                    br_ux    <= ((ctrx - ctlx) * 4681) >> 8;  // ux.x
                    br_vy    <= ((ctry - ctly) * 4681) >> 8;  // ux.y
                    br_uy    <= ((cblx - ctlx) * 4681) >> 8;  // uy.x
                    br_vx    <= ((cbly - ctly) * 4681) >> 8;  // uy.y
                    br_white <= 3'd0;
                    br_total <= 3'd0;
                    br_k     <= 8'd5;
                    br_axis  <= 1'b0;
                    state    <= S_BR_RD;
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
                            // Include the sixth/final sample in the decision;
                            // nonblocking counters still hold the first five.
                            if (((br_white + ((!in_frame(br_x, br_y) ||
                                               rdata == 1'b0) ? 1'b1 : 1'b0)) << 1)
                                < (br_total + 1'b1))
                                next_candidate();
                            else
                                state <= S_OR_INIT;
                        end
                    end
                    else begin
                        br_k   <= br_k + 1'b1;
                        state  <= S_BR_RD;
                    end
                end

                // ---- orientation check ----
                S_OR_INIT: begin
                    or_ux   <= ((ctrx - ctlx) * 4681) >> 8;  // ux.x
                    or_vy   <= ((ctry - ctly) * 4681) >> 8;  // ux.y
                    or_uy   <= ((cblx - ctlx) * 4681) >> 8;  // uy.x
                    or_vx   <= ((cbly - ctly) * 4681) >> 8;  // uy.y
                    or_samp <= 4'd5;
                    or_eqh  <= 4'd0;
                    or_eqv  <= 4'd0;
                    or_prev <= 1'b0;
                    or_axis <= 2'd0;
                    state   <= S_OR_RD;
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
                            if ((or_eqv + ((in_frame(or_x, or_y) &&
                                            rdata == or_prev) ? 1'b1 : 1'b0)) == 0 &&
                                or_eqh > 4'd0)
                            begin
                                ctrx <= cblx;
                                ctry <= cbly;
                                cblx <= ctrx;
                                cbly <= ctry;
                            end
                            state <= S_SEL;
                        end
                    end
                    else begin
                        or_samp <= or_samp + 1'b1;
                        state   <= S_OR_RD;
                    end
                end

                // ---- selection: keep quads not sharing a finder ----
                S_SEL: begin
                    if (n_sel >= MAX_QUADS) begin
                        state <= S_EMIT;
                        k     <= 4'd0;
                    end
                    else if (n_sel == 0) begin
                        state <= S_SEL_STORE;
                    end
                    else begin
                        sel_scan <= 4'd0;
                        state    <= S_SEL_SCAN;
                    end
                end

                // Compare one selected quad per cycle.  Keeping the dynamic
                // array read in the clocked FSM avoids Quartus/Verific's
                // unsupported function-loop RAM elaboration path.
                S_SEL_SCAN: begin
                    if ((ctlx == stlx[sel_scan] && ctly == stly[sel_scan]) ||
                        (ctrx == strx[sel_scan] && ctry == stry[sel_scan]) ||
                        (cblx == sblx[sel_scan] && cbly == sbly[sel_scan])) begin
                        next_candidate();
                    end
                    else if (sel_scan + 1'b1 < n_sel) begin
                        sel_scan <= sel_scan + 1'b1;
                    end
                    else begin
                        state <= S_SEL_STORE;
                    end
                end

                S_SEL_STORE: begin
                    stlx[n_sel] <= ctlx;
                    stly[n_sel] <= ctly;
                    strx[n_sel] <= ctrx;
                    stry[n_sel] <= ctry;
                    sblx[n_sel] <= cblx;
                    sbly[n_sel] <= cbly;
                    sqw[n_sel]  <= cqw;
                    n_sel       <= n_sel + 1'b1;
                    next_candidate();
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

    function size_ok;
        input dummy;
        begin
            size_ok = (maxw(maxw(vw[ti], vw[tj]), vw[tk]) <=
                       (minw(minw(vw[ti], vw[tj]), vw[tk]) << 1) + 1);
        end
    endfunction

    task advance_triple;
        begin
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
        end
    endtask

    // Finish the current candidate and either test the next triple or emit
    // the accumulated results.  This is deliberately control-only: no task
    // reads or moves an unpacked array.
    task next_candidate;
        begin
            if (triple_last) begin
                state <= S_EMIT;
                k     <= 4'd0;
            end
            else begin
                advance_triple();
                state <= S_GROUP;
                step  <= 4'd0;
            end
        end
    endtask

endmodule
