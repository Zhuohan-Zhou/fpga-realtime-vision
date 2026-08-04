// Exact integer inference core for the trained 100x100 gesture W4A8 model.
//
// Memory-saving transformations are mathematically exact:
//   * Conv1+Pool1 and Conv2+Pool2 are fused, so unpooled maps are never stored.
//   * Conv1 channel 6 is constant 128 and is folded into Conv2 biases.
//   * Pool2 values feed the sparse dense classifier immediately.
//   * Dense zero weights are represented by a per-feature 10-bit mask.
//
// One shared signed multiplier executes Conv2 and nonzero dense products.
// Quartus currently maps this small 9x4 multiply into ALUTs, leaving all 23
// physical 18x18 multipliers free for a later parallel-throughput version.
module qcnn100_core_w4a8 (
    input             clk,
    input             rst_n,
    input             load_en,
    input      [13:0] load_addr,
    input             load_data,
    input             start,
    output reg        busy,
    output reg        done,
    output reg [3:0]  digit_out,
    output reg [3:0]  runner_up_out,
    output reg [25:0] score_margin
);

localparam integer INPUT_W = 100;
localparam integer P1_W = 49;
localparam integer P1_PIXELS = P1_W * P1_W;
localparam integer P2_W = 23;
localparam integer P2_PIXELS = P2_W * P2_W;
localparam integer FLAT_SIZE = 12 * P2_PIXELS;

localparam [4:0]
    S_IDLE       = 5'd0,
    S_C1_REQ     = 5'd1,
    S_C1_WAIT    = 5'd2,
    S_C1_MAC     = 5'd3,
    S_C1_STORE   = 5'd4,
    S_C2_REQ     = 5'd5,
    S_C2_WAIT    = 5'd6,
    S_C2_MAC     = 5'd7,
    S_MASK_REQ   = 5'd8,
    S_MASK_WAIT  = 5'd9,
    S_MASK_LOAD  = 5'd10,
    S_CLASS      = 5'd11,
    S_VALUE_WAIT = 5'd12,
    S_VALUE_MAC  = 5'd13,
    S_ADVANCE    = 5'd14,
    S_ARG_INIT   = 5'd15,
    S_ARG_SCAN   = 5'd16,
    S_ARG_DONE   = 5'd17;
reg [4:0] state;

// Two 1-bit M9Ks. No reset loop: every location is loaded before start.
(* ramstyle = "M9K" *) reg img_mem [0:INPUT_W*INPUT_W-1];
// Seven live channels x 49x49 x UINT8, inferred as seventeen M9Ks.
(* ramstyle = "M9K" *) reg [7:0] p1_mem [0:7*P1_PIXELS-1];

reg [13:0] img_ra;
reg        img_q;
reg [14:0] p1_ra, p1_wa;
reg [7:0]  p1_q, p1_wd;
wire p1_we = (state == S_C1_STORE);

always @(posedge clk) begin
    if (load_en) img_mem[load_addr] <= load_data;
    img_q <= img_mem[img_ra];
    if (p1_we) p1_mem[p1_wa] <= p1_wd;
    p1_q <= p1_mem[p1_ra];
end

reg [2:0] c1_ch;
reg [3:0] c2_ch;
reg [5:0] row, col;
reg [2:0] in_ch;
reg [3:0] tap;
reg [1:0] pool_tap;
reg [7:0] pool_max;
reg signed [19:0] accum;

wire [5:0] c1_weight_addr = c1_ch * 6'd9 + tap;
wire signed [3:0] c1_weight_q;
wire signed [15:0] c1_bias_q;
wire signed [19:0] c2_bias_q;
qcnn100_small_roms u_small_roms (
    .c1_weight_addr(c1_weight_addr),
    .c1_weight_q(c1_weight_q),
    .c1_channel(c1_ch),
    .c1_bias_q(c1_bias_q),
    .c2_channel(c2_ch),
    .c2_bias_q(c2_bias_q)
);

reg [10:0] conv2_weight_addr;
wire signed [3:0] conv2_weight_q;
qcnn100_conv2_weight_rom u_conv2_weights (
    .clk(clk), .addr(conv2_weight_addr), .q(conv2_weight_q)
);

reg [12:0] dense_mask_addr;
wire [9:0] dense_mask_q;
qcnn100_dense_mask_rom u_dense_masks (
    .clk(clk), .addr(dense_mask_addr), .q(dense_mask_q)
);

reg [13:0] dense_value_addr;
wire signed [3:0] dense_value_q;
qcnn100_dense_value_rom u_dense_values (
    .clk(clk), .addr(dense_value_addr), .q(dense_value_q)
);

reg [12:0] feat;
reg [13:0] value_ptr;
reg [9:0] mask_reg;
reg [3:0] digit;
reg [7:0] dense_act;
reg signed [25:0] scores [0:9];
reg signed [25:0] best_score, second_score;
reg [3:0] best_digit, second_digit;
reg [3:0] arg_digit;
integer i;

// One arithmetic multiplier is shared by Conv2 and dense classification.
wire [7:0] shared_act = (state == S_VALUE_MAC) ? dense_act : p1_q;
wire signed [3:0] shared_weight =
    (state == S_VALUE_MAC) ? dense_value_q : conv2_weight_q;
(* multstyle = "dsp" *) wire signed [12:0] shared_product =
    $signed({1'b0, shared_act}) * shared_weight;
wire signed [19:0] conv_mac_total =
    accum + {{7{shared_product[12]}}, shared_product};
wire signed [25:0] dense_product_ext =
    {{13{shared_product[12]}}, shared_product};

wire signed [19:0] c1_term =
    img_q ? {{16{c1_weight_q[3]}}, c1_weight_q} : 20'sd0;
wire signed [19:0] c1_mac_total = accum + c1_term;

function [1:0] tap_y;
    input [3:0] value;
    begin
        if (value < 4'd3) tap_y = 2'd0;
        else if (value < 4'd6) tap_y = 2'd1;
        else tap_y = 2'd2;
    end
endfunction

function [1:0] tap_x;
    input [3:0] value;
    begin
        case (value)
            4'd0, 4'd3, 4'd6: tap_x = 2'd0;
            4'd1, 4'd4, 4'd7: tap_x = 2'd1;
            default: tap_x = 2'd2;
        endcase
    end
endfunction

function [7:0] requant1;
    input signed [19:0] value;
    begin
        if (value <= 0) requant1 = 8'd0;
        else if (value >= 20'sd255) requant1 = 8'd255;
        else requant1 = value[7:0];
    end
endfunction

function [7:0] requant2;
    input signed [19:0] value;
    reg signed [19:0] scaled;
    begin
        scaled = value >>> 3;
        if (scaled <= 0) requant2 = 8'd0;
        else if (scaled >= 20'sd255) requant2 = 8'd255;
        else requant2 = scaled[7:0];
    end
endfunction

wire [7:0] c1_value = requant1(
    c1_mac_total + {{4{c1_bias_q[15]}}, c1_bias_q}
);
wire [7:0] c2_value = requant2(conv_mac_total + c2_bias_q);
wire [7:0] c1_pool_value = (c1_value > pool_max) ? c1_value : pool_max;
wire [7:0] c2_pool_value = (c2_value > pool_max) ? c2_value : pool_max;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state <= S_IDLE;
        busy <= 1'b0;
        done <= 1'b0;
        digit_out <= 0;
        runner_up_out <= 0;
        score_margin <= 0;
        c1_ch <= 0;
        c2_ch <= 0;
        row <= 0;
        col <= 0;
        in_ch <= 0;
        tap <= 0;
        pool_tap <= 0;
        pool_max <= 0;
        accum <= 0;
        img_ra <= 0;
        p1_ra <= 0;
        p1_wa <= 0;
        p1_wd <= 0;
        conv2_weight_addr <= 0;
        dense_mask_addr <= 0;
        dense_value_addr <= 0;
        feat <= 0;
        value_ptr <= 0;
        mask_reg <= 0;
        digit <= 0;
        dense_act <= 0;
        best_score <= -26'sd33554431;
        second_score <= -26'sd33554431;
        best_digit <= 0;
        second_digit <= 0;
        arg_digit <= 0;
        for (i = 0; i < 10; i = i + 1) scores[i] <= 0;
    end else begin
        done <= 1'b0;
        case (state)
            S_IDLE: if (start) begin
                busy <= 1'b1;
                c1_ch <= 0;
                row <= 0;
                col <= 0;
                tap <= 0;
                pool_tap <= 0;
                pool_max <= 0;
                accum <= 0;
                feat <= 0;
                value_ptr <= 0;
                for (i = 0; i < 10; i = i + 1) scores[i] <= 0;
                state <= S_C1_REQ;
            end

            // Four adjacent Conv1 positions are evaluated and max-pooled
            // before one UINT8 value is committed to p1_mem.
            S_C1_REQ: begin
                img_ra <=
                    (row * 2 + pool_tap[1] + tap_y(tap)) * INPUT_W +
                    col * 2 + pool_tap[0] + tap_x(tap);
                state <= S_C1_WAIT;
            end
            S_C1_WAIT: state <= S_C1_MAC;
            S_C1_MAC: begin
                if (tap == 4'd8) begin
                    accum <= 0;
                    tap <= 0;
                    if (pool_tap == 2'd3) begin
                        p1_wa <= c1_ch * P1_PIXELS + row * P1_W + col;
                        p1_wd <= c1_pool_value;
                        pool_tap <= 0;
                        pool_max <= 0;
                        state <= S_C1_STORE;
                    end else begin
                        pool_max <= c1_pool_value;
                        pool_tap <= pool_tap + 1'b1;
                        state <= S_C1_REQ;
                    end
                end else begin
                    accum <= c1_mac_total;
                    tap <= tap + 1'b1;
                    state <= S_C1_REQ;
                end
            end
            S_C1_STORE: begin
                if (col == P1_W-1) begin
                    col <= 0;
                    if (row == P1_W-1) begin
                        row <= 0;
                        if (c1_ch == 3'd6) begin
                            c1_ch <= 0;
                            c2_ch <= 0;
                            in_ch <= 0;
                            tap <= 0;
                            pool_tap <= 0;
                            accum <= 0;
                            state <= S_C2_REQ;
                        end else begin
                            c1_ch <= c1_ch + 1'b1;
                            state <= S_C1_REQ;
                        end
                    end else begin
                        row <= row + 1'b1;
                        state <= S_C1_REQ;
                    end
                end else begin
                    col <= col + 1'b1;
                    state <= S_C1_REQ;
                end
            end

            // Conv2 reads the seven stored input channels. The removed
            // constant channel is already included in c2_bias_q.
            S_C2_REQ: begin
                p1_ra <=
                    in_ch * P1_PIXELS +
                    (row * 2 + pool_tap[1] + tap_y(tap)) * P1_W +
                    col * 2 + pool_tap[0] + tap_x(tap);
                conv2_weight_addr <= c2_ch * 11'd63 + in_ch * 11'd9 + tap;
                state <= S_C2_WAIT;
            end
            S_C2_WAIT: state <= S_C2_MAC;
            S_C2_MAC: begin
                if ((in_ch == 3'd6) && (tap == 4'd8)) begin
                    accum <= 0;
                    in_ch <= 0;
                    tap <= 0;
                    if (pool_tap == 2'd3) begin
                        dense_act <= c2_pool_value;
                        pool_tap <= 0;
                        pool_max <= 0;
                        state <= S_MASK_REQ;
                    end else begin
                        pool_max <= c2_pool_value;
                        pool_tap <= pool_tap + 1'b1;
                        state <= S_C2_REQ;
                    end
                end else begin
                    accum <= conv_mac_total;
                    if (tap == 4'd8) begin
                        tap <= 0;
                        in_ch <= in_ch + 1'b1;
                    end else tap <= tap + 1'b1;
                    state <= S_C2_REQ;
                end
            end

            // Lossless sparse dense evaluation. Mask bits are digit ordered;
            // the value pointer advances only for a set bit.
            S_MASK_REQ: begin
                dense_mask_addr <= feat;
                state <= S_MASK_WAIT;
            end
            S_MASK_WAIT: state <= S_MASK_LOAD;
            S_MASK_LOAD: begin
                mask_reg <= dense_mask_q;
                digit <= 0;
                state <= S_CLASS;
            end
            S_CLASS: begin
                if (mask_reg[digit]) begin
                    dense_value_addr <= value_ptr;
                    state <= S_VALUE_WAIT;
                end else if (digit == 4'd9) begin
                    state <= S_ADVANCE;
                end else begin
                    digit <= digit + 1'b1;
                end
            end
            S_VALUE_WAIT: state <= S_VALUE_MAC;
            S_VALUE_MAC: begin
                scores[digit] <= scores[digit] + dense_product_ext;
                value_ptr <= value_ptr + 1'b1;
                if (digit == 4'd9) begin
                    state <= S_ADVANCE;
                end else begin
                    digit <= digit + 1'b1;
                    state <= S_CLASS;
                end
            end

            S_ADVANCE: begin
                if (feat == FLAT_SIZE-1) begin
                    state <= S_ARG_INIT;
                end else begin
                    feat <= feat + 1'b1;
                    in_ch <= 0;
                    tap <= 0;
                    pool_tap <= 0;
                    pool_max <= 0;
                    accum <= 0;
                    if (col == P2_W-1) begin
                        col <= 0;
                        if (row == P2_W-1) begin
                            row <= 0;
                            c2_ch <= c2_ch + 1'b1;
                        end else row <= row + 1'b1;
                    end else col <= col + 1'b1;
                    state <= S_C2_REQ;
                end
            end

            S_ARG_INIT: begin
                best_score <= scores[0];
                second_score <= -26'sd33554431;
                best_digit <= 0;
                second_digit <= 0;
                arg_digit <= 1;
                state <= S_ARG_SCAN;
            end
            S_ARG_SCAN: begin
                if (scores[arg_digit] > best_score) begin
                    second_score <= best_score;
                    second_digit <= best_digit;
                    best_score <= scores[arg_digit];
                    best_digit <= arg_digit;
                end else if (scores[arg_digit] > second_score) begin
                    second_score <= scores[arg_digit];
                    second_digit <= arg_digit;
                end
                if (arg_digit == 4'd9) state <= S_ARG_DONE;
                else arg_digit <= arg_digit + 1'b1;
            end
            S_ARG_DONE: begin
                digit_out <= best_digit;
                runner_up_out <= second_digit;
                score_margin <= best_score - second_score;
                done <= 1'b1;
                busy <= 1'b0;
                state <= S_IDLE;
            end
            default: state <= S_IDLE;
        endcase
    end
end
endmodule
