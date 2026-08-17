// tb_qr_finder_track.v -- regression for the serialized candidate tracker.

`timescale 1ns/1ps
module tb_qr_finder_track;
    reg clk = 0;
    reg rst_n = 0;
    reg new_row = 0;
    reg match_valid = 0;
    reg [9:0] match_x = 0;
    reg [9:0] match_w = 0;
    reg [10:0] match_y = 0;
    reg frame_end = 0;

    wire cand_valid;
    wire [9:0] cand_x, cand_y, cand_w;

    qr_finder_track dut (
        .clk(clk), .rst_n(rst_n), .new_row(new_row),
        .match_valid(match_valid), .match_x(match_x),
        .match_w(match_w), .match_y(match_y), .frame_end(frame_end),
        .cand_valid(cand_valid), .cand_x(cand_x),
        .cand_y(cand_y), .cand_w(cand_w)
    );

    always #5 clk = ~clk;

    integer fail = 0;
    integer cand_count = 0;
    integer row;

    task pulse_row;
        begin
            @(negedge clk);
            new_row = 1'b1;
            @(negedge clk);
            new_row = 1'b0;
            // The row-maintenance scan visits eight slots.
            repeat (9) @(negedge clk);
        end
    endtask

    task pulse_match;
        input [9:0] x;
        input [10:0] y;
        begin
            match_x = x;
            match_y = y;
            match_w = 10'd14;
            match_valid = 1'b1;
            @(negedge clk);
            match_valid = 1'b0;
            // Eight search cycles plus the apply cycle.
            repeat (10) @(negedge clk);
        end
    endtask

    always @(posedge clk) begin
        if (cand_valid) begin
            cand_count = cand_count + 1;
            if (cand_w != 10'd14) begin
                $display("FAIL: candidate width %0d", cand_w);
                fail = fail + 1;
            end
            if (cand_count == 1 &&
                (cand_x != 10'd100 || cand_y != 10'd21)) begin
                $display("FAIL: candidate 1 x/y = %0d/%0d", cand_x, cand_y);
                fail = fail + 1;
            end
            if (cand_count == 2 &&
                (cand_x != 10'd200 || cand_y != 10'd21)) begin
                $display("FAIL: candidate 2 x/y = %0d/%0d", cand_x, cand_y);
                fail = fail + 1;
            end
        end
    end

    initial begin
        repeat (2) @(negedge clk);
        rst_n = 1'b1;

        for (row = 20; row < 24; row = row + 1) begin
            pulse_row();
            pulse_match(10'd100, row[10:0]);
            pulse_match(10'd200, row[10:0]);
        end

        @(negedge clk);
        frame_end = 1'b1;
        @(negedge clk);
        frame_end = 1'b0;
        repeat (12) @(negedge clk);

        if (cand_count != 2) begin
            $display("FAIL: expected 2 candidates, got %0d", cand_count);
            fail = fail + 1;
        end

        if (fail == 0)
            $display("ALL TESTS PASSED");
        else
            $display("TESTS FAILED: %0d", fail);
        $finish;
    end
endmodule
