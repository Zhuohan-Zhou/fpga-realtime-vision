// Synchronous M9K ROM for the exported INT4 network.
// qcnn_weights.mif packs four two's-complement 4-bit weights per 16-bit word.
module qcnn_weight_rom (
    input             clk,
    input      [14:0] addr,
    output reg signed [3:0] q,
    input             param_en,
    input      [12:0] param_addr,
    output     [15:0] param_q
);

wire [15:0] word_q;
// The M9K registers the word address.  Register the nibble selector on the
// same clock so a new address cannot combine the previous word with the new
// addr[1:0] bits at a 16-bit-word boundary.
reg [1:0] lane_q;

altsyncram #(
    .address_reg_a("CLOCK0"),
    .clock_enable_input_a("BYPASS"),
    .clock_enable_output_a("BYPASS"),
    .init_file("rtl/vision/qcnn/qcnn_weights.mif"),
    .intended_device_family("Cyclone IV E"),
    .lpm_hint("ENABLE_RUNTIME_MOD=NO"),
    .lpm_type("altsyncram"),
    // 18,216 INT4 weights use words 0..4553.  Calibrated requantization and
    // bias parameters use words 4554..4590, still within nine M9Ks.
    .numwords_a(4608),
    .operation_mode("ROM"),
    .outdata_aclr_a("NONE"),
    .outdata_reg_a("UNREGISTERED"),
    .widthad_a(13),
    .width_a(16),
    .width_byteena_a(1)
) u_rom (
    .address_a  (param_en ? param_addr : addr[14:2]),
    .clock0     (clk),
    .clocken0   (1'b1),
    .q_a        (word_q),
    .aclr0      (1'b0),
    .addressstall_a(1'b0),
    .rden_a     (1'b1)
);

assign param_q = word_q;

always @* begin
    case (lane_q)
        2'd0: q = word_q[3:0];
        2'd1: q = word_q[7:4];
        2'd2: q = word_q[11:8];
        default: q = word_q[15:12];
    endcase
end

always @(posedge clk) begin
    lane_q <= addr[1:0];
end

endmodule
