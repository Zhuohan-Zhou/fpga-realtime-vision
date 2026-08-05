// qr_rectify.v -- incremental fixed-point bilinear rectification + 2x2
// majority sampling, mirroring qr_lib.rectify.
//
// Maps an OSZ x OSZ output square (the code plus `quiet` modules of quiet
// zone per side) back into the source frame via the quad's bilinear map:
//
//   module coord m(ox,oy) = -quiet + (ox+0.5)*span/OSZ
//   source = TL + uy*t + ux*s        (t,s in modules, ux/uy px per module)
//
// with ux = (TR-TL)/14, uy = (BL-TL)/14 (finder centers are 14 modules
// apart for v1) and span = 21 + 2*quiet = 29 for v1.
//
// Fixed point: coordinates in FRAC=10 fractional bits, per-quad px/module
// vectors in 8.8. Per output row: 4 multiply-shifts (rowA/rowB); per output
// pixel: 2 multiply-shifts (X,Y) + 4 single-bit frame reads for the 2x2
// majority. No per-pixel division, no matrix inverse.

module qr_rectify #(
    parameter H_PIX  = 480,
    parameter V_PIX  = 272,
    parameter AW     = 17,
    parameter OSZ    = 128,
    parameter QUIET  = 4,
    parameter FRAC   = 10
)(
    input             clk,
    input             rst_n,

    input             start,
    input  signed [11:0] tl_x, tl_y,
    input  signed [11:0] tr_x, tr_y,
    input  signed [11:0] bl_x, bl_y,

    // frame RAM read port
    output reg  [AW-1:0] raddr,
    input              rdata,

    // rectified buffer write port
    output reg         rect_we,
    output reg  [13:0] rect_addr,      // OSZ*OSZ bits
    output reg         rect_data,

    output reg         busy,
    output reg         done            // 1-cycle pulse
);

    localparam LEG  = 14;              // finder centers are 14 modules apart
    localparam SPAN = 21 + 2 * QUIET;  // v1 code + quiet zones
    // per-module step of the output scan, in FRAC units
    localparam STEP = (SPAN * (1 << FRAC)) / (OSZ * LEG);
    // t start = -7.5/14 modules (quiet 4 + 3.5 to finder center), FRAC units
    localparam T0   = -((15 * (1 << FRAC)) / 28);

    localparam S_IDLE  = 3'd0;
    localparam S_CONST = 3'd1;
    localparam S_ROW   = 3'd2;
    localparam S_PIX   = 3'd3;
    localparam S_READ  = 3'd4;
    localparam S_WRITE = 3'd5;
    localparam S_DONE  = 3'd6;

    reg [2:0] state;
    reg [7:0] ox, oy;
    reg [3:0] rd_cnt;

    // per-quad px/module vectors in 8.8: (delta_px << 8) / 14
    reg signed [19:0] ux_x, ux_y, uy_x, uy_y;
    reg signed [23:0] t_fx;             // t in FRAC units
    reg signed [23:0] row_ax, row_ay, row_bx, row_by;   // 10.10 px
    reg signed [23:0] s_fx;
    reg signed [23:0] sx, sy;           // 10.10 source coords
    reg signed [23:0] ix, iy;           // integer floor coords
    reg        [3:0]  acc;

    // 8.8 = delta * 4681 / 256 ; delta up to ~500 px
    wire signed [23:0] ux_x_raw = (tr_x - tl_x) * 24'sd4681;
    wire signed [23:0] ux_y_raw = (tr_y - tl_y) * 24'sd4681;
    wire signed [23:0] uy_x_raw = (bl_x - tl_x) * 24'sd4681;
    wire signed [23:0] uy_y_raw = (bl_y - tl_y) * 24'sd4681;

    function [AW-1:0] addr;
        input signed [23:0] x;
        input signed [23:0] y;
        begin
            addr = (y[11:0] * H_PIX) + x[11:0];
        end
    endfunction

    function in_frame;
        input signed [23:0] x;
        input signed [23:0] y;
        begin
            in_frame = (x >= 0) && (x < H_PIX) && (y >= 0) && (y < V_PIX);
        end
    endfunction

    function signed [23:0] clampx;
        input signed [23:0] v;
        begin
            clampx = (v < 0) ? 24'sd0 : ((v >= H_PIX) ? (H_PIX - 1) : v);
        end
    endfunction

    function signed [23:0] clampy;
        input signed [23:0] v;
        begin
            clampy = (v < 0) ? 24'sd0 : ((v >= V_PIX) ? (V_PIX - 1) : v);
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            busy      <= 1'b0;
            done      <= 1'b0;
            rect_we   <= 1'b0;
            rect_addr <= 14'd0;
            rect_data <= 1'b0;
            ox        <= 8'd0;
            oy        <= 8'd0;
            rd_cnt    <= 4'd0;
            raddr     <= {AW{1'b0}};
            acc       <= 4'd0;
        end
        else begin
            done    <= 1'b0;
            rect_we <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (start) begin
                        busy  <= 1'b1;
                        ox    <= 8'd0;
                        oy    <= 8'd0;
                        state <= S_CONST;
                    end
                end

                S_CONST: begin
                    ux_x  <= ux_x_raw >> 8;
                    ux_y  <= ux_y_raw >> 8;
                    uy_x  <= uy_x_raw >> 8;
                    uy_y  <= uy_y_raw >> 8;
                    t_fx  <= T0;
                    state <= S_ROW;
                end

                S_ROW: begin
                    if (oy < OSZ) begin
                        row_ax <= (tl_x << FRAC) + ((uy_x * t_fx) >> 8);
                        row_ay <= (tl_y << FRAC) + ((uy_y * t_fx) >> 8);
                        row_bx <= (tr_x << FRAC) + ((uy_x * t_fx) >> 8);
                        row_by <= (tr_y << FRAC) + ((uy_y * t_fx) >> 8);
                        s_fx   <= T0;
                        ox     <= 8'd0;
                        state  <= S_PIX;
                    end
                    else begin
                        state <= S_DONE;
                    end
                end

                S_PIX: begin
                    if (ox < OSZ) begin
                        // X = rowA + ux*s ; Y = rowAy + uy*s
                        // product is (8.8)*(10.10)=18.18 -> >>8 = 10.10
                        sx     <= row_ax + ((ux_x * s_fx) >> 8);
                        sy     <= row_ay + ((uy_y * s_fx) >> 8);
                        s_fx   <= s_fx + STEP;
                        acc    <= 4'd0;
                        rd_cnt <= 4'd0;
                        state  <= S_READ;
                    end
                    else begin
                        oy   <= oy + 1'b1;
                        t_fx <= t_fx + STEP;
                        state<= S_ROW;
                    end
                end

                S_READ: begin
                    ix <= sx >> FRAC;
                    iy <= sy >> FRAC;
                    case (rd_cnt)
                        4'd0: begin
                            raddr  <= addr(clampx(sx >> FRAC),
                                           clampy(sy >> FRAC));
                            rd_cnt <= 4'd1;
                        end
                        4'd1: begin
                            if (in_frame(ix, iy)) acc <= acc + rdata;
                            raddr  <= addr(clampx((sx >> FRAC) + 24'sd1),
                                           clampy(sy >> FRAC));
                            rd_cnt <= 4'd2;
                        end
                        4'd2: begin
                            if (in_frame(ix + 1, iy)) acc <= acc + rdata;
                            raddr  <= addr(clampx(sx >> FRAC),
                                           clampy((sy >> FRAC) + 24'sd1));
                            rd_cnt <= 4'd3;
                        end
                        4'd3: begin
                            if (in_frame(ix, iy + 1)) acc <= acc + rdata;
                            raddr  <= addr(clampx((sx >> FRAC) + 24'sd1),
                                           clampy((sy >> FRAC) + 24'sd1));
                            rd_cnt <= 4'd4;
                        end
                        4'd4: begin
                            if (in_frame(ix + 1, iy + 1)) acc <= acc + rdata;
                            rd_cnt <= 4'd5;
                        end
                        default: begin
                            rect_we   <= 1'b1;
                            rect_addr <= oy * OSZ + ox;
                            rect_data <= (acc >= 4'd2);
                            ox        <= ox + 1'b1;
                            state     <= S_PIX;
                        end
                    endcase
                end

                S_DONE: begin
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    state <= S_IDLE;
                end
            endcase
        end
    end

endmodule
