`timescale 1ns/1ps

// End-to-end multi-vector RTL regression. The DUT reads the same MIFs used by
// Quartus, so this catches address, packing, signedness and FSM bugs. Generate
// the three memory files with scripts/validate_gesture_qcnn100_c3.py and use
// +VECTOR_COUNT=1 for a quick smoke test or 24 for the full saved-vector set.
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

    localparam integer MAX_VECTORS = 24;
    localparam integer IMAGE_PIXELS = 10000;
    localparam integer MAX_CYCLES = 15000000;

    reg image [0:MAX_VECTORS*IMAGE_PIXELS-1];
    reg [3:0] expected [0:MAX_VECTORS-1];
    reg [3:0] labels [0:MAX_VECTORS-1];
    reg [8*512-1:0] image_mem_path;
    reg [8*512-1:0] expected_mem_path;
    reg [8*512-1:0] label_mem_path;
    integer i;
    integer cycles;
    integer vector_index;
    integer vector_count;
    integer rtl_mismatches;
    integer model_correct;

    qcnn100_c3_mixed_core dut (
        .clk(clk), .rst_n(rst_n),
        .load_en(load_en), .load_addr(load_addr), .load_data(load_data),
        .start(start), .busy(busy), .done(done),
        .digit_out(digit_out), .runner_up_out(runner_up_out),
        .score_margin(score_margin)
    );

    always #5 clk = ~clk;

    initial begin
        image_mem_path = "simulation/gesture_c3_validation/images.mem";
        expected_mem_path = "simulation/gesture_c3_validation/expected.mem";
        label_mem_path = "simulation/gesture_c3_validation/labels.mem";
        vector_count = MAX_VECTORS;
        if ($value$plusargs("IMAGE_MEM=%s", image_mem_path)) begin end
        if ($value$plusargs("EXPECTED_MEM=%s", expected_mem_path)) begin end
        if ($value$plusargs("LABEL_MEM=%s", label_mem_path)) begin end
        if ($value$plusargs("VECTOR_COUNT=%d", vector_count)) begin end
        if ((vector_count < 1) || (vector_count > MAX_VECTORS)) begin
            $display("FAIL: VECTOR_COUNT must be 1..%0d, got %0d",
                     MAX_VECTORS, vector_count);
            $finish(1);
        end

        $readmemb(image_mem_path, image);
        $readmemh(expected_mem_path, expected);
        $readmemh(label_mem_path, labels);
        repeat (4) @(posedge clk);
        rst_n <= 1'b1;
        @(posedge clk);

        rtl_mismatches = 0;
        model_correct = 0;
        for (vector_index = 0; vector_index < vector_count;
             vector_index = vector_index + 1) begin
            load_en <= 1'b1;
            for (i = 0; i < IMAGE_PIXELS; i = i + 1) begin
                load_addr <= i[13:0];
                load_data <= image[vector_index*IMAGE_PIXELS+i];
                @(posedge clk);
            end
            load_en <= 1'b0;
            start <= 1'b1;
            @(posedge clk);
            start <= 1'b0;

            cycles = 0;
            while (!done && cycles < MAX_CYCLES) begin
                @(posedge clk);
                cycles = cycles + 1;
            end
            if (!done) begin
                $display("FAIL: vector %0d timeout after %0d cycles",
                         vector_index, cycles);
                $finish(1);
            end
            if (digit_out !== expected[vector_index]) begin
                rtl_mismatches = rtl_mismatches + 1;
                $display(
                    "MISMATCH vector=%0d rtl=%0d reference=%0d label=%0d cycles=%0d",
                    vector_index, digit_out, expected[vector_index],
                    labels[vector_index], cycles
                );
            end else begin
                $display(
                    "MATCH vector=%0d digit=%0d label=%0d runner=%0d margin=%0d cycles=%0d",
                    vector_index, digit_out, labels[vector_index],
                    runner_up_out, score_margin, cycles
                );
            end
            if (expected[vector_index] == labels[vector_index])
                model_correct = model_correct + 1;
        end

        $display(
            "SUMMARY vectors=%0d rtl_mismatches=%0d model_correct=%0d",
            vector_count, rtl_mismatches, model_correct
        );
        if (rtl_mismatches != 0) begin
            $display("FAIL: RTL does not match the corrected integer reference");
            $finish(1);
        end
        $display("PASS: all RTL predictions match the corrected integer reference");
        $finish;
    end
endmodule
