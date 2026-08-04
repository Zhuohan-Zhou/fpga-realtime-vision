// Exact camera-side input contract for the trained gesture model.
// A centered 224x224 region is sampled to 100x100 with an endpoint-aligned
// DDA (coordinates round(n*223/99)). Each selected pixel is classified by
// the same inclusive YCrCb skin thresholds used by the Colab preprocessing.
module roi_binary_100x100 #(
    parameter [10:0] ROI_X0 = 11'd128,
    parameter [10:0] ROI_Y0 = 11'd24,
    parameter [7:0]  CR_MIN = 8'd133,
    parameter [7:0]  CR_MAX = 8'd173,
    parameter [7:0]  CB_MIN = 8'd77,
    parameter [7:0]  CB_MAX = 8'd127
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
    output reg [13:0] ink_count,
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

wire [7:0] roi_x = pixel_x - ROI_X0;
wire [7:0] roi_y = pixel_y - ROI_Y0;

// 223/99 = 2 remainder 25. Starting the remainder at 49 implements
// round(n*223/99), producing exactly 100 monotonically increasing samples
// from coordinate 0 through coordinate 223.
reg [7:0] sample_x, sample_y;
reg [6:0] out_x, out_y;
reg [6:0] x_rem, y_rem;
wire [7:0] x_rem_sum = {1'b0, x_rem} + 8'd25;
wire [7:0] y_rem_sum = {1'b0, y_rem} + 8'd25;
wire [2:0] x_step = (x_rem_sum >= 8'd99) ? 3'd3 : 3'd2;
wire [2:0] y_step = (y_rem_sum >= 8'd99) ? 3'd3 : 3'd2;

reg [13:0] ink_run;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        feature_we <= 1'b0;
        feature_addr <= 0;
        feature_data <= 1'b0;
        feature_x <= 0;
        feature_y <= 0;
        sample_x <= 0;
        sample_y <= 0;
        out_x <= 0;
        out_y <= 0;
        x_rem <= 7'd49;
        y_rem <= 7'd49;
        ink_run <= 0;
        ink_count <= 0;
    end else begin
        feature_we <= 1'b0;

        // Prepare the horizontal DDA one pixel before entering the ROI.
        if (de && (pixel_x == ROI_X0 - 11'd1)) begin
            sample_x <= 0;
            out_x <= 0;
            x_rem <= 7'd49;
        end

        if (in_roi && (roi_y == sample_y) && (roi_x == sample_x)) begin
            feature_we <= 1'b1;
            feature_addr <= out_y * 14'd100 + out_x;
            feature_data <= skin;
            feature_x <= out_x;
            feature_y <= out_y;
            if (skin) ink_run <= ink_run + 1'b1;

            if (out_x < 7'd99) begin
                sample_x <= sample_x + x_step;
                out_x <= out_x + 1'b1;
                x_rem <= (x_rem_sum >= 8'd99) ? x_rem_sum - 8'd99 : x_rem_sum[6:0];
            end

            // The final sample of a selected row also advances the vertical
            // DDA to the next selected source row.
            if ((out_x == 7'd99) && (out_y < 7'd99)) begin
                sample_y <= sample_y + y_step;
                out_y <= out_y + 1'b1;
                y_rem <= (y_rem_sum >= 8'd99) ? y_rem_sum - 8'd99 : y_rem_sum[6:0];
            end
        end

        if (frame_pulse) begin
            ink_count <= ink_run;
            ink_run <= 0;
            sample_y <= 0;
            out_y <= 0;
            y_rem <= 7'd49;
        end
    end
end
endmodule
