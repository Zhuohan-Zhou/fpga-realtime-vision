// Calibrated W4A4 inference core.  Weights and calibration parameters share
// one MIF/ROM; one signed multiply is issued at a time.  Memories use synchronous
// reads and explicit M9K hints: never change them to async vector indexing.
module qcnn_core (
    input             clk,
    input             rst_n,
    input             load_en,
    input      [11:0] load_addr,   // 0..3135
    input      [3:0]  load_data,   // unsigned coverage feature, 0..15
    input             start,
    output reg        busy,
    output reg        done,
    output reg [3:0]  digit_out,
    output reg [3:0]  runner_up_out,
    // Integer logit margin: best class score minus runner-up score.
    // Larger means the classifier separated its two strongest hypotheses.
    output reg [19:0] score_margin
);

localparam [4:0] S_CFG_REQ=0, S_CFG_WAIT=1, S_CFG_LOAD=2, S_CFG_ERROR=3,
                 S_IDLE=4,
                 S_C1_REQ=5, S_C1_WAIT=6, S_C1_MAC=7, S_C1_QUANT=8, S_C1_STORE=9,
                 S_P1_REQ=10, S_P1_WAIT=11, S_P1_MAC=12, S_P1_STORE=13,
                 S_C2_REQ=14, S_C2_WAIT=15, S_C2_MAC=16, S_C2_QUANT=17, S_C2_STORE=18,
                 S_P2_REQ=19, S_P2_WAIT=20, S_P2_MAC=21, S_P2_STORE=22,
                 S_D_REQ=23, S_D_WAIT=24, S_D_MAC=25,
                 S_BIAS_REQ=26, S_BIAS_WAIT=27, S_BIAS_LOAD=28, S_DONE=29;
reg [4:0] state;

localparam [12:0] PARAM_BASE = 13'd4554;
localparam [1:0] BIAS_C1=0, BIAS_C2=1, BIAS_DENSE=2;

// 56x56 camera input: 224x224 ROI is partitioned into 4x4 coverage cells.
// Keep these dimensions together; they are also the training/export contract.
localparam integer INPUT_W   = 56;
localparam integer C1_W      = 54;
localparam integer P1_W      = 27;
localparam integer C2_W      = 25;
localparam integer P2_W      = 12;
localparam integer C1_PIXELS = C1_W * C1_W;
localparam integer P1_PIXELS = P1_W * P1_W;
localparam integer C2_PIXELS = C2_W * C2_W;
localparam integer P2_PIXELS = P2_W * P2_W;
localparam integer FLAT_SIZE = 12 * P2_PIXELS;
// The most-negative representable signed 20-bit value is written as a legal
// literal (rather than -20'sd524288, whose positive magnitude overflows).
localparam signed [19:0] SCORE_NEG_INF = -20'sd524287;

// These depths exactly match the quantized model.  No reset loop is used so
// Quartus can infer M9K blocks; every location is overwritten before read.
(* ramstyle = "M9K" *) reg [3:0] img_mem [0:INPUT_W*INPUT_W-1];
(* ramstyle = "M9K" *) reg [3:0] a1_mem  [0:8*C1_PIXELS-1];
(* ramstyle = "M9K" *) reg [3:0] p1_mem  [0:8*P1_PIXELS-1];
(* ramstyle = "M9K" *) reg [3:0] a2_mem  [0:12*C2_PIXELS-1];
(* ramstyle = "M9K" *) reg [3:0] p2_mem  [0:FLAT_SIZE-1];

reg [15:0] img_ra, img_wa, a1_ra, a1_wa, p1_ra, p1_wa, a2_ra, a2_wa, p2_ra, p2_wa;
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

reg [3:0] out_ch, in_ch, tap, digit;
reg [14:0] weight_addr;
wire signed [3:0] weight_q;
wire param_en = (state == S_CFG_REQ) || (state == S_CFG_WAIT) || (state == S_CFG_LOAD) ||
                (state == S_BIAS_REQ) || (state == S_BIAS_WAIT) || (state == S_BIAS_LOAD);
reg [2:0] cfg_index;
reg [1:0] bias_kind;
wire [12:0] param_addr = (state == S_CFG_REQ || state == S_CFG_WAIT || state == S_CFG_LOAD) ?
                         PARAM_BASE + cfg_index :
                         (bias_kind == BIAS_C1) ? 13'd4561 + out_ch :
                         (bias_kind == BIAS_C2) ? 13'd4569 + out_ch : 13'd4581 + digit;
wire [15:0] param_q;
qcnn_weight_rom u_weights (
    .clk(clk), .addr(weight_addr), .q(weight_q),
    .param_en(param_en), .param_addr(param_addr), .param_q(param_q)
);

reg [5:0] row, col;
reg [10:0] feat;
reg [1:0] pool_tap;
reg [3:0] pool_max;
reg signed [19:0] accum, best_score, second_score;
reg signed [19:0] active_bias;
reg signed [17:0] rq1_mult, rq2_mult, requant_value;
reg [5:0] rq1_shift, rq2_shift;
reg [3:0] best_digit, second_digit;
wire [3:0] act_q = (state == S_C1_MAC) ? img_q :
                   (state == S_P1_MAC) ? a1_q :
                   (state == S_C2_MAC) ? p1_q :
                   (state == S_P2_MAC) ? a2_q : p2_q;
wire quant_cycle = (state == S_C1_QUANT) || (state == S_C2_QUANT);
wire signed [17:0] dsp_a = quant_cycle ? requant_value : $signed({14'd0, act_q});
wire signed [17:0] dsp_b = quant_cycle ?
                         ((state == S_C1_QUANT) ? rq1_mult : rq2_mult) :
                         {{14{weight_q[3]}}, weight_q};
// MAC and requantization are on different cycles, so one DSP serves both.
(* multstyle = "dsp" *) wire signed [35:0] dsp_product = dsp_a * dsp_b;
wire signed [8:0] product = dsp_product[8:0];
wire signed [19:0] mac_total = accum + product;
wire signed [19:0] adjusted_total = mac_total + active_bias;
wire [5:0] quant_shift = (state == S_C1_QUANT) ? rq1_shift : rq2_shift;
// Half-up rounded right shift: (product >> shift) + guard bit.
wire signed [35:0] quant_pre = dsp_product >>> (quant_shift - 1'b1);
wire signed [35:0] quant_rounded = (quant_pre >>> 1) + quant_pre[0];
wire [3:0] quant_u4 = (requant_value <= 0) ? 4'd0 :
                      (quant_rounded >= 15) ? 4'd15 : quant_rounded[3:0];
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
        state <= S_CFG_REQ; busy <= 1'b0; done <= 1'b0; digit_out <= 4'd0; runner_up_out <= 4'd0; score_margin <= 0;
        out_ch <= 0; in_ch <= 0; row <= 0; col <= 0; tap <= 0; digit <= 0; feat <= 0;
        pool_tap <= 0; pool_max <= 0; accum <= 0;
        best_score <= SCORE_NEG_INF; second_score <= SCORE_NEG_INF; best_digit <= 0; second_digit <= 0;
        img_ra <= 0; a1_ra <= 0; p1_ra <= 0; a2_ra <= 0; p2_ra <= 0; weight_addr <= 0;
        cfg_index <= 0; bias_kind <= BIAS_C1; active_bias <= 0;
        rq1_mult <= 0; rq2_mult <= 0; rq1_shift <= 1; rq2_shift <= 1; requant_value <= 0;
    end else begin
        done <= 1'b0;
        case (state)
            // Load the shared MIF header and requantization parameters once.
            S_CFG_REQ: state <= S_CFG_WAIT;
            S_CFG_WAIT: state <= S_CFG_LOAD;
            S_CFG_LOAD: begin
                case (cfg_index)
                    3'd0: begin
                        if (param_q != 16'h5143) state <= S_CFG_ERROR;
                        else begin cfg_index <= 1; state <= S_CFG_REQ; end
                    end
                    3'd1: begin
                        if (param_q != 16'h0404) state <= S_CFG_ERROR;
                        else begin cfg_index <= 2; state <= S_CFG_REQ; end
                    end
                    3'd2: begin rq1_mult[15:0] <= param_q; cfg_index <= 3; state <= S_CFG_REQ; end
                    3'd3: begin rq1_mult[17:16] <= param_q[1:0]; cfg_index <= 4; state <= S_CFG_REQ; end
                    3'd4: begin rq2_mult[15:0] <= param_q; cfg_index <= 5; state <= S_CFG_REQ; end
                    3'd5: begin rq2_mult[17:16] <= param_q[1:0]; cfg_index <= 6; state <= S_CFG_REQ; end
                    default: begin rq1_shift <= param_q[5:0]; rq2_shift <= param_q[11:6]; state <= S_IDLE; end
                endcase
            end
            S_CFG_ERROR: state <= S_CFG_ERROR;

            S_IDLE: if (start) begin
                busy <= 1'b1; out_ch <= 0; row <= 0; col <= 0; tap <= 0; accum <= 0;
                bias_kind <= BIAS_C1; state <= S_BIAS_REQ;
            end

            // Only the currently active channel bias is kept in a register.
            S_BIAS_REQ: state <= S_BIAS_WAIT;
            S_BIAS_WAIT: state <= S_BIAS_LOAD;
            S_BIAS_LOAD: begin
                active_bias <= {{4{param_q[15]}}, param_q};
                case (bias_kind)
                    BIAS_C1: state <= S_C1_REQ;
                    BIAS_C2: state <= S_C2_REQ;
                    default: state <= S_D_REQ;
                endcase
            end

            // Conv1: output index = channel*C1_PIXELS + row*C1_W + col.
            S_C1_REQ: begin
                img_ra <= (row + tap_y(tap)) * INPUT_W + col + tap_x(tap);
                weight_addr <= out_ch * 9 + tap;
                state <= S_C1_WAIT;
            end
            S_C1_WAIT: state <= S_C1_MAC;
            S_C1_MAC: begin
                if (tap == 4'd8) begin
                    requant_value <= adjusted_total[17:0];
                    state <= S_C1_QUANT;
                end else begin accum <= mac_total; tap <= tap + 1'b1; state <= S_C1_REQ; end
            end
            S_C1_QUANT: begin
                a1_wa <= out_ch * C1_PIXELS + row * C1_W + col;
                a1_wd <= quant_u4;
                state <= S_C1_STORE;
            end
            S_C1_STORE: begin
                accum <= 0; tap <= 0;
                if (col == C1_W-1) begin col <= 0; if (row == C1_W-1) begin row <= 0; if (out_ch == 7) begin out_ch <= 0; pool_tap <= 0; pool_max <= 0; state <= S_P1_REQ; end else begin out_ch <= out_ch + 1'b1; bias_kind <= BIAS_C1; state <= S_BIAS_REQ; end end else begin row <= row + 1'b1; state <= S_C1_REQ; end end
                else begin col <= col + 1'b1; state <= S_C1_REQ; end
            end

            // Pool1: four values from each 2x2 Conv1 window.
            S_P1_REQ: begin a1_ra <= out_ch * C1_PIXELS + (row * 2 + pool_tap[1]) * C1_W + col * 2 + pool_tap[0]; state <= S_P1_WAIT; end
            S_P1_WAIT: state <= S_P1_MAC;
            S_P1_MAC: begin
                if (pool_tap == 3) begin p1_wa <= out_ch * P1_PIXELS + row * P1_W + col; p1_wd <= (a1_q > pool_max) ? a1_q : pool_max; state <= S_P1_STORE; end
                else begin if (a1_q > pool_max) pool_max <= a1_q; pool_tap <= pool_tap + 1'b1; state <= S_P1_REQ; end
            end
            S_P1_STORE: begin
                pool_tap <= 0; pool_max <= 0;
                if (col == P1_W-1) begin col <= 0; if (row == P1_W-1) begin row <= 0; if (out_ch == 7) begin out_ch <= 0; in_ch <= 0; tap <= 0; accum <= 0; bias_kind <= BIAS_C2; state <= S_BIAS_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_P1_REQ; end end else begin row <= row + 1'b1; state <= S_P1_REQ; end end
                else begin col <= col + 1'b1; state <= S_P1_REQ; end
            end

            // Conv2: 12 output channels, 8 input channels, 3x3 taps.
            S_C2_REQ: begin
                p1_ra <= in_ch * P1_PIXELS + (row + tap_y(tap)) * P1_W + col + tap_x(tap);
                weight_addr <= 12'd72 + out_ch * 72 + in_ch * 9 + tap;
                state <= S_C2_WAIT;
            end
            S_C2_WAIT: state <= S_C2_MAC;
            S_C2_MAC: begin
                if ((in_ch == 7) && (tap == 8)) begin requant_value <= adjusted_total[17:0]; state <= S_C2_QUANT; end
                else begin
                    accum <= mac_total;
                    if (tap == 8) begin tap <= 0; in_ch <= in_ch + 1'b1; end else tap <= tap + 1'b1;
                    state <= S_C2_REQ;
                end
            end
            S_C2_QUANT: begin
                a2_wa <= out_ch * C2_PIXELS + row * C2_W + col;
                a2_wd <= quant_u4;
                state <= S_C2_STORE;
            end
            S_C2_STORE: begin
                accum <= 0; in_ch <= 0; tap <= 0;
                if (col == C2_W-1) begin col <= 0; if (row == C2_W-1) begin row <= 0; if (out_ch == 11) begin out_ch <= 0; pool_tap <= 0; pool_max <= 0; state <= S_P2_REQ; end else begin out_ch <= out_ch + 1'b1; bias_kind <= BIAS_C2; state <= S_BIAS_REQ; end end else begin row <= row + 1'b1; state <= S_C2_REQ; end end
                else begin col <= col + 1'b1; state <= S_C2_REQ; end
            end

            S_P2_REQ: begin a2_ra <= out_ch * C2_PIXELS + (row * 2 + pool_tap[1]) * C2_W + col * 2 + pool_tap[0]; state <= S_P2_WAIT; end
            S_P2_WAIT: state <= S_P2_MAC;
            S_P2_MAC: begin
                if (pool_tap == 3) begin p2_wa <= out_ch * P2_PIXELS + row * P2_W + col; p2_wd <= (a2_q > pool_max) ? a2_q : pool_max; state <= S_P2_STORE; end
                else begin if (a2_q > pool_max) pool_max <= a2_q; pool_tap <= pool_tap + 1'b1; state <= S_P2_REQ; end
            end
            S_P2_STORE: begin
                pool_tap <= 0; pool_max <= 0;
                if (col == P2_W-1) begin col <= 0; if (row == P2_W-1) begin row <= 0; if (out_ch == 11) begin digit <= 0; feat <= 0; accum <= 0; best_score <= SCORE_NEG_INF; second_score <= SCORE_NEG_INF; best_digit <= 0; second_digit <= 0; bias_kind <= BIAS_DENSE; state <= S_BIAS_REQ; end else begin out_ch <= out_ch + 1'b1; state <= S_P2_REQ; end end else begin row <= row + 1'b1; state <= S_P2_REQ; end end
                else begin col <= col + 1'b1; state <= S_P2_REQ; end
            end

            // Dense weights start at 72+864 and are laid out digit-major.
            S_D_REQ: begin p2_ra <= feat; weight_addr <= 15'd936 + digit * FLAT_SIZE + feat; state <= S_D_WAIT; end
            S_D_WAIT: state <= S_D_MAC;
            S_D_MAC: begin
                if (feat == FLAT_SIZE-1) begin
                    // Keep both largest logits.  This is a true confidence
                    // signal for argmax classification: absolute logit size
                    // is not useful, but the top-1/top-2 separation is.
                    if ((mac_total + active_bias) > best_score) begin
                        second_score <= best_score;
                        second_digit <= best_digit;
                        best_score <= mac_total + active_bias;
                        best_digit <= digit;
                    end else if ((mac_total + active_bias) > second_score) begin
                        second_score <= mac_total + active_bias;
                        second_digit <= digit;
                    end
                    accum <= 0; feat <= 0;
                    if (digit == 9) state <= S_DONE;
                    else begin digit <= digit + 1'b1; bias_kind <= BIAS_DENSE; state <= S_BIAS_REQ; end
                end else begin accum <= mac_total; feat <= feat + 1'b1; state <= S_D_REQ; end
            end
            S_DONE: begin
                digit_out <= best_digit;
                runner_up_out <= second_digit;
                score_margin <= best_score - second_score;
                done <= 1'b1; busy <= 1'b0; state <= S_IDLE;
            end
            default: state <= S_CFG_ERROR;
        endcase
    end
end

endmodule
