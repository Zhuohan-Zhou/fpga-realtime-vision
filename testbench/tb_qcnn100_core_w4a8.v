`timescale 1ns/1ps

// Slow cycle-accurate regression using vector 0 from rtl_test_vectors.npz.
// Expected: label=4, top1=4, runner-up=8, integer margin=917.
module tb_qcnn100_core_w4a8;
reg clk = 1'b0;
reg rst_n = 1'b0;
reg load_en = 1'b0;
reg [13:0] load_addr = 0;
reg load_data = 1'b0;
reg start = 1'b0;
wire busy, done;
wire [3:0] digit_out, runner_up_out;
wire [25:0] score_margin;
reg test_image [0:9999];
integer address;
integer cycles;

always #5 clk = ~clk;

qcnn100_core_w4a8 dut (
    .clk(clk), .rst_n(rst_n),
    .load_en(load_en), .load_addr(load_addr), .load_data(load_data),
    .start(start), .busy(busy), .done(done),
    .digit_out(digit_out), .runner_up_out(runner_up_out),
    .score_margin(score_margin)
);

initial begin
    $readmemh("rtl/vision/qcnn100/qcnn100_test_image.hex", test_image);
    repeat (4) @(negedge clk);
    rst_n = 1'b1;

    for (address = 0; address < 10000; address = address + 1) begin
        @(negedge clk);
        load_en = 1'b1;
        load_addr = address[13:0];
        load_data = test_image[address];
    end
    @(negedge clk);
    load_en = 1'b0;
    start = 1'b1;
    @(negedge clk);
    start = 1'b0;

    cycles = 0;
    while (!done && cycles < 8000000) begin
        @(negedge clk);
        cycles = cycles + 1;
    end
    if (!done) begin
        $display("FAIL: timeout after %0d inference cycles", cycles);
        $finish;
    end
    if ((digit_out !== 4'd4) || (runner_up_out !== 4'd8) ||
        (score_margin !== 26'd917)) begin
        $display("FAIL: top=%0d runner=%0d margin=%0d cycles=%0d",
                 digit_out, runner_up_out, score_margin, cycles);
        $finish;
    end
    $display("PASS: top=4 runner=8 margin=917 cycles=%0d", cycles);
    $finish;
end
endmodule
