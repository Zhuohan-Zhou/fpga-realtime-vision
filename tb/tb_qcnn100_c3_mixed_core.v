`timescale 1ns/1ps

// End-to-end RTL check for exported vector 0. The DUT reads the same MIFs
// used by Quartus, so this catches address, packing, signedness and FSM bugs.
module tb_qcnn100_c3_mixed_core;
    reg clk = 1'b0;
    reg rst_n = 1'b0;
    reg load_en = 1'b0;
    reg [13:0] load_addr = 14'd0;
    reg load_data = 1'b0;
    reg start = 1'b0;
    wire busy;
    wire done;
    wire [3:0] digit_out;
    wire [3:0] runner_up_out;
    wire [25:0] score_margin;

    reg image [0:9999];
    integer i;
    integer cycles;

    qcnn100_c3_mixed_core dut (
        .clk(clk), .rst_n(rst_n),
        .load_en(load_en), .load_addr(load_addr), .load_data(load_data),
        .start(start), .busy(busy), .done(done),
        .digit_out(digit_out), .runner_up_out(runner_up_out),
        .score_margin(score_margin)
    );

    always #5 clk = ~clk;

    initial begin
        $readmemb("rtl/vision/qcnn100_c3/qcnn100_c3_test_image.hex", image);
        repeat (4) @(posedge clk);
        rst_n <= 1'b1;
        @(posedge clk);

        load_en <= 1'b1;
        for (i = 0; i < 10000; i = i + 1) begin
            load_addr <= i[13:0];
            load_data <= image[i];
            @(posedge clk);
        end
        load_en <= 1'b0;
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;

        cycles = 0;
        while (!done && cycles < 15000000) begin
            @(posedge clk);
            cycles = cycles + 1;
        end
        if (!done) begin
            $display("FAIL: timeout after %0d cycles", cycles);
            $finish(1);
        end
        $display("digit=%0d runner=%0d margin=%0d cycles=%0d",
                 digit_out, runner_up_out, score_margin, cycles);
        if (digit_out !== 4'd1) begin
            $display("FAIL: exported vector 0 expects digit 1");
            $finish(1);
        end
        $display("PASS: RTL prediction matches corrected integer reference");
        $finish;
    end
endmodule
