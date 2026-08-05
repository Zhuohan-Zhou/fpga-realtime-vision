// qr_pattern_gen.v -- procedural demo pattern: 2 axis-aligned QR codes +
// one 20-degree-rotated code on a light-gray background.
//
// This is the hardware-verification substitute for the camera: it streams a
// known multi-code scene into the SAME pixel pipeline (and the same
// binarizer/detector) that the camera will later drive. Module sizes are
// powers of two so the module indexing is pure shifts (no divider).
//
// Layout (480x272):
//   QR A  "DEMO-0"  axis-aligned, 8 px/module, box (16,16) size 232
//   QR B  "DEMO-1"  axis-aligned, 4 px/module, box (270,16) size 116
//   QR C  "DEMO-2"  rotated 20 deg, 2 px/module bitmap, box (330,160) 96x96
// Background: light gray 0xD8 (dark=1 convention: QR modules are black).


module qr_pattern_gen (
    input             clk,
    input             rst_n,
    input             de,
    input      [10:0] px,
    input      [10:0] py,
    output reg  [7:0] pr,
    output reg  [7:0] pg,
    output reg  [7:0] pb,
    output            bin          // 1 = dark; combinational so the frame
                                   // store / detector stay aligned with px/py
);

`include "qr_demo_rom.vh"

    localparam A_X0 = 11'd16, A_Y0 = 11'd16, A_MOD = 3;   // 2^3 = 8 px
    localparam B_X0 = 11'd270, B_Y0 = 11'd16, B_MOD = 2;  // 2^2 = 4 px
    localparam C_X0 = 11'd330, C_Y0 = 11'd160;

    wire [11:0] axd = px - A_X0;
    wire [11:0] ayd = py - A_Y0;
    wire a_in = (px >= A_X0) && (px < A_X0 + 232) &&
                (py >= A_Y0) && (py < A_Y0 + 232);
    wire [4:0] a_row = ayd[A_MOD +: 5];
    wire [4:0] a_col = axd[A_MOD +: 5];
    wire [20:0] a_row_data = a_in && (a_row < 5'd21) ? qr_a_rom(a_row) : 21'd0;
    wire a_bit = a_in && (a_row < 5'd21) && (a_col < 5'd21)
               ? a_row_data[20 - a_col] : 1'b0;

    wire [11:0] bxd = px - B_X0;
    wire [11:0] byd = py - B_Y0;
    wire b_in = (px >= B_X0) && (px < B_X0 + 116) &&
                (py >= B_Y0) && (py < B_Y0 + 116);
    wire [4:0] b_row = byd[B_MOD +: 5];
    wire [4:0] b_col = bxd[B_MOD +: 5];
    wire [20:0] b_row_data = b_in && (b_row < 5'd21) ? qr_b_rom(b_row) : 21'd0;
    wire b_bit = b_in && (b_row < 5'd21) && (b_col < 5'd21)
               ? b_row_data[20 - b_col] : 1'b0;

    wire [11:0] cxd = px - C_X0;
    wire [11:0] cyd = py - C_Y0;
    wire c_in = (px >= C_X0) && (px < C_X0 + 96) &&
                (py >= C_Y0) && (py < C_Y0 + 96);
    wire [6:0] c_row = cyd[6:0];
    wire [6:0] c_col = cxd[6:0];
    wire [95:0] c_row_data = c_in ? qr_rot_rom(c_row) : 96'd0;
    wire c_bit = c_in ? c_row_data[95 - c_col] : 1'b0;

    wire dark = a_bit | b_bit | c_bit;
    assign bin = de & dark;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pr  <= 8'h00;
            pg  <= 8'h00;
            pb  <= 8'h00;
        end
        else begin
            if (dark) begin
                pr <= 8'h00;
                pg <= 8'h00;
                pb <= 8'h00;
            end
            else begin
                pr <= 8'hD8;
                pg <= 8'hD8;
                pb <= 8'hD8;
            end
        end
    end

endmodule
