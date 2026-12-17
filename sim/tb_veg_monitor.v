// tb_veg_monitor | Full 1024x480 pixel/ROI/OSD verification + multi-period Section 2 state machine testbench
`timescale 1ns / 1ps
`include "stitch_params.vh"

module tb_veg_monitor #(parameter FIELD_MODE = 1'b1);
`ifndef VEG_STATE_ONLY
    wire frames_done, timer_done;
    veg_frame_checks frame_cases(.done(frames_done));
    veg_timer_checks timer_cases(.done(timer_done));
`endif
    reg clk = 1'b0;
    always #1 clk = ~clk;

    task die;
        input [511:0] msg;
        begin
            $display("tb_veg_monitor FAIL: %0s", msg);
            $finish;
        end
    endtask

    // -------------------------------------------------------------------------
`ifndef VEG_STATE_ONLY
    // Instance A: Full 1024x480 DUT + osd_overlay integration
    // -------------------------------------------------------------------------
    reg         f_rst_n = 1'b0;
    reg         f_vs = 1'b0, f_hs = 1'b0, f_de = 1'b0, f_pano = 1'b0, f_vmask = 1'b0;
    reg  [11:0] f_x = 0, f_y = 0;
    reg  [10:0] f_px = 0;
    reg  [9:0]  f_py = 0;
    reg  [23:0] f_rgb = 0;
    reg  [1:0]  f_view = `VIEW_PANO;
    reg         f_auto_busy = 1'b0, f_fresh = 1'b0, f_base_confirm = 1'b0;
    reg         f_en_osd = 1'b1, f_base_armed = 1'b0;

    wire [35:0]  f_state;
    wire [125:0] f_cov;
    wire [17:0]  f_valid;
    wire [1:0]   f_phase;
    wire         f_paused;
    wire [6:0]   f_period;
    wire [3:0]   f_samp;
    wire [4:0]   f_rcnt, f_ycnt, f_gcnt;

    veg_monitor #(.FIELD_MODE(FIELD_MODE), .PANO_W(1024), .PANO_H(480), .SEC_CYC(10)) mon_full (
        .clk_vout(clk), .rst_vout_n(f_rst_n),
        .blend_vsync(f_vs), .blend_de(f_de), .blend_in_pano(f_pano), .blend_valid_mask(f_vmask),
        .blend_pano_x(f_px), .blend_pano_y(f_py), .blend_rgb(f_rgb),
        .view_mode(f_view), .auto_busy(f_auto_busy),
        .scan_vsync(f_vs), .geometry_changed(1'b0),
        .disp_fresh_toggle(f_fresh), .base_confirm(f_base_confirm),
        .veg_cell_state(f_state), .veg_cell_cov(f_cov), .veg_cell_valid(f_valid),
        .veg_phase(f_phase), .veg_paused(f_paused), .veg_period(f_period), .veg_sample_idx(f_samp),
        .veg_red_cnt(f_rcnt), .veg_yel_cnt(f_ycnt), .veg_gry_cnt(f_gcnt)
    );

    wire [23:0] f_osd_rgb, f_osd_l_rgb, f_osd_r_rgb;
    wire        f_osd_de;
    localparam [23:0] L_RAW = 24'h123456, R_RAW = 24'habcdef, P_GRAY = 24'h5a5a5a;

    osd_overlay #(.BOTTOM_Y(12'd528), .PANO_W(1024), .PANO_H(480)) osd_full (
        .clk_ctrl(clk), .rst_ctrl_n(f_rst_n),
        .clk_vout(clk), .rst_vout_n(f_rst_n),
        .en_osd(f_en_osd), .view_mode(f_view), .blend_mode(2'd2), .en_color_comp(1'b1),
        .auto_status_vout(2'd2), .eth_link_up(1'b1),
        .cam_fps_val(8'd60), .pair_fps_val(8'd60), .out_fps_val(8'd60),
        .cam_sync_line_err(8'd0), .cam_sync_ok(1'b1), .stat_luma_diff(8'd0),
        .veg_cell_state(f_state), .veg_cell_cov(f_cov), .veg_cell_valid(f_valid),
        .veg_phase(f_phase), .veg_paused(f_paused), .veg_base_armed(f_base_armed),
        .veg_period(f_period), .veg_sample_idx(f_samp),
        .veg_red_cnt(f_rcnt), .veg_yel_cnt(f_ycnt), .veg_gry_cnt(f_gcnt),
        .blend_vsync(f_vs), .blend_hsync(f_hs), .blend_de(f_de),
        .blend_x(f_x), .blend_y(f_y), .blend_in_pano(f_pano),
        .blend_pano_x(f_px), .blend_pano_y(f_py), .blend_rgb(f_rgb),
        .blend_l_rgb(L_RAW), .blend_r_rgb(R_RAW), .blend_valid_mask(f_vmask),
        .blend_on_seam(1'b0), .blend_dp_used(1'b1),
        .osd_vsync(), .osd_hsync(), .osd_de(f_osd_de), .osd_rgb(f_osd_rgb),
        .osd_l_rgb(f_osd_l_rgb), .osd_r_rgb(f_osd_r_rgb),
        .osd_valid_mask(), .osd_on_seam()
    );

    // -------------------------------------------------------------------------
`endif
    // Instance B: Scaled 192x36 DUT (CELL_W=24, CELL_H=12, INNER=20x8=160, MIN_V=144)
    // Used for exhaustive fast multi-period median & Section 2 state tests
    // -------------------------------------------------------------------------
    reg         s_rst_n = 1'b0;
    reg         s_vs = 1'b0, s_de = 1'b0, s_pano = 1'b0, s_vmask = 1'b0;
    reg  [10:0] s_px = 0;
    reg  [9:0]  s_py = 0;
    reg  [23:0] s_rgb = 0;
    reg  [1:0]  s_view = `VIEW_PANO;
    reg         s_auto_busy = 1'b0, s_fresh = 1'b0, s_base_confirm = 1'b0;

    wire [35:0]  s_state;
    wire [125:0] s_cov;
    wire [17:0]  s_valid;
    wire [1:0]   s_phase;
    wire         s_paused;
    wire [6:0]   s_period;
    wire [3:0]   s_samp;
    wire [4:0]   s_rcnt, s_ycnt, s_gcnt;

    veg_monitor #(.FIELD_MODE(FIELD_MODE), .PANO_W(192), .PANO_H(36), .SEC_CYC(8)) mon_scaled (
        .clk_vout(clk), .rst_vout_n(s_rst_n),
        .blend_vsync(s_vs), .blend_de(s_de), .blend_in_pano(s_pano), .blend_valid_mask(s_vmask),
        .blend_pano_x(s_px), .blend_pano_y(s_py), .blend_rgb(s_rgb),
        .view_mode(s_view), .auto_busy(s_auto_busy),
        .scan_vsync(s_vs), .geometry_changed(1'b0),
        .disp_fresh_toggle(s_fresh), .base_confirm(s_base_confirm),
        .veg_cell_state(s_state), .veg_cell_cov(s_cov), .veg_cell_valid(s_valid),
        .veg_phase(s_phase), .veg_paused(s_paused), .veg_period(s_period), .veg_sample_idx(s_samp),
        .veg_red_cnt(s_rcnt), .veg_yel_cnt(s_ycnt), .veg_gry_cnt(s_gcnt)
    );

`ifndef VEG_STATE_ONLY
    integer full_bar_hits = 0, full_border_hits = 0, full_badge_hits = 0;

    task prime_full_vs;
        input reg flip_fresh;
        input reg next_osd;
        input [1:0] next_view;
        input reg next_armed;
        begin
            f_de = 0; f_pano = 0; f_vmask = 0;
            @(negedge clk);
            f_en_osd = next_osd; f_view = next_view; f_base_armed = next_armed;
            f_vs = 1;
            repeat (2) @(negedge clk);
            if (flip_fresh) f_fresh = ~f_fresh;
            repeat (10) @(negedge clk);
            while (mon_full.fsm_state != 0) @(negedge clk);
            @(negedge clk);
            f_vs = 0;
            repeat (4) @(negedge clk);
        end
    endtask

    task full_frame;
        input integer pattern; // 0=threshold/boundary, 1=osd check, 2=left-only, 3=right-only, 4=pano-union
        input reg next_osd;
        input [1:0] next_view;
        input reg next_armed;
        input reg next_flip_fresh;
        integer row, col, py, cr, cc, lx, ly, ilx, ily, p_idx;
        reg [23:0] bg;
        reg saw_demo, saw_arm, saw_a1_fg, saw_b5_fg;
        begin
            saw_demo = 0; saw_arm = 0; saw_a1_fg = 0; saw_b5_fg = 0;
            for (row = 0; row < 600; row = row + 1) begin
                f_y = row[11:0];
                f_pano = (row >= 48 && row < 528);
                py = row - 48;
                f_py = f_pano ? py[9:0] : 10'd0;
                for (col = 0; col < 1024; col = col + 1) begin
                    f_x = col[11:0];
                    f_px = col[10:0];
                    f_de = 1'b1;
                    f_vmask = 1'b1;
                    bg = 24'h10f010; // non-ROI bright green: must NOT affect any cell!

                    if (f_pano) begin
                        if (pattern == 2) f_vmask = (col >= 101 && col <= 781);
                        else if (pattern == 3) f_vmask = (col >= 242 && col <= 922);
                        else if (pattern == 4) f_vmask = (col >= 101 && col <= 922);

                        if (col >= 128 && col < 896 && py >= 48 && py < 432) begin
                            cc = (col - 128) >> 7;
                            cr = (py - 48) >> 7;
                            lx = col - 128 - (cc << 7);
                            ly = py - 48 - (cr << 7);
                            if (lx >= 8 && lx < 120 && ly >= 8 && ly < 120) begin
                                ilx = lx - 8;
                                ily = ly - 8;
                                p_idx = ily * 112 + ilx;
                                bg = (p_idx < 7526) ? 24'h3c783c : 24'h5a5a5a; // default 60% valid
                                if (pattern == 0) begin
                                    if (cr == 0 && cc == 1) begin // A2 exact threshold boundary
                                        if (p_idx < 500)       bg = 24'h142018; // Y=27 (<28, invalid)
                                        else if (p_idx < 1000) bg = 24'hdcfce0; // Y=236 (>235, invalid)
                                        else if (p_idx < 2000) bg = 24'h506461; // Y=94, 2G-R-B=23 (<24)
                                        else if (p_idx < 3000) bg = 24'h6e6e28; // Y=92, 2G-R-B=70, G==R
                                        else if (p_idx < 7772) bg = 24'h3c783c; // 4772 green
                                        else                   bg = 24'h5a5a5a; // 4772 neutral -> K=4772, V=11544 => 41%
                                    end else if (cr == 1 && cc == 3) begin // B4: V=11290 exact boundary
                                        if (p_idx < 1254)      bg = 24'h141414; // Y=20 invalid
                                        else if (p_idx < 8028) bg = 24'h3c783c; // 6774 green
                                        else                   bg = 24'h5a5a5a; // 4516 grey -> 60%
                                    end else if (cr == 1 && cc == 4) begin // B5: V=11289 (missing)
                                        if (p_idx < 1255)      bg = 24'h141414;
                                        else if (p_idx < 8029) bg = 24'h3c783c;
                                        else                   bg = 24'h5a5a5a;
                                    end else if (cr == 2 && cc == 5) begin // C6: mask off half cell
                                        if (ily < 60) f_vmask = 1'b0;
                                    end
                                end
                            end
                        end
                    end

                    f_rgb = bg;
                    @(negedge clk);
                    // f_osd_rgb reflects the pixel driven on the clock edge just elapsed
                    if (pattern == 1) begin
                        if (row < 48 && col >= 70*8 && col < 82*8 && f_osd_rgb == 24'hffffff) begin
                            saw_demo = 1'b1; full_bar_hits = full_bar_hits + 1;
                        end
                        if (row >= 528 && col >= 70*8 && col < 80*8 && f_osd_rgb == 24'hffffff) begin
                            saw_arm = 1'b1; full_bar_hits = full_bar_hits + 1;
                        end
                        if (f_en_osd && f_view == `VIEW_PANO) begin
                            // Check A1 green border & B5 grey thick border + badge glyphs
                            if (py == 48 && col == 128 && f_osd_rgb !== 24'h38ed88)
                                die("osd_full expected A1 green border");
                            if (py == 48 && col == 128) full_border_hits = full_border_hits + 1;
                            if (py == 178 && col == 642 && f_osd_rgb !== 24'h9098a0)
                                die("osd_full expected B5 thick grey border");
                            if (py == 178 && col == 642) full_border_hits = full_border_hits + 1;
                            // Inside A1 badge (col=132..187, py=52..67)
                            if (py >= 52 && py <= 67 && col >= 132 && col <= 187 && f_osd_rgb == 24'hffffff) begin
                                saw_a1_fg = 1'b1; full_badge_hits = full_badge_hits + 1;
                            end
                            // Inside B5 badge (col=644..699, py=180..195)
                            if (py >= 180 && py <= 195 && col >= 644 && col <= 699 && f_osd_rgb == 24'hffffff) begin
                                saw_b5_fg = 1'b1; full_badge_hits = full_badge_hits + 1;
                            end
                        end else if (f_pano) begin
                            if (f_view == `VIEW_LEFT && f_osd_rgb !== L_RAW) die("VIEW_LEFT OSD leak");
                            if (f_view == `VIEW_RIGHT && f_osd_rgb !== R_RAW) die("VIEW_RIGHT OSD leak");
                            if (!f_en_osd && f_view == `VIEW_PANO && f_osd_rgb !== bg) die("OSD off leak");
                        end
                    end
                end
                f_de = 0; f_pano = 0; f_vmask = 0;
                repeat (4) @(negedge clk);
            end
            if (pattern == 1 && !saw_demo) die("missing DEMO top-bar ink");
            if (pattern == 1 && f_base_armed && !saw_arm) die("missing BASE? bottom-bar ink");
            if (pattern == 1 && f_en_osd && f_view == `VIEW_PANO && (!saw_a1_fg || !saw_b5_fg))
                die("missing A1/B5 badge ink on osd_full");
            // Single trailing VSYNC terminates active frame and primes next frame's freshness
            prime_full_vs(next_flip_fresh, next_osd, next_view, next_armed);
        end
    endtask

    // -------------------------------------------------------------------------
`endif
    // Scaled 192x36 frame driver: cell_cov[0..17] = -1 for missing (<MIN_V), 0..100
    // -------------------------------------------------------------------------
    integer sc_target [0:17];

    task prime_scaled_vs;
        input reg flip_fresh;
        begin
            s_de = 0; s_pano = 0; s_vmask = 0;
            @(negedge clk);
            s_vs = 1'b1;
            repeat (2) @(negedge clk);
            if (flip_fresh) s_fresh = ~s_fresh;
            repeat (10) @(negedge clk);
            while (mon_scaled.fsm_state != 0) @(negedge clk);
            @(negedge clk);
            s_vs = 1'b0;
            repeat (4) @(negedge clk);
        end
    endtask

    task send_scaled_frame;
        input reg next_flip_fresh;
        integer row, col, cc, cr, lx, ly, ilx, ily, p_idx, idx, tgt, green_n;
        begin
            for (row = 0; row < 36; row = row + 1) begin
                s_py = row[9:0];
                s_pano = 1'b1;
                cr = row / 12;
                ly = row - cr * 12;
                for (col = 0; col < 192; col = col + 1) begin
                    s_px = col[10:0];
                    s_de = 1'b1;
                    s_vmask = 1'b1;
                    s_rgb = 24'h10f010; // non-ROI & border ring ignored
                    if (col >= 24 && col < 168) begin
                        cc = (col - 24) / 24;
                        lx = col - 24 - cc * 24;
                        idx = cr * 6 + cc;
                        tgt = sc_target[idx];
                        if (lx >= 2 && lx < 22 && ly >= 2 && ly < 10) begin
                            ilx = lx - 2;
                            ily = ly - 2;
                            p_idx = ily * 20 + ilx;
                            if (tgt < 0) begin
                                // 40 dark pixels (< MIN_VALID_V=144 out of 160) -> V=120 => missing
                                s_rgb = (p_idx < 40) ? 24'h101010 : 24'h3c783c;
                            end else begin
                                green_n = (tgt * 160 + 50) / 100;
                                s_rgb = (p_idx < green_n) ? 24'h3c783c : 24'h5a5a5a;
                            end
                        end
                    end
                    @(negedge clk);
                end
                s_de = 1'b0; s_pano = 1'b0; s_vmask = 1'b0;
                repeat (2) @(negedge clk);
            end
            // Single trailing VSYNC: divides/publishes current frame & primes next frame
            prime_scaled_vs(next_flip_fresh);
        end
    endtask

    task run_period;
        input reg [17:0] force_miss_first3;
        integer k, j, b4_saved, c5_saved, c3_saved;
        begin
            b4_saved = sc_target[9];
            c5_saved = sc_target[16];
            c3_saved = sc_target[14];
            for (k = 0; k < 10; k = k + 1) begin
                // Exercise median outlier immunity & 8/10 valid threshold
                if (force_miss_first3[0]) begin
                    // Test B4 10-sample median: insert 2 low + 2 high outliers around b4_saved
                    if (k < 2) sc_target[9] = 5;
                    else if (k >= 8) sc_target[9] = 95;
                    else sc_target[9] = b4_saved;
                end
                if (force_miss_first3[1]) begin
                    // Test C5: 8 valid + 2 missing -> valid median
                    sc_target[16] = (k < 2) ? -1 : c5_saved;
                end
                if (force_miss_first3[2]) begin
                    // Test C3: 7 valid + 3 missing -> period MISSING
                    sc_target[14] = (k < 3) ? -1 : c3_saved;
                end
                // Ensure 1s timer arms before sample frame
                repeat (16) @(negedge clk);
                send_scaled_frame(1'b1);
            end
            sc_target[9]  = b4_saved;
            sc_target[16] = c5_saved;
            sc_target[14] = c3_saved;
        end
    endtask

    function [1:0] get_state;
        input [35:0] packed_s;
        input integer c;
        begin
            get_state = (packed_s >> (c * 2)) & 2'd3;
        end
    endfunction

    function [6:0] get_cov;
        input [125:0] packed_c;
        input integer c;
        begin
            get_cov = (packed_c >> (c * 7)) & 7'h7f;
        end
    endfunction

    integer c, valid_cnt;
    integer saved_ticks;

    initial begin
        // ---------------------------------------------------------------------
        // Part A: Full 1024x480 accuracy & single-vs-pano test
        // ---------------------------------------------------------------------
        repeat (6) @(negedge clk);
        s_rst_n = 1'b1;
`ifdef VEG_STATE_ONLY
        repeat (4) @(negedge clk);
`else
        f_rst_n = 1'b1;
        repeat (4) @(negedge clk);

        if (f_paused !== 1'b1) die("expected initial paused before first fresh frame");
        prime_full_vs(1'b1, 1'b1, `VIEW_PANO, 1'b0);
        if (f_paused !== 1'b0) die("expected unpaused after priming fresh frame");
        full_frame(0, 1'b1, `VIEW_PANO, 1'b1, 1'b1);
        if (f_paused !== 1'b0 || f_phase !== 2'd0) die("expected unpaused LIVE phase after fresh frame");
        if (f_valid[0] !== 1'b1 || get_cov(f_cov, 0) !== 7'd60) die("A1 exact 60% failed");
        if (f_valid[1] !== 1'b1 || get_cov(f_cov, 1) !== 7'd41) die("A2 Y/ExG threshold boundary failed");
        if (f_valid[9] !== 1'b1 || get_cov(f_cov, 9) !== 7'd60) die("B4 V=11290 boundary failed");
        if (f_valid[10] !== 1'b0 || get_state(f_state, 10) !== 2'd3) die("B5 V=11289 missing boundary failed");
        if (f_valid[17] !== 1'b0 || get_state(f_state, 17) !== 2'd3) die("C6 masked missing failed");
        if ({f_rcnt, f_ycnt, f_gcnt} !== {5'd0, 5'd0, 5'd2}) die("LIVE R/Y/G count mismatch");

        // Verify osd_full rendering at 1024x600 (DEMO LIVE, BASE? KEY6, A1 badge, B5 grey box)
        full_frame(1, 1'b1, `VIEW_LEFT, 1'b0, 1'b1);
        full_frame(1, 1'b0, `VIEW_PANO, 1'b0, 1'b1);
        full_frame(1, 1'b1, `VIEW_PANO, 1'b0, 1'b1);

        // Single-eye vs panorama 15 vs 18 cell check
        full_frame(2, 1'b1, `VIEW_PANO, 1'b0, 1'b1);
        valid_cnt = 0;
        for (c = 0; c < 18; c = c + 1) if (f_valid[c]) valid_cnt = valid_cnt + 1;
        if (valid_cnt !== 15 || f_valid[5] || f_valid[11] || f_valid[17])
            die("left-only camera must cover 15 complete cells (cols 1..5)");

        full_frame(3, 1'b1, `VIEW_PANO, 1'b0, 1'b1);
        valid_cnt = 0;
        for (c = 0; c < 18; c = c + 1) if (f_valid[c]) valid_cnt = valid_cnt + 1;
        if (valid_cnt !== 15 || f_valid[0] || f_valid[6] || f_valid[12])
            die("right-only camera must cover 15 complete cells (cols 2..6)");

        full_frame(4, 1'b1, `VIEW_PANO, 1'b0, 1'b1);
        if (f_valid !== 18'h3ffff) die("panorama must cover all 18 complete cells");

        // ---------------------------------------------------------------------
`endif
        // Part B: Multi-period Section 2 state transitions + median + pause
        // ---------------------------------------------------------------------
        for (c = 0; c < 18; c = c + 1) sc_target[c] = 60;
        // Unlock initial fresh state
        prime_scaled_vs(1'b1);
        if (s_paused !== 1'b0) die("scaled DUT expected unpaused after priming");

        // Set T0 targets: A1(0)=planned missing, A6(5)=23, B2(7)=23, B4(9)=60, C1(12)=60, C2(13)=55, C3(14)=60, C5(16)=60
        sc_target[0]  = 50; // overridden below during base
        sc_target[5]  = 23;
        sc_target[7]  = 23;
        sc_target[9]  = 60;
        sc_target[12] = 60;
        sc_target[13] = 55;
        sc_target[14] = 60;
        sc_target[16] = 60;

        @(negedge clk); s_base_confirm = 1'b1; @(negedge clk); s_base_confirm = 1'b0;
        if (s_phase !== 2'd1) die("base_confirm did not enter PHASE_BASE");
        // Make A1(0) fail 3/10 samples during baseline -> excluded planned empty cell
        for (c = 0; c < 10; c = c + 1) begin
            sc_target[0] = (c < 3) ? -1 : 60;
            repeat (16) @(negedge clk);
            send_scaled_frame(1'b1);
        end
        sc_target[0] = 60; // even valid later, remains excluded
        if (s_phase !== 2'd2 || s_period !== 7'd0) die("T0 commit did not enter RUN period 0");
        if (s_valid[0] !== 1'b0 || get_state(s_state, 0) !== 2'd3) die("A1 planned-empty must stay grey");
        if (get_cov(s_cov, 9) !== 7'd60 || get_cov(s_cov, 5) !== 7'd23) die("T0 baseline median mismatch");

        // Pause gating check (VIEW_LEFT, VIEW_RIGHT, auto_busy, no_new_frame)
        @(negedge clk); s_view = `VIEW_LEFT; @(negedge clk);
        if (!s_paused) die("VIEW_LEFT must pause");
        saved_ticks = mon_scaled.sec_ticks;
        sc_target[9] = 0; // poison frame while paused - must be ignored!
        send_scaled_frame(1'b1);
        if (mon_scaled.sec_ticks !== saved_ticks) die("sec_ticks advanced while VIEW_LEFT paused");

        @(negedge clk); s_view = `VIEW_RIGHT; @(negedge clk);
        if (!s_paused) die("VIEW_RIGHT must pause");
        send_scaled_frame(1'b1);

        @(negedge clk); s_view = `VIEW_PANO; s_auto_busy = 1'b1; @(negedge clk);
        if (!s_paused) die("auto_busy must pause");
        send_scaled_frame(1'b0); // trailing prime_scaled_vs(0) finishes auto_busy frame and sets stale_cnt=1

        // No-new-frame check: next prime_scaled_vs(0) shifts stale_cnt 1->2 (no_new_frame=1, cur_frame_fresh=0)
        @(negedge clk); s_auto_busy = 1'b0;
        prime_scaled_vs(1'b0); // stale 2 -> no_new_frame=1, cur_frame_fresh=0
        if (!s_paused) die("no_new_frame must assert after 2 stale frames");
        send_scaled_frame(1'b1); // runs poisoned B4=0 with cur_frame_fresh==0 (ignored!) & trailing flip recovers next frame
        if (s_paused) die("fresh frame must clear no_new_frame");
        if (get_cov(s_cov, 9) !== 7'd60) die("poisoned stale frame altered B4 coverage");
        sc_target[9] = 60;
        if (s_samp !== 4'd0) die("pause tests leaked into sample slot");

        // --- Period 1 ---
        // B4:44 (median w/ outliers), A6:22, B2:22, C5:61 (8 valid + 2 miss), C2:54, C1:44, C3:40
        sc_target[9] = 44; sc_target[5] = 22; sc_target[7] = 22;
        sc_target[16] = 61; sc_target[13] = 54; sc_target[12] = 44; sc_target[14] = 40;
        run_period(18'b00_0000_0000_0000_0011); // outlier median on B4, 8/10 valid on C5
        if (s_period !== 7'd1) die("period 1 counter mismatch");
        if (get_state(s_state, 9) !== 2'd1 || get_cov(s_cov, 9) !== 7'd44) die("P1 B4 watch/median failed");
        if (get_state(s_state, 5) !== 2'd1 || get_state(s_state, 7) !== 2'd1) die("P1 A6/B2 watch failed");
        if (get_state(s_state, 16) !== 2'd0 || get_cov(s_cov, 16) !== 7'd61) die("P1 C5 8/10 valid failed");
        if (get_state(s_state, 12) !== 2'd1 || get_state(s_state, 14) !== 2'd1) die("P1 C1/C3 watch failed");

        // --- Period 2 ---
        // B4:31, A6:22, B2:24, C5:60, C2:56, C1:MISSING (breaks drop streak!), C3:30
        sc_target[9] = 31; sc_target[5] = 22; sc_target[7] = 24;
        sc_target[16] = 60; sc_target[13] = 56; sc_target[12] = -1; sc_target[14] = 30;
        run_period(18'd0);
        if (get_state(s_state, 9) !== 2'd1 || get_state(s_state, 5) !== 2'd1) die("P2 B4/A6 should still be WATCH");
        if (s_valid[12] !== 1'b0 || get_state(s_state, 12) !== 2'd3) die("P2 C1 missing state failed");
        if (s_gcnt !== 5'd2 || s_ycnt !== 5'd4 || s_rcnt !== 5'd0) die("P2 R/Y/G totals mismatch");

        // --- Period 3 ---
        // B4:22 -> RED; A6:24 -> WATCH (legacy RED); B2:27 (27-22=5 >=5) -> stays WATCH;
        // C5:42 -> WATCH; C1:31 (restarts streak=1 -> stays WATCH); C3:7/10 missing -> GREY
        sc_target[9] = 22; sc_target[5] = 24; sc_target[7] = 27;
        sc_target[16] = 42; sc_target[13] = 55; sc_target[14] = 20; sc_target[12] = 31;
        run_period(18'b00_0000_0000_0000_0100); // force_miss_first3[2] tests C3(14) 7/10 missing -> GREY
        if (get_state(s_state, 9) !== 2'd2) die("P3 B4 expected RED");
        if (get_state(s_state, 5) !== (FIELD_MODE ? 2'd1 : 2'd2)) die("P3 sparse baseline A6");
        if (get_state(s_state, 7) !== 2'd1) die("P3 B2 expected WATCH (22->24->27 gain==5)");
        if (get_state(s_state, 16) !== 2'd1) die("P3 C5 expected WATCH");
        if (get_state(s_state, 12) !== 2'd1) die("P3 C1 expected WATCH (streak interrupted by missing)");
        if (get_state(s_state, 14) !== 2'd3 || s_valid[14] !== 1'b0) die("P3 C3 7/10 must be MISSING");

        // --- Period 4 ---
        // Now verify missing->recover preserves PRIOR record & B4/A6 1-period recovery (legacy stays RED)
        // C2=-1 (missing), C3=52 (rec_ok=1 since 52+10>60, was WATCH before P3 miss -> stays WATCH in P4!),
        // B4=58 and A6=36: first recovery
        sc_target[9] = 58; sc_target[5] = 36; sc_target[7] = 58;
        sc_target[13] = -1; sc_target[14] = 52; sc_target[16] = 60; sc_target[12] = 58;
        run_period(18'd0);
        if (get_state(s_state, 9) !== (FIELD_MODE ? 2'd1 : 2'd2) ||
            get_state(s_state, 5) !== (FIELD_MODE ? 2'd1 : 2'd2))
            die("P4 first recovery period");
        if (s_valid[13] !== 1'b0 || get_state(s_state, 13) !== 2'd3)
            die("P4 C2 missing failed");
        if (get_state(s_state, 14) !== 2'd1)
            die("P4 C3 must retain prior WATCH record across missing gap");

        // --- Period 5 ---
        // B4=59, A6=38, C3=55, C5=61, C2=54, C1=59 -> consecutive period 2 of recovery clears RED/WATCH!
        sc_target[9] = 59; sc_target[5] = 38; sc_target[7] = 59;
        sc_target[13] = 54; sc_target[14] = 55; sc_target[16] = 61; sc_target[12] = 59;
        run_period(18'd0);
        if (get_state(s_state, 9) !== 2'd0 || get_state(s_state, 5) !== 2'd0)
            die("P5 2 consecutive recoveries must clear B4 and A6 to NORMAL");
        if (get_state(s_state, 14) !== 2'd0 || get_state(s_state, 12) !== 2'd0)
            die("P5 consecutive recovery must clear C3 and C1");
        if (s_valid[13] !== 1'b1 || get_cov(s_cov, 13) !== 7'd54 || get_state(s_state, 13) !== 2'd0)
            die("P5 C2 return from missing failed");
        if (s_rcnt !== 5'd0 || s_ycnt !== 5'd0 || s_gcnt !== 5'd1)
            die("P5 only planned-empty A1 should remain grey");

        // Also test missing AFTER RED (C3 goes 3x drop -> RED -> missing -> partial recovery)
        sc_target[14] = 40; run_period(18'd0);
        sc_target[14] = 35; run_period(18'd0);
        sc_target[14] = 25; run_period(18'd0);
        if (get_state(s_state, 14) !== 2'd2) die("C3 3x drop should be RED");
        sc_target[14] = -1; run_period(18'd0);
        if (get_state(s_state, 14) !== 2'd3) die("C3 missing should display grey");
        sc_target[14] = 48; run_period(18'd0); // < T0-10? Wait T0=60 => 48+10=58 <= 60 (fails recovery!)
        if (get_state(s_state, 14) !== (FIELD_MODE ? 2'd1 : 2'd2)) die("C3 after missing");
        // Reproduce a strong decline with 35% remaining, then an actual
        // low-cover sequence followed by one and two recovery periods.
        sc_target[9] = 35;
        repeat (3) run_period(18'd0);
        if (get_state(s_state,9) !== (FIELD_MODE ? 2'd1 : 2'd2)) die("35% after T0=60");
        sc_target[9] = 15;
        repeat (3) run_period(18'd0);
        if (get_state(s_state,9) !== 2'd2) die("sustained loss must still alert");
        sc_target[9] = 35;
        run_period(18'd0);
        if (get_state(s_state,9) !== (FIELD_MODE ? 2'd1 : 2'd2)) die("red returning to 35%");
        sc_target[9] = 58;
        repeat (2) run_period(18'd0);
        if (get_state(s_state,9) !== 2'd0) die("two good periods must clear watch");

`ifdef VEG_STATE_ONLY
        $display("VEG_STATE_ONLY PASS FIELD_MODE=%0d",FIELD_MODE);
`else
        wait(frames_done && timer_done);
        $display("tb_veg_monitor PASS full_1024x480_roi=112x112 min_valid=11290 single_15_pano_18=1 median10_8of10=1 sec2_states=all pause_gates=4 osd_bar_hits=%0d osd_border_hits=%0d osd_badge_hits=%0d",
                 full_bar_hits, full_border_hits, full_badge_hits);
`endif
        $finish;
    end
endmodule
