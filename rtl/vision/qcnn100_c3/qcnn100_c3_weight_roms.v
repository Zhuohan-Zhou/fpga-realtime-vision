// Synchronous M9K ROMs for the normalized three-convolution gesture CNN.

module qcnn100_c3_conv_weight_rom (
    input                    clk,
    input      [11:0]        addr,
    output reg signed [7:0]  q
);
wire [15:0] word_q;
reg lane_q;
altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn100_c3/qcnn100_c3_conv_weights.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    .numwords_a(1536),
    .operation_mode("ROM"),
    .outdata_aclr_a("NONE"),
    .outdata_reg_a("UNREGISTERED"),
    .widthad_a(11),
    .width_a(16),
    .width_byteena_a(1)
) u_rom (
    .address_a(addr[11:1]), .clock0(clk), .clocken0(1'b1), .q_a(word_q),
    .aclr0(1'b0), .addressstall_a(1'b0), .rden_a(1'b1)
);
always @(posedge clk) lane_q <= addr[0];
always @* q = lane_q ? word_q[15:8] : word_q[7:0];
endmodule


module qcnn100_c3_dense_weight_rom (
    input                    clk,
    input      [13:0]        addr,
    output reg signed [3:0]  q
);
wire [15:0] word_q;
reg [1:0] lane_q;
altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn100_c3/qcnn100_c3_dense_weights.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    .numwords_a(4096),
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
