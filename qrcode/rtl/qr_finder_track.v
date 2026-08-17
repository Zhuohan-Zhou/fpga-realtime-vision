// qr_finder_track.v -- cross-row finder-pattern candidate tracking.
//
// Mirrors qr_lib.Tracker in ../scripts/qr_lib.py:
//  - up to MAX_CANDS (8) active candidates, each with EMA center/width,
//    first/last matched row, missed counter, row count and a per-row claim
//    flag
//  - at row start every candidate's missed counter bumps; candidates missed
//    for more than MAX_MISS rows are closed (emitted if valid)
//  - each row match is assigned to the nearest claimable candidate within
//    tolerance, or spawns a new candidate if a slot is free
//  - close condition: cnt >= MIN_ROWS rows matched and span h <= 4*pw
//    (the matched-row span is NOT the pattern height -- antialiasing/skew
//    only lets the center rows pass the ratio check; squareness is enforced
//    later by the vertical 1:1:3:1:1 verification)
//  - emitted candidate center y = (first_y + last_y) / 2
//
// Candidate search and row maintenance are deliberately serialized over the
// eight slots.  A fully combinational search duplicated the distance and
// tolerance logic eight times and cost ~1.8k LEs on EP4CE10.

module qr_finder_track #(
    parameter MAX_CANDS = 8,
    parameter MAX_MISS  = 4,
    parameter MIN_ROWS  = 4
)(
    input             clk,
    input             rst_n,

    input             new_row,       // pulse at x == 0
    input             match_valid,
    input      [9:0]  match_x,
    input      [9:0]  match_w,
    input      [10:0] match_y,
    input             frame_end,     // frame pulse

    output reg        cand_valid,    // 1-cycle pulse, one candidate at a time
    output reg  [9:0] cand_x,
    output reg  [9:0] cand_y,
    output reg  [9:0] cand_w
);

    function [10:0] absd;
        input [10:0] a;
        input [10:0] b;
        begin
            absd = (a > b) ? (a - b) : (b - a);
        end
    endfunction

    reg [MAX_CANDS-1:0] active;
    reg [MAX_CANDS-1:0] row_has;
    reg  [9:0] px       [0:MAX_CANDS-1];
    reg  [9:0] pw       [0:MAX_CANDS-1];
    reg [10:0] first_y  [0:MAX_CANDS-1];
    reg [10:0] last_y   [0:MAX_CANDS-1];
    reg  [3:0] missed   [0:MAX_CANDS-1];
    reg [10:0] cnt      [0:MAX_CANDS-1];
    reg [MAX_CANDS-1:0] pending;    // candidates queued for emission

    localparam S_IDLE        = 3'd0;
    localparam S_ROW_SCAN    = 3'd1;
    localparam S_MATCH_SCAN  = 3'd2;
    localparam S_MATCH_APPLY = 3'd3;
    localparam S_FRAME_SCAN  = 3'd4;
    localparam S_EMIT_SCAN   = 3'd5;

    reg [2:0] state;
    reg [3:0] scan_idx;
    reg [3:0] best_idx, free_idx;
    reg [10:0] best_d;
    reg best_found, free_found;

    // Current match plus a one-entry skid buffer.  Eight scan cycles are
    // shorter than the minimum practical spacing between finder matches;
    // the extra entry also covers a match arriving on the apply cycle.
    reg [9:0]  cur_x, cur_w, req_x, req_w;
    reg [10:0] cur_y, req_y;
    reg req_valid;

    wire [10:0] scan_dx = absd({1'b0, cur_x}, {1'b0, px[scan_idx]});
    wire [10:0] scan_dw = absd({1'b0, cur_w}, {1'b0, pw[scan_idx]});
    wire [9:0]  scan_tol_x = ((pw[scan_idx] >> 2) > 10'd4)
                            ? (pw[scan_idx] >> 2) : 10'd4;
    wire scan_match = active[scan_idx] && !row_has[scan_idx] &&
                      (scan_dx <= {1'b0, scan_tol_x}) &&
                      (scan_dw <= {1'b0, (pw[scan_idx] >> 1) + 1'b1});

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cand_valid <= 1'b0;
            cand_x     <= 10'd0;
            cand_y     <= 10'd0;
            cand_w     <= 10'd0;
            pending    <= {MAX_CANDS{1'b0}};
            active     <= {MAX_CANDS{1'b0}};
            row_has    <= {MAX_CANDS{1'b0}};
            state      <= S_IDLE;
            scan_idx   <= 4'd0;
            best_idx   <= 4'd0;
            free_idx   <= 4'd0;
            best_d     <= 11'd0;
            best_found <= 1'b0;
            free_found <= 1'b0;
            req_valid  <= 1'b0;
            cur_x      <= 10'd0;
            cur_y      <= 11'd0;
            cur_w      <= 10'd0;
            req_x      <= 10'd0;
            req_y      <= 11'd0;
            req_w      <= 10'd0;
        end
        else begin
            cand_valid <= 1'b0;

            // Buffer a match while a maintenance/search pass is active.
            if ((state != S_IDLE) && match_valid && !req_valid) begin
                req_x     <= match_x;
                req_y     <= match_y;
                req_w     <= match_w;
                req_valid <= 1'b1;
            end

            case (state)
                S_IDLE: begin
                    if (frame_end) begin
                        scan_idx <= 4'd0;
                        req_valid <= 1'b0;
                        state    <= S_FRAME_SCAN;
                    end
                    else if (new_row) begin
                        scan_idx <= 4'd0;
                        state    <= S_ROW_SCAN;
                    end
                    else if (req_valid) begin
                        cur_x      <= req_x;
                        cur_y      <= req_y;
                        cur_w      <= req_w;
                        req_valid  <= 1'b0;
                        scan_idx   <= 4'd0;
                        best_found <= 1'b0;
                        free_found <= 1'b0;
                        state      <= S_MATCH_SCAN;
                        if (match_valid) begin
                            req_x     <= match_x;
                            req_y     <= match_y;
                            req_w     <= match_w;
                            req_valid <= 1'b1;
                        end
                    end
                    else if (match_valid) begin
                        cur_x      <= match_x;
                        cur_y      <= match_y;
                        cur_w      <= match_w;
                        scan_idx   <= 4'd0;
                        best_found <= 1'b0;
                        free_found <= 1'b0;
                        state      <= S_MATCH_SCAN;
                    end
                    else if (pending != {MAX_CANDS{1'b0}}) begin
                        scan_idx <= 4'd0;
                        state    <= S_EMIT_SCAN;
                    end
                end

                S_ROW_SCAN: begin
                    if (active[scan_idx]) begin
                        missed[scan_idx]  <= missed[scan_idx] + 1'b1;
                        row_has[scan_idx] <= 1'b0;
                        if (missed[scan_idx] == MAX_MISS) begin
                            active[scan_idx]  <= 1'b0;
                            pending[scan_idx] <= 1'b1;
                        end
                    end
                    if (scan_idx == MAX_CANDS - 1) begin
                        scan_idx <= 4'd0;
                        state    <= S_IDLE;
                    end
                    else
                        scan_idx <= scan_idx + 1'b1;
                end

                S_MATCH_SCAN: begin
                    if (!active[scan_idx] && !free_found) begin
                        free_found <= 1'b1;
                        free_idx   <= scan_idx;
                    end
                    if (scan_match && (!best_found || scan_dx < best_d)) begin
                        best_found <= 1'b1;
                        best_idx   <= scan_idx;
                        best_d     <= scan_dx;
                    end
                    if (scan_idx == MAX_CANDS - 1) begin
                        state <= S_MATCH_APPLY;
                    end
                    else
                        scan_idx <= scan_idx + 1'b1;
                end

                S_MATCH_APPLY: begin
                    if (best_found) begin
                        px[best_idx]      <= (px[best_idx] + cur_x) >> 1;
                        pw[best_idx]      <= (pw[best_idx] + cur_w) >> 1;
                        missed[best_idx]  <= 4'd0;
                        cnt[best_idx]     <= cnt[best_idx] + 1'b1;
                        last_y[best_idx]  <= cur_y;
                        row_has[best_idx] <= 1'b1;
                    end
                    else if (free_found) begin
                        active[free_idx]  <= 1'b1;
                        row_has[free_idx] <= 1'b1;
                        px[free_idx]      <= cur_x;
                        pw[free_idx]      <= cur_w;
                        first_y[free_idx] <= cur_y;
                        last_y[free_idx]  <= cur_y;
                        missed[free_idx]  <= 4'd0;
                        cnt[free_idx]     <= 11'd1;
                    end
                    state <= S_IDLE;
                end

                S_FRAME_SCAN: begin
                    if (active[scan_idx]) begin
                        active[scan_idx] <= 1'b0;
                        // Drain directly while walking the slots so all
                        // frame-end candidates are visible within 8 clocks.
                        if ((cnt[scan_idx] >= MIN_ROWS) &&
                            (last_y[scan_idx] >= first_y[scan_idx]) &&
                            (last_y[scan_idx] - first_y[scan_idx] + 11'd1 <=
                             {pw[scan_idx], 2'b00})) begin
                            cand_valid <= 1'b1;
                            cand_x     <= px[scan_idx];
                            cand_y     <= (first_y[scan_idx] + last_y[scan_idx]) >> 1;
                            cand_w     <= pw[scan_idx];
                        end
                    end
                    if (scan_idx == MAX_CANDS - 1) begin
                        scan_idx <= 4'd0;
                        state    <= S_IDLE;
                    end
                    else
                        scan_idx <= scan_idx + 1'b1;
                end

                S_EMIT_SCAN: begin
                    if (pending[scan_idx]) begin
                        if ((cnt[scan_idx] >= MIN_ROWS) &&
                            (last_y[scan_idx] >= first_y[scan_idx]) &&
                            (last_y[scan_idx] - first_y[scan_idx] + 11'd1 <=
                             {pw[scan_idx], 2'b00})) begin
                            cand_valid <= 1'b1;
                            cand_x     <= px[scan_idx];
                            cand_y     <= (first_y[scan_idx] + last_y[scan_idx]) >> 1;
                            cand_w     <= pw[scan_idx];
                        end
                        pending[scan_idx] <= 1'b0;
                    end
                    if (scan_idx == MAX_CANDS - 1) begin
                        scan_idx <= 4'd0;
                        state    <= S_IDLE;
                    end
                    else
                        scan_idx <= scan_idx + 1'b1;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
