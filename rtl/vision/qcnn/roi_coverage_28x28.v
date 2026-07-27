// Camera-facing INT4 input builder for Route C.
// Each aligned 8x8 ROI cell produces a high-gain four-bit ink coverage.
module roi_coverage_28x28 #(
    parameter [10:0] ROI_X0 = 11'd128,
    parameter [10:0] ROI_Y0 = 11'd24,
    parameter [7:0] THRESH = 8'd120
)(
    input             clk,
    input             rst_n,
    input             de,
    input             frame_pulse,
    input      [7:0]  y8,
    input      [10:0] pixel_x,
    input      [10:0] pixel_y,
    output reg        feature_we,
    output reg [9:0]  feature_addr,
    output reg [3:0]  feature_data,
    output reg [4:0]  feature_x,
    output reg [4:0]  feature_y,
    output reg [15:0] ink_count
);
wire in_roi = de && (pixel_x >= ROI_X0) && (pixel_x < ROI_X0 + 11'd224) &&
                      (pixel_y >= ROI_Y0) && (pixel_y < ROI_Y0 + 11'd224);
wire dark = (y8 < THRESH);
wire [10:0] roi_x = pixel_x - ROI_X0;
wire [10:0] roi_y = pixel_y - ROI_Y0;
wire [4:0] bx = roi_x >> 3;
wire [4:0] by = roi_y >> 3;
wire last_pixel = (roi_x[2:0] == 3'd7) && (roi_y[2:0] == 3'd7);

// A single counter cannot represent a raster-scanned 8x8 grid.  During the
// first seven lines of a block-row it would accumulate *all 28 columns*, then
// dump that sum into column zero when x=7 on the eighth line.  That produced
// the false left-hand vertical stroke whose height tracked the real digit.
// Keep one counter per 8-pixel column instead: count[bx] survives exactly the
// eight raster lines belonging to that cell and is cleared only after that
// same cell has been emitted.
reg [6:0] cell_count [0:27];
reg [15:0] ink_run;
reg [6:0] count_next;
integer i;

function [3:0] coverage;
    input [6:0] count;
    reg [7:0] amplified;
    begin
        // A handwritten stroke is commonly only one sensor pixel wide after
        // the 224-to-28 downsample: it covers about 8 of this cell's 64
        // pixels.  The former ceil(count/4) mapped that real stroke to q=2,
        // while the INT4 CNN was trained with solid MNIST foreground near
        // q=15.  Conv/ReLU shifts then erased it and the all-zero classifier
        // defaulted to digit 3.  Gain by two makes coverage 1,2,4,8 dark
        // pixels map to q=2,4,8,15 respectively: fine optical noise remains
        // low, but genuine thin strokes reach the trained activation range.
        amplified = {count, 1'b0};
        coverage = (amplified >= 16) ? 4'd15 : amplified[3:0];
    end
endfunction

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        feature_we <= 1'b0; feature_addr <= 0; feature_data <= 0; feature_x <= 0; feature_y <= 0;
        ink_run <= 0; ink_count <= 0;
        for (i = 0; i < 28; i = i + 1)
            cell_count[i] <= 0;
    end else begin
        feature_we <= 1'b0;
        if (in_roi) begin
            count_next = cell_count[bx] + (dark ? 7'd1 : 7'd0);
            if (dark) ink_run <= ink_run + 1'b1;
            if (last_pixel) begin
                feature_we <= 1'b1;
                feature_addr <= by * 28 + bx;
                feature_data <= coverage(count_next);
                feature_x <= bx;
                feature_y <= by;
                cell_count[bx] <= 0;
            end else cell_count[bx] <= count_next;
        end
        if (frame_pulse) begin
            ink_count <= ink_run;
            ink_run <= 0;
            // Keep a defined all-zero starting state even if a frame is
            // interrupted before its final 8x8 row can flush normally.
            for (i = 0; i < 28; i = i + 1)
                cell_count[i] <= 0;
        end
    end
end
endmodule
