// Exact fixed-point inference core exported by scripts/qcnn_int4.py.
// One 4x4 signed multiply is issued at a time.  Memories use synchronous
// reads and explicit M9K hints: never change them to async vector indexing.
module qcnn_core (
    input             clk,
    input             rst_n,
    input             load_en,
    input      [9:0]  load_addr,   // 0..783
    input      [3:0]  load_data,   // unsigned coverage feature, 0..15
    input             start,
    output reg        busy,
    output reg        done,
    output reg [3:0]  digit_out,
    // Integer logit margin: best class score minus runner-up score.
    // Larger means the classifier separated its two strongest hypotheses.
    output reg [19:0] score_margin
);

localparam [4:0] S_IDLE=0, S_C1_REQ=1, S_C1_WAIT=2, S_C1_MAC=3, S_C1_STORE=4,
                 S_P1_REQ=5, S_P1_WAIT=6, S_P1_MAC=7, S_P1_STORE=8,
                 S_C2_REQ=9, S_C2_WAIT=10, S_C2_MAC=11, S_C2_STORE=12,
                 S_P2_REQ=13, S_P2_WAIT=14, S_P2_MAC=15, S_P2_STORE=16,
                 S_D_REQ=17, S_D_WAIT=18, S_D_MAC=19, S_DONE=20;
reg [4:0] state;

// These depths exactly match the quantized model.  No reset loop is used so
// Quartus can infer M9K blocks; every location is overwritten before read.
(* ramstyle = "M9K" *) reg [3:0] img_mem [0:783];
(* ramstyle = "M9K" *) reg [3:0] a1_mem  [0:5407]; // 8 * 26 * 26
(* ramstyle = "M9K" *) reg [3:0] p1_mem  [0:1351]; // 8 * 13 * 13
(* ramstyle = "M9K" *) reg [3:0] a2_mem  [0:1451]; // 12 * 11 * 11
(* ramstyle = "M9K" *) reg [3:0] p2_mem  [0:299];  // 12 * 5 * 5

reg [9:0] img_ra, img_wa;
reg [12:0] a1_ra, a1_wa, p1_ra, p1_wa;
reg [10:0] a2_ra, a2_wa;
reg [8:0]  p2_ra, p2_wa;
reg [3:0] img_wd, a1_wd, p1_wd, a2_wd, p2_wd;
reg [3:0] img_q, a1_q, p1_q, a2_q, p2_q;

wire img_we = load_en;
wire a1_we  = (state == S_C1_STORE);
wire p1_we  = (state == S_P1_STORE);
wire a2_we  = (state == S_C2_STORE);
wire p2_we  = (state == S_P2_STORE);

always @(posedge clk) begin
    if (img_we) img_mem[load_addr] <= load_data;
    img_q <= img_mem[img_ra];
    if (a1_we) a1_mem[a1_wa] <= a1_wd;
    a1_q <= a1_mem[a1_ra];
    if (p1_we) p1_mem[p1_wa] <= p1_wd;
    p1_q <= p1_mem[p1_ra];
    if (a2_we) a2_mem[a2_wa] <= a2_wd;
    a2_q <= a2_mem[a2_ra];
    if (p2_we) p2_mem[p2_wa] <= p2_wd;
    p2_q <= p2_mem[p2_ra];
end

reg [11:0] weight_addr;
wire signed [3:0] weight_q;
qcnn_weight_rom u_weights (.clk(clk), .addr(weight_addr), .q(weight_q));

reg [3:0] out_ch, in_ch, tap, digit;
// Conv1 scans 0..25, so row/col must be five bits.  Four bits made col
// wrap at 15 and kept the core permanently in Conv1 (busy/DP stayed high).
reg [4:0] row, col;
reg [8:0] feat;
reg [1:0] pool_tap;
reg [3:0] pool_max;
reg signed [19:0] accum, best_score, second_score;
reg [3:0] best_digit;
wire [3:0] act_q = (state == S_C1_MAC) ? img_q :
                   (state == S_P1_MAC) ? a1_q :
                   (state == S_C2_MAC) ? p1_q :
                   (state == S_P2_MAC) ? a2_q : p2_q;
// Force this one variable multiplication into an embedded 18x18 DSP block.
(* multstyle = "dsp" *) wire signed [8:0] product = $signed({1'b0, act_q}) * weight_q;
wire signed [19:0] mac_total = accum + product;
reg [3:0] qvalue;

function signed [19:0] bias1;
    input [3:0] ch;
    begin bias1 = (ch == 4'd6) ? 20'sd1 : 20'sd0; end
endfunction
function signed [19:0] bias2;
    input [3:0] ch;
    begin
        case (ch)
            4'd2, 4'd9, 4'd10: bias2 = -20'sd1;
            4'd5, 4'd11: bias2 = 20'sd1;
            default: bias2 = 20'sd0;
        endcase
    end
endfunction
function signed [19:0] biasd;
    input [3:0] ch;
    begin biasd = (ch == 4'd3) ? 20'sd1 : 20'sd0; end
endfunction
function [3:0] requant1;
    input signed [19:0] value;
    reg signed [19:0] scaled;
    begin
        scaled = value >>> 4;
        if (scaled <= 0) requant1 = 4'd0;
        else if (scaled >= 15) requant1 = 4'd15;
        else requant1 = scaled[3:0];
    end
endfunction
function [3:0] requant2;
    input signed [19:0] value;
    reg signed [19:0] scaled;
    begin
        scaled = value >>> 6;
        if (scaled <= 0) requant2 = 4'd0;
        else if (scaled >= 15) requant2 = 4'd15;
        else requant2 = scaled[3:0];
    end
endfunction
function [1:0] tap_y;
    input [3:0] t;
    begin
        if (t < 3) tap_y = 0;
        else if (t < 6) tap_y = 1;
        else tap_y = 2;
    end
endfunction
function [1:0] tap_x;
    input [3:0] t;
    begin
        case (t)
            0, 3, 6: tap_x = 0;
            1, 4, 7: tap_x = 1;
            default: tap_x = 2;
        endcase
    end
endfunction

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state <= S_IDLE; busy <= 1'b0; done <= 1'b0; digit_out <= 4'd0; score_margin <= 0;
        out_ch <= 0; in_ch <= 0; row <= 0; col <= 0; tap <= 0; digit <= 0; feat <= 0;
        pool_tap <= 0; pool_max <= 0; accum <= 0;
        best_score <= -20'sd524288; second_score <= -20'sd524288; best_digit <= 0;
        img_ra <= 0; a1_ra <= 0; p1_ra <= 0; a2_ra <= 0; p2_ra <= 0; weight_addr <= 0;
    end else begin
        done <= 1'b0;
        case (state)
            S_IDLE: if (start) begin
                busy <= 1'b1; out_ch <= 0; row <= 0; col <= 0; tap <= 0; accum <= 0; state <= S_C1_REQ;
            end

            // Conv1: output index = channel*676 + row*26 + col; weight = channel*9 + tap.
            S_C1_REQ: begin
                img_ra <= (row + tap_y(tap)) * 28 + col + tap_x(tap);
                weight_addr <= out_ch * 9 + tap;
                state <= S_C1_WAIT;
            end
            S_C1_WAIT: state <= S_C1_MAC;
            S_C1_MAC: begin
                if (tap == 4'd8) begin
                    a1_wa <= out_ch * 676 + row * 26 + col;
                    a1_wd <= requant1(mac_total + bias1(out_ch));
                    state <= S_C1_STORE;
                end else begin accum <= mac_total; tap <= tap + 1'b1; state <= S_C1_REQ; end
            end
            S_C1_STORE: begin
                accum <= 0; tap <= 0;
                if (col == 25) begin col <= 0; if (row == 25) begin row <= 0; if (out_ch == 7) begin out_ch <= 0; pool_tap <= 0; pool_max <= 0; state <= S_P1_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_C1_REQ; end end else begin row <= row + 1'b1; state <= S_C1_REQ; end end
                else begin col <= col + 1'b1; state <= S_C1_REQ; end
            end

            // Pool1: four values from each 2x2 Conv1 window.
            S_P1_REQ: begin a1_ra <= out_ch * 676 + (row * 2 + pool_tap[1]) * 26 + col * 2 + pool_tap[0]; state <= S_P1_WAIT; end
            S_P1_WAIT: state <= S_P1_MAC;
            S_P1_MAC: begin
                if (pool_tap == 3) begin p1_wa <= out_ch * 169 + row * 13 + col; p1_wd <= (a1_q > pool_max) ? a1_q : pool_max; state <= S_P1_STORE; end
                else begin if (a1_q > pool_max) pool_max <= a1_q; pool_tap <= pool_tap + 1'b1; state <= S_P1_REQ; end
            end
            S_P1_STORE: begin
                pool_tap <= 0; pool_max <= 0;
                if (col == 12) begin col <= 0; if (row == 12) begin row <= 0; if (out_ch == 7) begin out_ch <= 0; in_ch <= 0; tap <= 0; accum <= 0; state <= S_C2_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_P1_REQ; end end else begin row <= row + 1'b1; state <= S_P1_REQ; end end
                else begin col <= col + 1'b1; state <= S_P1_REQ; end
            end

            // Conv2: 12 output channels, 8 input channels, 3x3 taps.
            S_C2_REQ: begin
                p1_ra <= in_ch * 169 + (row + tap_y(tap)) * 13 + col + tap_x(tap);
                weight_addr <= 12'd72 + out_ch * 72 + in_ch * 9 + tap;
                state <= S_C2_WAIT;
            end
            S_C2_WAIT: state <= S_C2_MAC;
            S_C2_MAC: begin
                if ((in_ch == 7) && (tap == 8)) begin a2_wa <= out_ch * 121 + row * 11 + col; a2_wd <= requant2(mac_total + bias2(out_ch)); state <= S_C2_STORE; end
                else begin
                    accum <= mac_total;
                    if (tap == 8) begin tap <= 0; in_ch <= in_ch + 1'b1; end else tap <= tap + 1'b1;
                    state <= S_C2_REQ;
                end
            end
            S_C2_STORE: begin
                accum <= 0; in_ch <= 0; tap <= 0;
                if (col == 10) begin col <= 0; if (row == 10) begin row <= 0; if (out_ch == 11) begin out_ch <= 0; pool_tap <= 0; pool_max <= 0; state <= S_P2_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_C2_REQ; end end else begin row <= row + 1'b1; state <= S_C2_REQ; end end
                else begin col <= col + 1'b1; state <= S_C2_REQ; end
            end

            S_P2_REQ: begin a2_ra <= out_ch * 121 + (row * 2 + pool_tap[1]) * 11 + col * 2 + pool_tap[0]; state <= S_P2_WAIT; end
            S_P2_WAIT: state <= S_P2_MAC;
            S_P2_MAC: begin
                if (pool_tap == 3) begin p2_wa <= out_ch * 25 + row * 5 + col; p2_wd <= (a2_q > pool_max) ? a2_q : pool_max; state <= S_P2_STORE; end
                else begin if (a2_q > pool_max) pool_max <= a2_q; pool_tap <= pool_tap + 1'b1; state <= S_P2_REQ; end
            end
            S_P2_STORE: begin
                pool_tap <= 0; pool_max <= 0;
                if (col == 4) begin col <= 0; if (row == 4) begin row <= 0; if (out_ch == 11) begin digit <= 0; feat <= 0; accum <= 0; best_score <= -20'sd524288; second_score <= -20'sd524288; best_digit <= 0; state <= S_D_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_P2_REQ; end end else begin row <= row + 1'b1; state <= S_P2_REQ; end end
                else begin col <= col + 1'b1; state <= S_P2_REQ; end
            end

            // Dense weights start at 72+864 and are laid out digit-major.
            S_D_REQ: begin p2_ra <= feat; weight_addr <= 12'd936 + digit * 300 + feat; state <= S_D_WAIT; end
            S_D_WAIT: state <= S_D_MAC;
            S_D_MAC: begin
                if (feat == 299) begin
                    // Keep both largest logits.  This is a true confidence
                    // signal for argmax classification: absolute logit size
                    // is not useful, but the top-1/top-2 separation is.
                    if ((mac_total + biasd(digit)) > best_score) begin
                        second_score <= best_score;
                        best_score <= mac_total + biasd(digit);
                        best_digit <= digit;
                    end else if ((mac_total + biasd(digit)) > second_score) begin
                        second_score <= mac_total + biasd(digit);
                    end
                    accum <= 0; feat <= 0;
                    if (digit == 9) state <= S_DONE; else begin digit <= digit + 1'b1; state <= S_D_REQ; end
                end else begin accum <= mac_total; feat <= feat + 1'b1; state <= S_D_REQ; end
            end
            S_DONE: begin
                digit_out <= best_digit;
                score_margin <= best_score - second_score;
                done <= 1'b1; busy <= 1'b0; state <= S_IDLE;
            end
            default: state <= S_IDLE;
        endcase
    end
end

endmodule
