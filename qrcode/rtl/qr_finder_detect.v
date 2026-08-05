// qr_finder_detect.v -- streaming 1:1:3:1:1 finder-pattern run-length detector.
//
// Mirrors qr_lib.StreamDetector in ../scripts/qr_lib.py exactly:
//  - binarize  y8 < THRESH  (dark = 1, same convention as the project)
//  - per-row run-length encoding; keep the last 5 runs (colors + lengths +
//    absolute start positions)
//  - on run end, if colors == [1,0,1,0,1] and the ratio check passes, emit a
//    match: cx = center of the middle dark run, w = half of total width
//  - ratio tolerance [2x,6x] center-vs-outer, rings within 1x of the max
//    outer (antialiasing shrinks thin rings on skewed/small patterns; the
//    later vertical check + geometry grouping reject junk)
//  - per-row reset at x == 0 (new_row): history is cleared, no match is
//    emitted for a run that straddles the row boundary
//
// IMPORTANT (project trap): the ratio check must be evaluated on the
// NEXT-state window (what the history will become after this run is pushed),
// not on the current-cycle registers -- non-blocking assignment means the
// pushed run is not visible until next cycle. Same bug class as the
// barcode_decoder hist_nw bug.
//
// Per-pixel cost: 1 compare + 1 increment + occasional ratio check.

module qr_finder_detect #(
    parameter THRESH  = 100,
    parameter MIN_RUN = 2
)(
    input             clk,
    input             rst_n,

    input             de,          // pixel valid / in active frame
    input      [10:0] x,
    input             y8,          // already-binarized bit (1 = dark)
    input             new_row,     // pulse at x == 0 (row start)

    output reg        match_valid,
    output reg  [9:0] match_x,
    output reg  [9:0] match_w
);

    // ---- current run ----
    reg        run_color;
    reg [10:0] run_len;
    reg [10:0] run_start;

    // ---- last-5-runs history: index 0 = OLDEST, index 4 = NEWEST ----
    reg [4:0]  hist_color;
    reg [10:0] hist_len  [0:4];
    reg [10:0] hist_st   [0:4];

    // next-state window after pushing the just-ended run:
    // new window = {hist[1], hist[2], hist[3], hist[4], run_len}
    wire [10:0] nw0 = run_len;          // newest
    wire [10:0] nw1 = hist_len[4];
    wire [10:0] nw2 = hist_len[3];
    wire [10:0] nw3 = hist_len[2];
    wire [10:0] nw4 = hist_len[1];      // oldest
    wire [4:0]  nc  = {run_color, hist_color[4:1]};

    wire colors_ok = nc[4] & ~nc[3] & nc[2] & ~nc[1] & nc[0];

    wire [10:0] outer_max = (nw4 > nw0) ? nw4 : nw0;
    wire [11:0] dw40      = (nw4 > nw0) ? (nw4 - nw0) : (nw0 - nw4);
    wire [11:0] dw34      = (nw3 > nw4) ? (nw3 - nw4) : (nw4 - nw3);
    wire [11:0] dw10      = (nw1 > nw0) ? (nw1 - nw0) : (nw0 - nw1);

    wire ratio_ok =
        (nw2 >= {nw4, 1'b0})            && (nw2 <= nw4 * 6) &&
        (nw2 >= {nw0, 1'b0})            && (nw2 <= nw0 * 6) &&
        (dw40 <= outer_max)             &&
        (dw34 <= outer_max)             &&
        (dw10 <= outer_max);

    wire min_ok = (nw0 >= MIN_RUN) && (nw1 >= MIN_RUN) && (nw2 >= MIN_RUN) &&
                  (nw3 >= MIN_RUN) && (nw4 >= MIN_RUN);

    wire [11:0] cx_raw = hist_st[1] + nw4 + nw3 + (nw2 >> 1);
    wire [12:0] wsum   = nw0 + nw1 + nw2 + nw3 + nw4;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run_color   <= 1'b0;
            run_len     <= 11'd0;
            run_start   <= 11'd0;
            hist_color  <= 5'd0;
            hist_len[0] <= 11'd0;
            hist_len[1] <= 11'd0;
            hist_len[2] <= 11'd0;
            hist_len[3] <= 11'd0;
            hist_len[4] <= 11'd0;
            hist_st[0]  <= 11'd0;
            hist_st[1]  <= 11'd0;
            hist_st[2]  <= 11'd0;
            hist_st[3]  <= 11'd0;
            hist_st[4]  <= 11'd0;
            match_valid <= 1'b0;
            match_x     <= 10'd0;
            match_w     <= 10'd0;
        end
        else begin
            match_valid <= 1'b0;

            if (new_row) begin
                // flush previous row: clear history, restart current run
                run_color   <= y8;
                run_len     <= 11'd1;
                run_start   <= x;
                hist_color  <= 5'd0;
                hist_len[0] <= 11'd0;
                hist_len[1] <= 11'd0;
                hist_len[2] <= 11'd0;
                hist_len[3] <= 11'd0;
                hist_len[4] <= 11'd0;
                hist_st[0]  <= 11'd0;
                hist_st[1]  <= 11'd0;
                hist_st[2]  <= 11'd0;
                hist_st[3]  <= 11'd0;
                hist_st[4]  <= 11'd0;
            end
            else if (de) begin
                if (y8 == run_color) begin
                    run_len <= run_len + 1'b1;
                end
                else begin
                    // current run just ended; push it (newest at index 4)
                    hist_color <= {run_color, hist_color[4:1]};
                    hist_len[0] <= hist_len[1];
                    hist_len[1] <= hist_len[2];
                    hist_len[2] <= hist_len[3];
                    hist_len[3] <= hist_len[4];
                    hist_len[4] <= run_len;
                    hist_st[0]  <= hist_st[1];
                    hist_st[1]  <= hist_st[2];
                    hist_st[2]  <= hist_st[3];
                    hist_st[3]  <= hist_st[4];
                    hist_st[4]  <= run_start;

                    if (colors_ok && min_ok && ratio_ok) begin
                        match_valid <= 1'b1;
                        match_x     <= cx_raw[9:0];
                        match_w     <= wsum[11:1];
                    end

                    run_color <= y8;
                    run_len   <= 11'd1;
                    run_start <= x;
                end
            end
        end
    end

endmodule
