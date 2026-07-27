// Lightweight black/white debug view of the actual INT4 coverage input.
// It intentionally displays feature!=0, matching the old BNN input window.
module qcnn_img_viz #(
    parameter [10:0] VIZ_X0 = 11'd360,
    parameter [10:0] VIZ_Y0 = 11'd80,
    parameter integer SCALE = 4
)(
    input             clk,
    input             rst_n,
    input             feature_we,
    input      [4:0]  feature_x,
    input      [4:0]  feature_y,
    input      [3:0]  feature_data,
    input      [10:0] pixel_x,
    input      [10:0] pixel_y,
    output            viz_pixel,
    output            viz_bit
);
localparam integer VIZ_SIZE = 28 * SCALE;
reg [27:0] viz_mem [0:27];
integer k;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        for (k = 0; k < 28; k = k + 1) viz_mem[k] <= 28'd0;
    end else if (feature_we) begin
        viz_mem[feature_y][feature_x] <= |feature_data;
    end
end

wire in_x = (pixel_x >= VIZ_X0) && (pixel_x < VIZ_X0 + VIZ_SIZE);
wire in_y = (pixel_y >= VIZ_Y0) && (pixel_y < VIZ_Y0 + VIZ_SIZE);
wire [4:0] row = (pixel_y - VIZ_Y0) >> 2;
wire [4:0] col = (pixel_x - VIZ_X0) >> 2;
assign viz_pixel = in_x && in_y;
assign viz_bit = viz_mem[row][col];
endmodule
