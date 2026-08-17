// Camera-side input normalization for the round-3 gesture model.
// Frame N finds the foreground bounding box; frame N+1 samples its padded
// square to 100x100. This avoids a 224x224 frame RAM while reproducing the
// training-time integer geometry for a stationary/slowly moving hand.
module roi_bbox_normalize_100x100 #(
    parameter [10:0] ROI_X0 = 11'd128,
    parameter [10:0] ROI_Y0 = 11'd24,
    parameter [7:0]  CR_MIN = 8'd133,
    parameter [7:0]  CR_MAX = 8'd173,
    parameter [7:0]  CB_MIN = 8'd77,
    parameter [7:0]  CB_MAX = 8'd127,
    parameter [13:0] MIN_RAW_INK = 14'd100
)(
    input             clk,
    input             rst_n,
    input             de,
    input             frame_pulse,
    input      [7:0]  cb8,
    input      [7:0]  cr8,
    input      [10:0] pixel_x,
    input      [10:0] pixel_y,
    output reg        feature_we,
    output reg [13:0] feature_addr,
    output reg        feature_data,
    output reg [6:0]  feature_x,
    output reg [6:0]  feature_y,
    output reg [16:0] ink_count,
    output reg        bbox_valid,
    output            roi_pixel,
    output            skin_pixel
);

wire in_roi = de &&
              (pixel_x >= ROI_X0) && (pixel_x < ROI_X0 + 11'd224) &&
              (pixel_y >= ROI_Y0) && (pixel_y < ROI_Y0 + 11'd224);
wire skin = (cr8 >= CR_MIN) && (cr8 <= CR_MAX) &&
            (cb8 >= CB_MIN) && (cb8 <= CB_MAX);
assign roi_pixel = in_roi;
assign skin_pixel = skin;

reg bbox_seen;
reg [10:0] xmin, xmax, ymin, ymax;
reg [16:0] ink_run;

wire [11:0] bbox_width = {1'b0, xmax} - {1'b0, xmin} + 12'd1;
wire [11:0] bbox_height = {1'b0, ymax} - {1'b0, ymin} + 12'd1;
wire [11:0] bbox_span = (bbox_width >= bbox_height) ? bbox_width : bbox_height;
// Exact training rule: ceil(span*12/100).
wire [11:0] bbox_pad = (bbox_span * 12 + 99) / 100;
wire [11:0] side_raw = bbox_span + (bbox_pad << 1);
// Normalization window, clamped into the DDA's supported range.  A very
// small hand is upscaled to a 100x100 window; a very large hand is sampled
// through a 224x224 window centered on its bounding box.  Without this
// clamp a large hand was silently rejected (side > 224), no feature stream
// was produced, and the seven-segment display stayed dark forever.
wire [11:0] norm_side_w =
    (side_raw < 12'd100) ? 12'd100 :
    (side_raw > 12'd224) ? 12'd224 : side_raw;
// Center the bbox inside the window (identical to the training rule when
// norm_side_w == side_raw: dst = pad + (span-width)/2), then shift the
// window so it always stays inside the 224x224 ROI.  This guarantees all
// 10000 samples land on valid, in-ROI pixels every frame.
wire [11:0] dst_x = (norm_side_w - bbox_width) >> 1;
wire [11:0] dst_y = (norm_side_w - bbox_height) >> 1;
wire [11:0] square_x0_raw = {1'b0, xmin} - dst_x;
wire [11:0] square_y0_raw = {1'b0, ymin} - dst_y;
wire [11:0] norm_x0_w =
    (square_x0_raw < {1'b0, ROI_X0}) ? {1'b0, ROI_X0} :
    (square_x0_raw > ({1'b0, ROI_X0} + 12'd224 - norm_side_w)) ?
        {1'b0, ROI_X0} + 12'd224 - norm_side_w : square_x0_raw;
wire [11:0] norm_y0_w =
    (square_y0_raw < {1'b0, ROI_Y0}) ? {1'b0, ROI_Y0} :
    (square_y0_raw > ({1'b0, ROI_Y0} + 12'd224 - norm_side_w)) ?
        {1'b0, ROI_Y0} + 12'd224 - norm_side_w : square_y0_raw;
wire next_bbox_valid = bbox_seen && (ink_run >= MIN_RAW_INK);

reg [10:0] norm_x0, norm_y0;
reg [11:0] norm_side;
reg [7:0] sample_x_offset, sample_y_offset;
reg [6:0] out_x, out_y;
reg [6:0] x_rem, y_rem;

wire [1:0] step_base = (norm_side >= 12'd200) ? 2'd2 : 2'd1;
wire [7:0] step_remainder =
    (norm_side >= 12'd200) ? norm_side - 12'd200 : norm_side - 12'd100;
wire [8:0] x_rem_sum = {2'b00, x_rem} + {1'b0, step_remainder};
wire [8:0] y_rem_sum = {2'b00, y_rem} + {1'b0, step_remainder};
wire [2:0] x_step = step_base + ((x_rem_sum >= 9'd100) ? 1'b1 : 1'b0);
wire [2:0] y_step = step_base + ((y_rem_sum >= 9'd100) ? 1'b1 : 1'b0);
wire [10:0] sample_x_abs = norm_x0 + sample_x_offset;
wire [10:0] sample_y_abs = norm_y0 + sample_y_offset;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        feature_we <= 0; feature_addr <= 0; feature_data <= 0;
        feature_x <= 0; feature_y <= 0;
        ink_count <= 0; bbox_valid <= 0;
        bbox_seen <= 0; xmin <= 0; xmax <= 0; ymin <= 0; ymax <= 0;
        ink_run <= 0;
        norm_x0 <= 0; norm_y0 <= 0; norm_side <= 0;
        sample_x_offset <= 0; sample_y_offset <= 0;
        out_x <= 0; out_y <= 0; x_rem <= 0; y_rem <= 0;
    end else begin
        feature_we <= 1'b0;

        if (in_roi && skin) begin
            ink_run <= ink_run + 1'b1;
            if (!bbox_seen) begin
                bbox_seen <= 1'b1;
                xmin <= pixel_x; xmax <= pixel_x;
                ymin <= pixel_y; ymax <= pixel_y;
            end else begin
                if (pixel_x < xmin) xmin <= pixel_x;
                if (pixel_x > xmax) xmax <= pixel_x;
                if (pixel_y < ymin) ymin <= pixel_y;
                if (pixel_y > ymax) ymax <= pixel_y;
            end
        end

        // Every raster line reinitializes the horizontal DDA immediately
        // before the normalized square. norm_x0 is always >= ROI_X0.
        if (de && bbox_valid && (pixel_x == norm_x0 - 1'b1)) begin
            sample_x_offset <= 0;
            out_x <= 0;
            x_rem <= 0;
        end

        if (de && bbox_valid &&
            (pixel_x == sample_x_abs) && (pixel_y == sample_y_abs)) begin
            feature_we <= 1'b1;
            feature_addr <= out_y * 14'd100 + out_x;
            feature_data <= skin;
            feature_x <= out_x;
            feature_y <= out_y;

            if (out_x < 7'd99) begin
                sample_x_offset <= sample_x_offset + x_step;
                out_x <= out_x + 1'b1;
                x_rem <= (x_rem_sum >= 9'd100) ?
                    x_rem_sum - 9'd100 : x_rem_sum[6:0];
            end
            if ((out_x == 7'd99) && (out_y < 7'd99)) begin
                sample_y_offset <= sample_y_offset + y_step;
                out_y <= out_y + 1'b1;
                y_rem <= (y_rem_sum >= 9'd100) ?
                    y_rem_sum - 9'd100 : y_rem_sum[6:0];
            end
        end

        if (frame_pulse) begin
            ink_count <= ink_run;
            bbox_valid <= next_bbox_valid;
            if (next_bbox_valid) begin
                norm_x0 <= norm_x0_w[10:0];
                norm_y0 <= norm_y0_w[10:0];
                norm_side <= norm_side_w;
            end
            sample_x_offset <= 0; sample_y_offset <= 0;
            out_x <= 0; out_y <= 0; x_rem <= 0; y_rem <= 0;
            bbox_seen <= 0; ink_run <= 0;
        end
    end
end
endmodule
