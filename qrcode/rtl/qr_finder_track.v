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
// All pure registers + small arithmetic: ~400 LEs for 8 slots.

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

    reg        active   [0:MAX_CANDS-1];
    reg        row_has  [0:MAX_CANDS-1];
    reg  [9:0] px       [0:MAX_CANDS-1];
    reg  [9:0] pw       [0:MAX_CANDS-1];
    reg [10:0] first_y  [0:MAX_CANDS-1];
    reg [10:0] last_y   [0:MAX_CANDS-1];
    reg  [3:0] missed   [0:MAX_CANDS-1];
    reg [10:0] cnt      [0:MAX_CANDS-1];
    reg [MAX_CANDS-1:0] pending;    // candidates queued for emission

    // ---- validity of a queued candidate ----
    reg emit_ok;
    always @(*) begin
        // validity of the candidate selected by emit_idx
        emit_ok = pending[emit_idx] &&
                  (cnt[emit_idx] >= MIN_ROWS) &&
                  (last_y[emit_idx] >= first_y[emit_idx]) &&
                  (last_y[emit_idx] - first_y[emit_idx] + 11'd1 <=
                   {pw[emit_idx], 2'b00});
    end

    // ---- lowest pending bit (priority encoder) ----
    reg [3:0] emit_idx;
    always @(*) begin
        emit_idx = 4'd0;
        for (i = 0; i < MAX_CANDS; i = i + 1) begin
            if (pending[i]) begin
                emit_idx = i;
                i = MAX_CANDS;
            end
        end
    end

    // ---- best-match selection (combinational) ----
    reg  [3:0] best_idx;
    reg [10:0] best_d;
    reg        best_found;
    integer i;

    always @(*) begin
        best_found = 1'b0;
        best_idx   = 4'd0;
        best_d     = 11'd0;
        for (i = 0; i < MAX_CANDS; i = i + 1) begin
            if (active[i] && !row_has[i]) begin
                if (absd(match_x, px[i]) <=
                        (((pw[i] >> 2) > 4) ? (pw[i] >> 2) : 4) &&
                    absd(match_w, pw[i]) <= (pw[i] >> 1) + 1) begin
                    if (!best_found || absd(match_x, px[i]) < best_d) begin
                        best_found = 1'b1;
                        best_idx   = i;
                        best_d     = absd(match_x, px[i]);
                    end
                end
            end
        end
    end

    // ---- first free slot ----
    reg  [3:0] free_idx;
    reg        free_ok;
    always @(*) begin
        free_ok  = 1'b0;
        free_idx = 4'd0;
        for (i = 0; i < MAX_CANDS; i = i + 1) begin
            if (!active[i]) begin
                free_ok  = 1'b1;
                free_idx = i;
                i = MAX_CANDS;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cand_valid <= 1'b0;
            cand_x     <= 10'd0;
            cand_y     <= 10'd0;
            cand_w     <= 10'd0;
            pending    <= {MAX_CANDS{1'b0}};
            for (i = 0; i < MAX_CANDS; i = i + 1) begin
                active[i]  <= 1'b0;
                row_has[i] <= 1'b0;
                px[i]      <= 10'd0;
                pw[i]      <= 10'd0;
                first_y[i] <= 11'd0;
                last_y[i]  <= 11'd0;
                missed[i]  <= 4'd0;
                cnt[i]     <= 11'd0;
            end
        end
        else begin
            cand_valid <= 1'b0;

            if (new_row) begin
                for (i = 0; i < MAX_CANDS; i = i + 1) begin
                    if (active[i]) begin
                        missed[i]  <= missed[i] + 1'b1;
                        row_has[i] <= 1'b0;
                        if (missed[i] == MAX_MISS) begin
                            active[i] <= 1'b0;
                            pending[i] <= 1'b1;
                        end
                    end
                end
            end
            else if (match_valid) begin
                if (best_found) begin
                    px[best_idx]      <= (px[best_idx] + match_x) >> 1;
                    pw[best_idx]      <= (pw[best_idx] + match_w) >> 1;
                    missed[best_idx]  <= 4'd0;
                    cnt[best_idx]     <= cnt[best_idx] + 1'b1;
                    last_y[best_idx]  <= match_y;
                    row_has[best_idx] <= 1'b1;
                end
                else if (free_ok) begin
                    active[free_idx]  <= 1'b1;
                    row_has[free_idx] <= 1'b1;
                    px[free_idx]      <= match_x;
                    pw[free_idx]      <= match_w;
                    first_y[free_idx] <= match_y;
                    last_y[free_idx]  <= match_y;
                    missed[free_idx]  <= 4'd0;
                    cnt[free_idx]     <= 11'd1;
                end
            end

            if (frame_end) begin
                for (i = 0; i < MAX_CANDS; i = i + 1) begin
                    if (active[i]) begin
                        active[i]  <= 1'b0;
                        pending[i] <= 1'b1;
                    end
                end
            end

            // emit at most one queued candidate per cycle
            if (pending != {MAX_CANDS{1'b0}}) begin
                cand_valid <= emit_ok;
                cand_x     <= px[emit_idx];
                cand_y     <= (first_y[emit_idx] + last_y[emit_idx]) >> 1;
                cand_w     <= pw[emit_idx];
                pending[emit_idx] <= 1'b0;
            end
        end
    end

endmodule
