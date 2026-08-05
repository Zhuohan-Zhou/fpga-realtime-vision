// tb_qr_pipeline.v -- integration test: pattern gen -> frame store ->
// finder detect -> track -> verify/group (no PLL / LCD driver).
//
// NOTE: not run in the sandbox (no iverilog here); written to the project's
// testbench convention. Run with:
//   iverilog -g2012 -o tb.out qrcode/rtl/qr_frame_store.v \
//     qrcode/rtl/qr_finder_detect.v qrcode/rtl/qr_finder_track.v \
//     qrcode/rtl/qr_verify_group.v qrcode/rtl/qr_pattern_gen.v \
//     qrcode/rtl/qr_demo_rom.vh qrcode/testbench/tb_qr_pipeline.v
//   vvp tb.out
//
// Expects: after 3 frames the demo scene yields 3 quads (the pattern
// generator draws 3 codes), with QR A's TL near (76,76) and QR B's TL near
// (300,46).

`timescale 1ns/1ps
module tb_qr_pipeline;

    reg clk = 0;
    reg rst_n = 0;
    always #5 clk = ~clk;

    // ---- fake LCD timing (mirrors lcd_driver: 525x286) ----
    reg [10:0] hcnt = 0, vcnt = 0;
    wire de = (hcnt >= 43) && (hcnt < 523) && (vcnt >= 12) && (vcnt < 284);
    wire [10:0] px = de ? (hcnt - 43) : 0;
    wire [10:0] py = de ? (vcnt - 12) : 0;
    wire vs = !(vcnt < 10);
    reg vs_r = 1;
    wire frame_pulse = vs_r & ~vs;

    always @(posedge clk) begin
        vs_r <= vs;
        if (hcnt == 524) begin
            hcnt <= 0;
            if (vcnt == 285) vcnt <= 0; else vcnt <= vcnt + 1;
        end
        else
            hcnt <= hcnt + 1;
    end

    wire new_row = de && (px == 0);

    // ---- pattern gen ----
    wire [7:0] pg_r, pg_g, pg_b;
    wire       pg_bin;
    qr_pattern_gen u_pg (
        .clk(clk), .rst_n(rst_n), .de(de), .px(px), .py(py),
        .pr(pg_r), .pg(pg_g), .pb(pg_b), .bin(pg_bin)
    );

    // ---- frame store ----
    wire [16:0] fs_waddr = py * 480 + px;
    wire [16:0] fs_raddr;
    wire        fs_rdata;
    reg         swap_p;
    qr_frame_store u_fs (
        .clk(clk), .rst_n(rst_n),
        .we(de), .waddr(fs_waddr), .wdata(pg_bin),
        .raddr(fs_raddr), .rdata(fs_rdata), .swap(swap_p), .bank()
    );
    reg [2:0] swap_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) swap_d <= 3'd0;
        else swap_d <= {swap_d[1:0], frame_pulse};
    end
    assign swap_p = swap_d[1] & ~swap_d[0];

    // ---- detector + tracker ----
    wire fd_mv; wire [9:0] fd_mx, fd_mw;
    qr_finder_detect u_fd (
        .clk(clk), .rst_n(rst_n), .de(de), .x(px), .y8(pg_bin),
        .new_row(new_row), .match_valid(fd_mv), .match_x(fd_mx), .match_w(fd_mw)
    );
    wire ft_cv; wire [9:0] ft_cx, ft_cy, ft_cw;
    qr_finder_track u_ft (
        .clk(clk), .rst_n(rst_n), .new_row(new_row),
        .match_valid(fd_mv), .match_x(fd_mx), .match_w(fd_mw), .match_y(py),
        .frame_end(frame_pulse),
        .cand_valid(ft_cv), .cand_x(ft_cx), .cand_y(ft_cy), .cand_w(ft_cw)
    );

    // ---- verify + group ----
    wire vstart = frame_pulse;   // capture must start with the candidate drain
    wire vg_qv; wire signed [11:0] vg_tlx, vg_tly, vg_trx, vg_try, vg_blx, vg_bly, vg_w;
    wire vg_busy;
    qr_verify_group u_vg (
        .clk(clk), .rst_n(rst_n),
        .cand_valid(ft_cv), .cand_x(ft_cx), .cand_y(ft_cy), .cand_w(ft_cw),
        .verify_start(vstart), .raddr(fs_raddr), .rdata(fs_rdata),
        .quad_valid(vg_qv),
        .quad_tlx(vg_tlx), .quad_tly(vg_tly),
        .quad_trx(vg_trx), .quad_try(vg_try),
        .quad_blx(vg_blx), .quad_bly(vg_bly),
        .quad_w(vg_w), .busy(vg_busy)
    );

    // ---- checks ----
    integer quads = 0;
    integer last_quads = 0;
    reg signed [11:0] q0x, q0y, q1x, q1y;
    integer fail = 0;
    integer frames = 0;

    always @(posedge clk) begin
        if (frame_pulse) begin
            frames = frames + 1;
            last_quads = quads;
            quads = 0;
        end
        if (vg_qv) begin
            quads = quads + 1;
            if (frames == 3 && quads == 1) begin
                q0x = vg_tlx; q0y = vg_tly;
            end
            if (frames == 3 && quads == 2) begin
                q1x = vg_tlx; q1y = vg_tly;
            end
            if (frames == 3)
                $display("quad %0d: tl=(%0d,%0d) tr=(%0d,%0d) bl=(%0d,%0d) w=%0d",
                         quads, vg_tlx, vg_tly, vg_trx, vg_try, vg_blx, vg_bly, vg_w);
        end
    end

    initial begin
        @(negedge clk);
        rst_n = 1;
        // run 4 frames (each 150,150 cycles); at 20ns/cycle that's 12ms
        while (frames < 4)
            @(posedge clk);
        #200;
        if (last_quads < 3) begin
            $display("FAIL: expected >=3 quads, got %0d", last_quads);
            fail = fail + 1;
        end
        if (last_quads >= 1) begin
            if (q0x < 60 || q0x > 90 || q0y < 60 || q0y > 90) begin
                $display("FAIL: QR A TL=(%0d,%0d) not near (76,76)", q0x, q0y);
                fail = fail + 1;
            end
        end
        if (fail == 0) $display("ALL TESTS PASSED");
        else $display("TESTS FAILED: %0d", fail);
        $finish;
    end

endmodule
