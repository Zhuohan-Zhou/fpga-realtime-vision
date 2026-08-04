// Generated-weight ROM wrappers for the 100x100 W4A8 gesture CNN.
// All reads are synchronous. Nibble streams use low-nibble-first packing.

module qcnn100_conv2_weight_rom (
    input                   clk,
    input      [10:0]       addr,
    output reg signed [3:0] q
);
wire [15:0] word_q;
reg [1:0] lane_q;
altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn100/qcnn100_conv2_weights.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    .numwords_a(512),
    .operation_mode("ROM"),
    .outdata_aclr_a("NONE"),
    .outdata_reg_a("UNREGISTERED"),
    .widthad_a(9),
    .width_a(16),
    .width_byteena_a(1)
) u_rom (
    .address_a(addr[10:2]), .clock0(clk), .clocken0(1'b1), .q_a(word_q),
    .aclr0(1'b0), .addressstall_a(1'b0), .rden_a(1'b1)
);
always @(posedge clk) lane_q <= addr[1:0];
always @* begin
    case (lane_q)
        2'd0: q = word_q[3:0];
        2'd1: q = word_q[7:4];
        2'd2: q = word_q[11:8];
        default: q = word_q[15:12];
    endcase
end
endmodule


module qcnn100_dense_mask_rom (
    input             clk,
    input      [12:0] addr,
    output     [9:0]  q
);
wire [15:0] word_q;
assign q = word_q[9:0];
altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn100/qcnn100_dense_masks.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    .numwords_a(6656),
    .operation_mode("ROM"),
    .outdata_aclr_a("NONE"),
    .outdata_reg_a("UNREGISTERED"),
    .widthad_a(13),
    .width_a(16),
    .width_byteena_a(1)
) u_rom (
    .address_a(addr), .clock0(clk), .clocken0(1'b1), .q_a(word_q),
    .aclr0(1'b0), .addressstall_a(1'b0), .rden_a(1'b1)
);
endmodule


module qcnn100_dense_value_rom (
    input                   clk,
    input      [13:0]       addr,
    output reg signed [3:0] q
);
wire [15:0] word_q;
reg [1:0] lane_q;
altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn100/qcnn100_dense_values.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    .numwords_a(3584),
    .operation_mode("ROM"),
    .outdata_aclr_a("NONE"),
    .outdata_reg_a("UNREGISTERED"),
    .widthad_a(12),
    .width_a(16),
    .width_byteena_a(1)
) u_rom (
    .address_a(addr[13:2]), .clock0(clk), .clocken0(1'b1), .q_a(word_q),
    .aclr0(1'b0), .addressstall_a(1'b0), .rden_a(1'b1)
);
always @(posedge clk) lane_q <= addr[1:0];
always @* begin
    case (lane_q)
        2'd0: q = word_q[3:0];
        2'd1: q = word_q[7:4];
        2'd2: q = word_q[11:8];
        default: q = word_q[15:12];
    endcase
end
endmodule
