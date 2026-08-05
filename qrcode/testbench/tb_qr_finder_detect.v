// tb_qr_finder_detect.v -- unit test for the streaming 1:1:3:1:1 detector.
//
// NOTE: not run in the sandbox (no iverilog here); written to the project's
// testbench convention. Run with:
//   iverilog -g2012 -o tb.out rtl/qr_finder_detect.v testbench/tb_qr_finder_detect.v
//   vvp tb.out
//
// Feeds one synthetic row: 20 white, then B5 W5 B15 W5 B5, then white.
// Expect one match at cx=37, w=17.

`timescale 1ns/1ps
module tb_qr_finder_detect;

    reg        clk = 0;
    reg        rst_n = 0;
    reg        de = 0;
    reg [10:0] x = 0;
    reg        y8 = 0;
    reg        new_row = 0;
    wire       match_valid;
    wire [9:0] match_x;
    wire [9:0] match_w;

    qr_finder_detect #(
        .THRESH(100),
        .MIN_RUN(2)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .de(de), .x(x), .y8(y8), .new_row(new_row),
        .match_valid(match_valid), .match_x(match_x), .match_w(match_w)
    );

    always #5 clk = ~clk;

    integer fail = 0;
    integer matches = 0;

    // synthetic row pattern (480 px)
    reg [479:0] row;
    integer i;

    initial begin
        // build the pattern: B5 W5 B15 W5 B5 starting at x=20
        row = {480{1'b0}};
        for (i = 20; i < 25; i = i + 1) row[i] = 1;
        for (i = 30; i < 45; i = i + 1) row[i] = 1;
        for (i = 50; i < 55; i = i + 1) row[i] = 1;

        @(negedge clk);
        rst_n = 1;

        // feed one row
        new_row = 1; de = 1; x = 0; y8 = row[0];
        @(negedge clk);
        new_row = 0;
        for (i = 1; i < 480; i = i + 1) begin
            x = i;
            y8 = row[i];
            @(negedge clk);
            if (match_valid) begin
                matches = matches + 1;
                $display("match@x=%0d: cx=%0d w=%0d", i, match_x, match_w);
                if (matches == 1) begin
                    if (match_x != 10'd37 || match_w != 10'd17) begin
                        $display("FAIL: expected cx=37 w=17");
                        fail = fail + 1;
                    end
                    else
                        $display("PASS: expected match");
                end
            end
        end
        de = 0;

        if (matches != 1) begin
            $display("FAIL: expected exactly 1 match, got %0d", matches);
            fail = fail + 1;
        end

        if (fail == 0)
            $display("ALL TESTS PASSED");
        else
            $display("TESTS FAILED: %0d", fail);
        $finish;
    end

endmodule
