// Exact serial integer core for the normalized C8/C12/C16 mixed-precision CNN.
// Conv weights are signed INT8, activations UINT8, and dense weights INT4.
// Conv+pool is fused at every stage; only P1 and P2 feature maps are stored.
module qcnn100_c3_mixed_core (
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

localparam integer P1_W = 49;
localparam integer P1_PIXELS = 2401;
localparam integer P2_W = 23;
localparam integer P2_PIXELS = 529;
localparam integer P3_W = 10;
localparam integer FLAT_SIZE = 1600;

localparam [4:0]
    S_IDLE       = 5'd0,
    S_C1_REQ     = 5'd1,
    S_C1_WAIT    = 5'd2,
    S_C1_MAC     = 5'd3,
    S_C1_STORE   = 5'd4,
    S_C2_REQ     = 5'd5,
    S_C2_WAIT    = 5'd6,
    S_C2_MAC     = 5'd7,
    S_C2_STORE   = 5'd8,
    S_C3_REQ     = 5'd9,
    S_C3_WAIT    = 5'd10,
    S_C3_MAC     = 5'd11,
    S_D_REQ      = 5'd12,
    S_D_WAIT     = 5'd13,
    S_D_MAC      = 5'd14,
    S_D_ADVANCE  = 5'd15,
    S_ARG_INIT   = 5'd16,
    S_ARG_SCAN   = 5'd17,
    S_ARG_DONE   = 5'd18;
reg [4:0] state;

(* ramstyle = "M9K" *) reg img_mem [0:9999];
(* ramstyle = "M9K" *) reg [7:0] p1_mem [0:19207];
(* ramstyle = "M9K" *) reg [7:0] p2_mem [0:6347];

reg [13:0] img_ra;
reg img_q;
reg [14:0] p1_ra, p1_wa;
reg [7:0] p1_q, p1_wd;
reg [12:0] p2_ra, p2_wa;
reg [7:0] p2_q, p2_wd;
wire p1_we = (state == S_C1_STORE);
wire p2_we = (state == S_C2_STORE);

always @(posedge clk) begin
    if (load_en) img_mem[load_addr] <= load_data;
    img_q <= img_mem[img_ra];
    if (p1_we) p1_mem[p1_wa] <= p1_wd;
    p1_q <= p1_mem[p1_ra];
    if (p2_we) p2_mem[p2_wa] <= p2_wd;
    p2_q <= p2_mem[p2_ra];
end

reg [2:0] c1_ch;
reg [3:0] c2_ch, c3_ch;
reg [5:0] row, col;
reg [3:0] in_ch;
reg [3:0] tap;
reg [1:0] pool_tap;
reg [7:0] pool_max;
reg signed [24:0] accum;

reg [11:0] conv_weight_addr;
wire signed [7:0] conv_weight_q;
qcnn100_c3_conv_weight_rom u_conv_weights (
    .clk(clk), .addr(conv_weight_addr), .q(conv_weight_q)
);

reg [13:0] dense_weight_addr;
wire signed [3:0] dense_weight_q;
qcnn100_c3_dense_weight_rom u_dense_weights (
    .clk(clk), .addr(dense_weight_addr), .q(dense_weight_q)
);

wire [1:0] bias_stage =
    ((state >= S_C1_REQ) && (state <= S_C1_STORE)) ? 2'd1 :
    ((state >= S_C2_REQ) && (state <= S_C2_STORE)) ? 2'd2 : 2'd3;
wire [3:0] bias_channel =
    (bias_stage == 2'd1) ? {1'b0, c1_ch} :
    (bias_stage == 2'd2) ? c2_ch : c3_ch;
wire signed [31:0] conv_bias_q;
qcnn100_c3_bias_rom u_biases (
    .stage(bias_stage), .channel(bias_channel), .bias_q(conv_bias_q)
);

reg [10:0] feat;
reg [3:0] digit;
reg [7:0] dense_act;
reg signed [25:0] scores [0:9];
reg signed [25:0] best_score, second_score;
reg [3:0] best_digit, second_digit, arg_digit;
integer i;

wire [7:0] shared_act =
    (state == S_D_MAC) ? dense_act :
    (state == S_C2_MAC) ? p1_q : p2_q;
wire signed [7:0] shared_weight =
    (state == S_D_MAC) ? {{4{dense_weight_q[3]}}, dense_weight_q} : conv_weight_q;
(* multstyle = "dsp" *) wire signed [16:0] shared_product =
    $signed({1'b0, shared_act}) * shared_weight;
wire signed [24:0] product_ext = {{8{shared_product[16]}}, shared_product};
wire signed [24:0] conv_mac_total = accum + product_ext;
wire signed [25:0] dense_product_ext = {{9{shared_product[16]}}, shared_product};

wire signed [24:0] c1_term =
    img_q ? {{17{conv_weight_q[7]}}, conv_weight_q} : 25'sd0;
wire signed [24:0] c1_mac_total = accum + c1_term;
wire signed [31:0] c1_with_bias = {{7{c1_mac_total[24]}}, c1_mac_total} + conv_bias_q;
wire signed [31:0] c23_with_bias = {{7{conv_mac_total[24]}}, conv_mac_total} + conv_bias_q;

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

function [7:0] clip_shift3;
    input signed [31:0] value;
    reg signed [31:0] scaled;
    begin
        scaled = value >>> 3;
        if (scaled <= 0) clip_shift3 = 0;
        else if (scaled >= 32'sd255) clip_shift3 = 8'd255;
        else clip_shift3 = scaled[7:0];
    end
endfunction

function [7:0] clip_shift9;
    input signed [31:0] value;
    reg signed [31:0] scaled;
    begin
        scaled = value >>> 9;
        if (scaled <= 0) clip_shift9 = 0;
        else if (scaled >= 32'sd255) clip_shift9 = 8'd255;
        else clip_shift9 = scaled[7:0];
    end
endfunction

function [7:0] clip_shift10;
    input signed [31:0] value;
    reg signed [31:0] scaled;
    begin
        scaled = value >>> 10;
        if (scaled <= 0) clip_shift10 = 0;
        else if (scaled >= 32'sd255) clip_shift10 = 8'd255;
        else clip_shift10 = scaled[7:0];
    end
endfunction

wire [7:0] c1_value = clip_shift3(c1_with_bias);
wire [7:0] c2_value = clip_shift9(c23_with_bias);
wire [7:0] c3_value = clip_shift10(c23_with_bias);
wire [7:0] c1_pool_value = (c1_value > pool_max) ? c1_value : pool_max;
wire [7:0] c2_pool_value = (c2_value > pool_max) ? c2_value : pool_max;
wire [7:0] c3_pool_value = (c3_value > pool_max) ? c3_value : pool_max;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state <= S_IDLE;
        busy <= 0; done <= 0;
        digit_out <= 0; runner_up_out <= 0; score_margin <= 0;
        c1_ch <= 0; c2_ch <= 0; c3_ch <= 0;
        row <= 0; col <= 0; in_ch <= 0; tap <= 0; pool_tap <= 0;
        pool_max <= 0; accum <= 0;
        img_ra <= 0; p1_ra <= 0; p1_wa <= 0; p1_wd <= 0;
        p2_ra <= 0; p2_wa <= 0; p2_wd <= 0;
        conv_weight_addr <= 0; dense_weight_addr <= 0;
        feat <= 0; digit <= 0; dense_act <= 0;
        best_score <= -26'sd33554431; second_score <= -26'sd33554431;
        best_digit <= 0; second_digit <= 0; arg_digit <= 0;
        for (i = 0; i < 10; i = i + 1) scores[i] <= 0;
    end else begin
        done <= 1'b0;
        case (state)
            S_IDLE: if (start) begin
                busy <= 1'b1;
                c1_ch <= 0; row <= 0; col <= 0; in_ch <= 0; tap <= 0;
                pool_tap <= 0; pool_max <= 0; accum <= 0;
                feat <= 0; digit <= 0;
                for (i = 0; i < 10; i = i + 1) scores[i] <= 0;
                state <= S_C1_REQ;
            end

            S_C1_REQ: begin
                img_ra <=
                    (row * 2 + pool_tap[1] + tap_y(tap)) * 100 +
                    col * 2 + pool_tap[0] + tap_x(tap);
                conv_weight_addr <= c1_ch * 12'd9 + tap;
                state <= S_C1_WAIT;
            end
            S_C1_WAIT: state <= S_C1_MAC;
            S_C1_MAC: begin
                if (tap == 4'd8) begin
                    accum <= 0; tap <= 0;
                    if (pool_tap == 2'd3) begin
                        p1_wa <= c1_ch * P1_PIXELS + row * P1_W + col;
                        p1_wd <= c1_pool_value;
                        pool_tap <= 0; pool_max <= 0;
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
                        if (c1_ch == 3'd7) begin
                            c2_ch <= 0; in_ch <= 0; tap <= 0;
                            state <= S_C2_REQ;
                        end else begin
                            c1_ch <= c1_ch + 1'b1;
                            state <= S_C1_REQ;
                        end
                    end else begin row <= row + 1'b1; state <= S_C1_REQ; end
                end else begin col <= col + 1'b1; state <= S_C1_REQ; end
            end

            S_C2_REQ: begin
                p1_ra <=
                    in_ch * P1_PIXELS +
                    (row * 2 + pool_tap[1] + tap_y(tap)) * P1_W +
                    col * 2 + pool_tap[0] + tap_x(tap);
                conv_weight_addr <= 12'd72 + c2_ch * 12'd72 + in_ch * 12'd9 + tap;
                state <= S_C2_WAIT;
            end
            S_C2_WAIT: state <= S_C2_MAC;
            S_C2_MAC: begin
                if ((in_ch == 4'd7) && (tap == 4'd8)) begin
                    accum <= 0; in_ch <= 0; tap <= 0;
                    if (pool_tap == 2'd3) begin
                        p2_wa <= c2_ch * P2_PIXELS + row * P2_W + col;
                        p2_wd <= c2_pool_value;
                        pool_tap <= 0; pool_max <= 0;
                        state <= S_C2_STORE;
                    end else begin
                        pool_max <= c2_pool_value;
                        pool_tap <= pool_tap + 1'b1;
                        state <= S_C2_REQ;
                    end
                end else begin
                    accum <= conv_mac_total;
                    if (tap == 4'd8) begin tap <= 0; in_ch <= in_ch + 1'b1; end
                    else tap <= tap + 1'b1;
                    state <= S_C2_REQ;
                end
            end
            S_C2_STORE: begin
                if (col == P2_W-1) begin
                    col <= 0;
                    if (row == P2_W-1) begin
                        row <= 0;
                        if (c2_ch == 4'd11) begin
                            c3_ch <= 0; in_ch <= 0; tap <= 0;
                            feat <= 0;
                            state <= S_C3_REQ;
                        end else begin
                            c2_ch <= c2_ch + 1'b1;
                            state <= S_C2_REQ;
                        end
                    end else begin row <= row + 1'b1; state <= S_C2_REQ; end
                end else begin col <= col + 1'b1; state <= S_C2_REQ; end
            end

            S_C3_REQ: begin
                p2_ra <=
                    in_ch * P2_PIXELS +
                    (row * 2 + pool_tap[1] + tap_y(tap)) * P2_W +
                    col * 2 + pool_tap[0] + tap_x(tap);
                conv_weight_addr <= 12'd936 + c3_ch * 12'd108 + in_ch * 12'd9 + tap;
                state <= S_C3_WAIT;
            end
            S_C3_WAIT: state <= S_C3_MAC;
            S_C3_MAC: begin
                if ((in_ch == 4'd11) && (tap == 4'd8)) begin
                    accum <= 0; in_ch <= 0; tap <= 0;
                    if (pool_tap == 2'd3) begin
                        dense_act <= c3_pool_value;
                        pool_tap <= 0; pool_max <= 0; digit <= 0;
                        state <= S_D_REQ;
                    end else begin
                        pool_max <= c3_pool_value;
                        pool_tap <= pool_tap + 1'b1;
                        state <= S_C3_REQ;
                    end
                end else begin
                    accum <= conv_mac_total;
                    if (tap == 4'd8) begin tap <= 0; in_ch <= in_ch + 1'b1; end
                    else tap <= tap + 1'b1;
                    state <= S_C3_REQ;
                end
            end

            S_D_REQ: begin
                dense_weight_addr <= feat * 14'd10 + digit;
                state <= S_D_WAIT;
            end
            S_D_WAIT: state <= S_D_MAC;
            S_D_MAC: begin
                scores[digit] <= scores[digit] + dense_product_ext;
                if (digit == 4'd9) state <= S_D_ADVANCE;
                else begin digit <= digit + 1'b1; state <= S_D_REQ; end
            end
            S_D_ADVANCE: begin
                if (feat == FLAT_SIZE-1) state <= S_ARG_INIT;
                else begin
                    feat <= feat + 1'b1;
                    digit <= 0; in_ch <= 0; tap <= 0;
                    pool_tap <= 0; pool_max <= 0; accum <= 0;
                    if (col == P3_W-1) begin
                        col <= 0;
                        if (row == P3_W-1) begin row <= 0; c3_ch <= c3_ch + 1'b1; end
                        else row <= row + 1'b1;
                    end else col <= col + 1'b1;
                    state <= S_C3_REQ;
                end
            end

            S_ARG_INIT: begin
                best_score <= scores[0]; second_score <= -26'sd33554431;
                best_digit <= 0; second_digit <= 0; arg_digit <= 1;
                state <= S_ARG_SCAN;
            end
            S_ARG_SCAN: begin
                if (scores[arg_digit] > best_score) begin
                    second_score <= best_score; second_digit <= best_digit;
                    best_score <= scores[arg_digit]; best_digit <= arg_digit;
                end else if (scores[arg_digit] > second_score) begin
                    second_score <= scores[arg_digit]; second_digit <= arg_digit;
                end
                if (arg_digit == 4'd9) state <= S_ARG_DONE;
                else arg_digit <= arg_digit + 1'b1;
            end
            S_ARG_DONE: begin
                digit_out <= best_digit;
                runner_up_out <= second_digit;
                score_margin <= best_score - second_score;
                done <= 1'b1; busy <= 1'b0; state <= S_IDLE;
            end
            default: state <= S_IDLE;
        endcase
    end
end
endmodule
