// qr_detect_top.v -- QR-code multi-detect + rectify demo top (AX4010 / EP4CE10).
//
// Standalone hardware demo (no camera needed): a procedural pattern generator
// streams a scene with 2 axis-aligned QR codes + one 20-degree-rotated code
// into the SAME pixel pipeline a camera would drive. The pipeline:
//
//   pattern gen -> binarize -> 1-bit double-buffered frame store (32 M9K)
//               -> streaming 1:1:3:1:1 finder detect (per-pixel, no RAM)
//               -> cross-row candidate tracking
//               -> post-frame verify + group into quads (up to 4 codes)
//               -> incremental bilinear rectifier into 3x128x128 buffers
//   LCD: live view with green bounding boxes (mode 0), live + 3 rectified
//        windows (mode 1), one code enlarged 2x with auto-cycle (mode 2);
//        KEY1 cycles modes; LEDs show the number of detected codes.
//
// Resource estimate: ~2.5-3k LE, 32 M9K (frame) + 6 M9K (rect buffers),
// 2-6 embedded 18x18 multipliers (rectifier).

module qr_detect_top (
    input        clk,          // 50 MHz (PIN_E1)
    input        rst_n,        // (PIN_N13)

    // AN430 LCD
    output       lcd_clk,
    output       lcd_hs,
    output       lcd_vs,
    output       lcd_de,
    output [7:0] lcd_r,
    output [7:0] lcd_g,
    output [7:0] lcd_b,

    // LEDs (detected code count)
    output [3:0] led,

    input        key1_n,       // mode cycle
    input        key2_n,       // unused
    input        key3_n        // unused
);

    // ------------------------------------------------------------------
    // clocks
    // ------------------------------------------------------------------
    wire clk_100m, clk_24m, clk_9m, clk_sdram, pll_locked;
    my_pll u_pll (
        .inclk0 (clk),
        .c0     (clk_100m),
        .c1     (clk_24m),
        .c2     (clk_9m),
        .c3     (clk_sdram),
        .locked (pll_locked)
    );
    wire sys_rst_n = rst_n & pll_locked;

    // ------------------------------------------------------------------
    // LCD driver + pixel stream
    // ------------------------------------------------------------------
    wire        lcd_vs_w, lcd_de_w;
    wire [10:0] px, py;
    wire [7:0]  lcd_r_i, lcd_g_i, lcd_b_i;

    wire [7:0] disp_r, disp_g, disp_b;

    lcd_driver u_lcd (
        .pclk    (clk_9m),
        .rst_n   (sys_rst_n),
        .data_r  (disp_r),
        .data_g  (disp_g),
        .data_b  (disp_b),
        .lcd_clk (lcd_clk),
        .lcd_hs  (lcd_hs),
        .lcd_vs  (lcd_vs_w),
        .lcd_de  (lcd_de_w),
        .lcd_r   (lcd_r_i),
        .lcd_g   (lcd_g_i),
        .lcd_b   (lcd_b_i),
        .pixel_x (px),
        .pixel_y (py)
    );
    assign lcd_vs = lcd_vs_w;

    // board LCD buses are MSB-first vs qsf numbering (same fix as the main
    // project tops)
    genvar gi;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : g_bitrev
            assign lcd_r[gi] = lcd_r_i[7-gi];
            assign lcd_g[gi] = lcd_g_i[7-gi];
            assign lcd_b[gi] = lcd_b_i[7-gi];
        end
    endgenerate

    // ------------------------------------------------------------------
    // frame pulse + new row pulse
    // ------------------------------------------------------------------
    reg vs_r;
    reg [10:0] frame_cnt;
    wire frame_pulse = vs_r & ~lcd_vs_w;
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            vs_r      <= 1'b1;
            frame_cnt <= 11'd0;
        end
        else begin
            vs_r <= lcd_vs_w;
            if (frame_pulse)
                frame_cnt <= frame_cnt + 1'b1;
        end
    end

    wire new_row = (px == 11'd0) && lcd_de_w;

    // ------------------------------------------------------------------
    // pattern generator
    // ------------------------------------------------------------------
    wire [7:0] pg_r, pg_g, pg_b;
    wire       pg_bin;
    qr_pattern_gen u_pg (
        .clk  (clk_9m),
        .rst_n(sys_rst_n),
        .de   (lcd_de_w),
        .px   (px),
        .py   (py),
        .pr   (pg_r),
        .pg   (pg_g),
        .pb   (pg_b),
        .bin  (pg_bin)
    );

    // ------------------------------------------------------------------
    // 1-bit frame store (double buffered)
    // ------------------------------------------------------------------
    wire [16:0] fs_waddr = (py[10:0] * 11'd480) + px[10:0];
    wire [16:0] fs_raddr;
    wire        fs_rdata;
    wire        swap_p;

    qr_frame_store u_fs (
        .clk   (clk_9m),
        .rst_n (sys_rst_n),
        .we    (lcd_de_w),
        .waddr (fs_waddr),
        .wdata (pg_bin),
        .raddr (fs_raddr),
        .rdata (fs_rdata),
        .swap  (swap_p),
        .bank  ()
    );

    reg [2:0] swap_d;
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n)
            swap_d <= 3'd0;
        else
            swap_d <= {swap_d[1:0], frame_pulse};
    end
    assign swap_p = swap_d[1] & ~swap_d[0];

    // ------------------------------------------------------------------
    // streaming finder detection + tracking
    // ------------------------------------------------------------------
    wire        fd_match_valid;
    wire  [9:0] fd_match_x, fd_match_w;
    qr_finder_detect u_fd (
        .clk        (clk_9m),
        .rst_n      (sys_rst_n),
        .de         (lcd_de_w),
        .x          (px),
        .y8         (pg_bin),
        .new_row    (new_row),
        .match_valid(fd_match_valid),
        .match_x    (fd_match_x),
        .match_w    (fd_match_w)
    );

    wire        ft_cand_valid;
    wire  [9:0] ft_cand_x, ft_cand_y, ft_cand_w;
    qr_finder_track u_ft (
        .clk       (clk_9m),
        .rst_n     (sys_rst_n),
        .new_row   (new_row),
        .match_valid(fd_match_valid),
        .match_x   (fd_match_x),
        .match_w   (fd_match_w),
        .match_y   (py),
        .frame_end (frame_pulse),
        .cand_valid(ft_cand_valid),
        .cand_x    (ft_cand_x),
        .cand_y    (ft_cand_y),
        .cand_w    (ft_cand_w)
    );

    // ------------------------------------------------------------------
    // verify + group (reads the completed frame bank)
    // ------------------------------------------------------------------
    // The tracker drains its closed candidates right after frame_pulse, so
    // capture must start at frame_pulse, NOT after the bank swap. The verify
    // FSM only reads the frame in later phases (~100+ cycles after), by which
    // time the swap has completed.
    wire verify_start = frame_pulse;

    wire        vg_quad_valid;
    wire signed [11:0] vg_tlx, vg_tly, vg_trx, vg_try, vg_blx, vg_bly, vg_w;
    wire        vg_raddr_vld;
    wire [16:0] vg_raddr;
    wire        vg_busy;

    qr_verify_group u_vg (
        .clk         (clk_9m),
        .rst_n       (sys_rst_n),
        .cand_valid  (ft_cand_valid),
        .cand_x      (ft_cand_x),
        .cand_y      (ft_cand_y),
        .cand_w      (ft_cand_w),
        .verify_start(verify_start),
        .raddr       (vg_raddr),
        .rdata       (fs_rdata),
        .quad_valid  (vg_quad_valid),
        .quad_tlx    (vg_tlx),
        .quad_tly    (vg_tly),
        .quad_trx    (vg_trx),
        .quad_try    (vg_try),
        .quad_blx    (vg_blx),
        .quad_bly    (vg_bly),
        .quad_w      (vg_w),
        .busy        (vg_busy)
    );

    // ------------------------------------------------------------------
    // rectifier + rect buffers
    // ------------------------------------------------------------------
    wire        rx_busy, rx_done, rx_rect_we;
    wire [13:0] rx_rect_addr;
    wire        rx_rect_data;
    wire [16:0] rx_raddr;

    qr_rectify u_rx (
        .clk       (clk_9m),
        .rst_n     (sys_rst_n),
        .start     (rx_start),
        .tl_x      (rx_tlx),
        .tl_y      (rx_tly),
        .tr_x      (rx_trx),
        .tr_y      (rx_try),
        .bl_x      (rx_blx),
        .bl_y      (rx_bly),
        .raddr     (rx_raddr),
        .rdata     (fs_rdata),
        .rect_we   (rx_rect_we),
        .rect_addr (rx_rect_addr),
        .rect_data (rx_rect_data),
        .busy      (rx_busy),
        .done      (rx_done)
    );

    // shared frame read port: verify has priority, rectifier runs only
    // while verify is idle
    assign fs_raddr = vg_busy ? vg_raddr : rx_raddr;

    // 3 x 128x128 = 49,152 bit rect buffer (6 M9K), simple dual port
    localparam RBUF_SIZE = 3 * 128 * 128;
    reg rbuf [0:RBUF_SIZE-1];
    reg rbuf_q;
    reg        rbuf_we;
    reg [15:0] rbuf_waddr;
    reg        rbuf_wdata;
    reg [15:0] rbuf_raddr;
    always @(posedge clk_9m) begin
        if (rbuf_we)
            rbuf[rbuf_waddr] <= rbuf_wdata;
        rbuf_q <= rbuf[rbuf_raddr];
    end

    // scheduler: capture quads from verify; rectify up to 2 codes/frame
    reg signed [11:0] qtlx [0:3], qtly [0:3];
    reg signed [11:0] qtrx [0:3], qtry [0:3];
    reg signed [11:0] qblx [0:3], qbly [0:3];
    reg         [9:0] qw   [0:3];
    reg         [2:0] n_quads;
    reg         [1:0] rx_base;
    reg         [1:0] rx_idx;
    reg         [1:0] rx_done_cnt;
    reg              rx_start;
    reg signed [11:0] rx_tlx, rx_tly, rx_trx, rx_try, rx_blx, rx_bly;
    reg              rx_phase;   // 0 = waiting verify, 1 = rectifying
    reg              vg_ran;     // verify has run for this frame
    reg              rx_ran;     // rectifier has run once for this frame

    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            n_quads    <= 3'd0;
            rx_base    <= 2'd0;
            rx_idx     <= 2'd0;
            rx_done_cnt<= 2'd0;
            rx_start   <= 1'b0;
            rx_phase   <= 1'b0;
            rbuf_we    <= 1'b0;
            vg_ran     <= 1'b0;
            rx_ran     <= 1'b0;
        end
        else begin
            rx_start <= 1'b0;
            rbuf_we  <= 1'b0;

            // capture quads emitted by the verifier
            if (verify_start)
                n_quads <= 3'd0;
            if (vg_quad_valid && n_quads < 3'd4) begin
                qtlx[n_quads] <= vg_tlx;
                qtly[n_quads] <= vg_tly;
                qtrx[n_quads] <= vg_trx;
                qtry[n_quads] <= vg_try;
                qblx[n_quads] <= vg_blx;
                qbly[n_quads] <= vg_bly;
                qw[n_quads]   <= vg_w;
                n_quads       <= n_quads + 1'b1;
            end

            // rotate the rectification start each frame
            if (swap_p) begin
                rx_base  <= rx_base + 1'b1;
                rx_phase <= 1'b0;
                vg_ran   <= 1'b0;
                rx_ran   <= 1'b0;
            end
            else if (vg_busy)
                vg_ran <= 1'b1;

            if (!rx_phase && vg_ran && !vg_busy && !rx_ran && !u_rx.busy &&
                n_quads != 3'd0) begin
                rx_phase <= 1'b1;
                rx_ran   <= 1'b1;
                rx_idx   <= (rx_base < n_quads[1:0]) ? rx_base : 2'd0;
                rx_done_cnt <= 2'd0;
                rx_tlx   <= qtlx[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_tly   <= qtly[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_trx   <= qtrx[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_try   <= qtry[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_blx   <= qblx[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_bly   <= qbly[(rx_base < n_quads[1:0]) ? rx_base : 2'd0];
                rx_start <= 1'b1;
            end

            if (rx_phase && rx_rect_we) begin
                rbuf_we    <= 1'b1;
                rbuf_waddr <= (rx_idx[1:0] * 16'd16384) + rx_rect_addr;
                rbuf_wdata <= rx_rect_data;
            end

            if (rx_phase && rx_done) begin
                rx_done_cnt <= rx_done_cnt + 1'b1;
                if (rx_done_cnt == 2'd1 || rx_idx + 1 >= n_quads) begin
                    rx_phase <= 1'b0;
                end
                else begin
                    rx_idx   <= rx_idx + 1'b1;
                    rx_tlx   <= qtlx[rx_idx + 1'b1];
                    rx_tly   <= qtly[rx_idx + 1'b1];
                    rx_trx   <= qtrx[rx_idx + 1'b1];
                    rx_try   <= qtry[rx_idx + 1'b1];
                    rx_blx   <= qblx[rx_idx + 1'b1];
                    rx_bly   <= qbly[rx_idx + 1'b1];
                    rx_start <= 1'b1;
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // renderer
    // ------------------------------------------------------------------
    reg [1:0] mode;
    reg       key1_db;
    button_debounce u_key1 (
        .clk   (clk_9m),
        .rst_n (sys_rst_n),
        .raw_n (key1_n),
        .pressed(key1_db)
    );
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n)
            mode <= 2'd0;
        else if (key1_db)
            mode <= (mode == 2'd2) ? 2'd0 : mode + 1'b1;
    end

    reg [1:0] sel_code;
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n)
            sel_code <= 2'd0;
        else if (frame_cnt[10:7] == 4'd8)   // auto-cycle every ~128 frames
            sel_code <= sel_code + 1'b1;
    end

    // simpler explicit window detection:
    wire w0_in = (mode == 2'd1) && (px >= 11'd8)   && (px < 11'd136) &&
                 (py >= 11'd140) && (py < 11'd268);
    wire w1_in = (mode == 2'd1) && (px >= 11'd168) && (px < 11'd296) &&
                 (py >= 11'd140) && (py < 11'd268);
    wire w2_in = (mode == 2'd1) && (px >= 11'd328) && (px < 11'd456) &&
                 (py >= 11'd140) && (py < 11'd268);
    wire [2:0] win_sel = w2_in ? 3'd2 : (w1_in ? 3'd1 : (w0_in ? 3'd0 : 3'd0));
    wire       any_win = w0_in | w1_in | w2_in;
    wire [10:0] wx_d = w0_in ? (px - 11'd8)
                   : (w1_in ? (px - 11'd168) : (px - 11'd328));
    wire [6:0] wx = wx_d[6:0];
    wire [10:0] wy_d = py - 11'd140;
    wire [6:0] wy = wy_d[6:0];

    // mode 2: enlarged 2x from the selected buffer, 256x256 at (112,8)
    wire e_in = (mode == 2'd2) && (px >= 11'd112) && (px < 11'd368) &&
                (py >= 11'd8) && (py < 11'd264);
    wire [10:0] ex_d = px - 11'd112;
    wire [6:0] ex = ex_d[7:1];
    wire [10:0] ey_d = py - 11'd8;
    wire [6:0] ey = ey_d[7:1];

    // rect buffer read address (combinational)
    always @(*) begin
        if (mode == 2'd2 && e_in)
            rbuf_raddr = (sel_code * 16'd16384) + (ey * 16'd128) + ex;
        else if (mode == 2'd1 && any_win)
            rbuf_raddr = (win_sel * 16'd16384) + (wy * 16'd128) + wx;
        else
            rbuf_raddr = 16'd0;
    end

    // bounding box + finder dots (registered 1 cycle to align with rbuf_q)
    reg bbox_r, dot_r, win_r, big_r;
    reg [7:0] live_r, live_g, live_b;
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            bbox_r <= 1'b0;
            dot_r  <= 1'b0;
            win_r  <= 1'b0;
            big_r  <= 1'b0;
            live_r <= 8'h00;
            live_g <= 8'h00;
            live_b <= 8'h00;
        end
        else begin
            live_r <= pg_r;
            live_g <= pg_g;
            live_b <= pg_b;
            bbox_r <= bbox_hit;
            dot_r  <= dot_hit;
            win_r  <= (mode == 2'd1) && any_win;
            big_r  <= (mode == 2'd2) && e_in;
        end
    end

    // bbox/dot hit (combinational over the captured quads)
    reg bbox_hit, dot_hit;
    integer qi;
    always @(*) begin
        bbox_hit = 1'b0;
        dot_hit  = 1'b0;
        for (qi = 0; qi < 4; qi = qi + 1) begin
            if (qi < n_quads) begin
                // bounding box of the 4 corners
                if (($signed(px) >= qminx(qi)) && ($signed(px) <= qmaxx(qi)) &&
                    ($signed(py) >= qminy(qi)) && ($signed(py) <= qmaxy(qi))) begin
                    if (($signed(px) - qminx(qi) < 12'sd2) ||
                        (qmaxx(qi) - $signed(px) < 12'sd2) ||
                        ($signed(py) - qminy(qi) < 12'sd2) ||
                        (qmaxy(qi) - $signed(py) < 12'sd2))
                        bbox_hit = 1'b1;
                end
                if (abs11(px, qtlx[qi]) <= 11'd2 && abs11(py, qtly[qi]) <= 11'd2)
                    dot_hit = 1'b1;
                if (abs11(px, qtrx[qi]) <= 11'd2 && abs11(py, qtry[qi]) <= 11'd2)
                    dot_hit = 1'b1;
                if (abs11(px, qblx[qi]) <= 11'd2 && abs11(py, qbly[qi]) <= 11'd2)
                    dot_hit = 1'b1;
            end
        end
    end

    function [10:0] abs11;
        input [10:0] a;
        input signed [11:0] b;
        reg signed [12:0] d;
        begin
            d = $signed({1'b0, a}) - b;
            abs11 = (d < 0) ? -d : d;
        end
    endfunction

    function signed [11:0] qminx;
        input [2:0] i;
        reg signed [11:0] m;
        begin
            m = qtlx[i];
            if (qtrx[i] < m) m = qtrx[i];
            if (qblx[i] < m) m = qblx[i];
            if (qtrx[i] + qblx[i] - qtlx[i] < m) m = qtrx[i] + qblx[i] - qtlx[i];
            qminx = m;
        end
    endfunction
    function signed [11:0] qmaxx;
        input [2:0] i;
        reg signed [11:0] m;
        begin
            m = qtlx[i];
            if (qtrx[i] > m) m = qtrx[i];
            if (qblx[i] > m) m = qblx[i];
            if (qtrx[i] + qblx[i] - qtlx[i] > m) m = qtrx[i] + qblx[i] - qtlx[i];
            qmaxx = m;
        end
    endfunction
    function signed [11:0] qminy;
        input [2:0] i;
        reg signed [11:0] m;
        begin
            m = qtly[i];
            if (qtry[i] < m) m = qtry[i];
            if (qbly[i] < m) m = qbly[i];
            if (qtry[i] + qbly[i] - qtly[i] < m) m = qtry[i] + qbly[i] - qtly[i];
            qminy = m;
        end
    endfunction
    function signed [11:0] qmaxy;
        input [2:0] i;
        reg signed [11:0] m;
        begin
            m = qtly[i];
            if (qtry[i] > m) m = qtry[i];
            if (qbly[i] > m) m = qbly[i];
            if (qtry[i] + qbly[i] - qtly[i] > m) m = qtry[i] + qbly[i] - qtly[i];
            qmaxy = m;
        end
    endfunction

    // final pixel mux (registered)
    reg [7:0] disp_r_r, disp_g_r, disp_b_r;
    always @(posedge clk_9m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            disp_r_r <= 8'h00;
            disp_g_r <= 8'h00;
            disp_b_r <= 8'h00;
        end
        else begin
            if (big_r) begin
                disp_r_r <= rbuf_q ? 8'h00 : 8'hFF;
                disp_g_r <= rbuf_q ? 8'h00 : 8'hFF;
                disp_b_r <= rbuf_q ? 8'h00 : 8'hFF;
            end
            else if (win_r) begin
                disp_r_r <= rbuf_q ? 8'h00 : 8'hFF;
                disp_g_r <= rbuf_q ? 8'h00 : 8'hFF;
                disp_b_r <= rbuf_q ? 8'h00 : 8'hFF;
            end
            else if (dot_r) begin
                disp_r_r <= 8'h00;
                disp_g_r <= 8'hFF;
                disp_b_r <= 8'h00;
            end
            else if (bbox_r && (mode != 2'd2)) begin
                disp_r_r <= 8'h00;
                disp_g_r <= 8'hFF;
                disp_b_r <= 8'h00;
            end
            else begin
                disp_r_r <= live_r;
                disp_g_r <= live_g;
                disp_b_r <= live_b;
            end
        end
    end

    assign disp_r = disp_r_r;
    assign disp_g = disp_g_r;
    assign disp_b = disp_b_r;

    // LEDs: detected code count
    assign led = {1'b0, n_quads};

endmodule
