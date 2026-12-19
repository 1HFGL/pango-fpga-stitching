//==============================================================================
// Testbench  : tb_opt_ctrl
// Description: Verifies lab-only optical closed-loop control (OPT_CTRL_EN=1):
//   Part A - Standalone opt_ctrl_rx physical robustness at full 640x480:
//            scale sweep u=4/6/8/9, keystone 7->9, roll +-6 deg, glare ramp +
//            desk clutter, 11x8 checkerboards & PRBS zero-false-trigger, and
//            card_consumed single-shot lock (force=0, force=1, 4-frame re-arm).
//   Part B - Full mes50hp_board_top #(OPT_CTRL_EN=1) closed-loop:
//            DVP optical card -> opt_ctrl_rx -> opt_ctrl_hub -> calib_param_reg
//            / sccb_dual_master / board_hmi_ctrl / color_equalizer / veg_monitor
//            -> opt_vout_bridge -> osd_overlay -> real hdmi_rgb 64-bit B&W
//            telemetry strip decode (magic, seq, status, telem_sel, data, crc8).
//   Part C - Lab MS7200 HDMI_IN1 digital command RX (OPT_CTRL_EN=1, OPT_HDMI_RX=1):
//            opt_ms7200_init I2C 0xB2 connect/256B EDID checksum/HPD/lock/relock +
//            top_dual_stitch #(OPT_HDMI_RX=1) across 640x480, 1024x768, 1280x720
//            (RGB Full & YCbCr Limited 16..235), and 1920x1080 @ 148.5 MHz +
//            default VBLANK_EOF_CYC=4096 check & checkerboard false-trigger guard.
//==============================================================================
`timescale 1ns/1ps
`include "stitch_params.vh"

module tb_opt_ctrl;

    // -------------------------------------------------------------------------
    // Shared CRC helpers (bit-exact with RTL & scripts/opt_ctrl_bridge.py)
    // -------------------------------------------------------------------------
    function [3:0] fn_crc4;
        input [17:0] bits;
        reg [3:0] c;
        integer k;
        begin
            c = 4'hF;
            for (k = 17; k >= 0; k = k - 1)
                c = (c[3] ^ bits[k]) ? ({c[2:0], 1'b0} ^ 4'h3) : {c[2:0], 1'b0};
            fn_crc4 = c;
        end
    endfunction

    function [15:0] fn_crc16;
        input [47:0] body;
        reg [15:0] c;
        integer k;
        begin
            c = 16'hFFFF;
            for (k = 47; k >= 0; k = k - 1)
                c = (c[15] ^ body[k]) ? ({c[14:0], 1'b0} ^ 16'h1021) : {c[14:0], 1'b0};
            fn_crc16 = c;
        end
    endfunction

    function [7:0] fn_crc8;
        input [55:0] payload;
        reg [7:0] c;
        integer k;
        begin
            c = 8'h00;
            for (k = 55; k >= 0; k = k - 1)
                c = (c[7] ^ payload[k]) ? ({c[6:0], 1'b0} ^ 8'h07) : {c[6:0], 1'b0};
            fn_crc8 = c;
        end
    endfunction

    function [63:0] make_pkt;
        input        force_exec;
        input [5:0]  seq;
        input [7:0]  op_addr;
        input [31:0] data;
        reg [47:0] body;
        begin
            body = {1'b0, force_exec, seq, op_addr, data};
            make_pkt = {body, fn_crc16(body)};
        end
    endfunction

    function [15:0] gray_to_rgb565;
        input [7:0] y;
        begin
            gray_to_rgb565 = {y[7:3], y[7:2], y[7:3]};
        end
    endfunction

    // Precompute 66-unit binary pattern (1=white, 0=black) for one strip
    function [65:0] strip_units;
        input [1:0]  sid;
        input [15:0] slice16;
        reg [21:0] bits22;
        reg [65:0] pat;
        reg        cur_w;
        integer    pos, k;
        begin
            bits22 = {sid, slice16, fn_crc4({sid, slice16})};
            pat = 66'd0;
            // [2B primer][4W quiet][4B:1W:2B:1W Start Sync]
            pat[0] = 1'b0; pat[1] = 1'b0;
            pat[2] = 1'b1; pat[3] = 1'b1; pat[4] = 1'b1; pat[5] = 1'b1;
            pat[6] = 1'b0; pat[7] = 1'b0; pat[8] = 1'b0; pat[9] = 1'b0;
            pat[10] = 1'b1;
            pat[11] = 1'b0; pat[12] = 1'b0;
            pat[13] = 1'b1;
            pos = 14;
            cur_w = 1'b0;
            for (k = 21; k >= 0; k = k - 1) begin
                if (bits22[k] == 1'b0) begin
                    pat[pos]   = cur_w;
                    pat[pos+1] = cur_w;
                    pos = pos + 2;
                    cur_w = !cur_w;
                end else begin
                    pat[pos]   = cur_w;
                    pat[pos+1] = !cur_w;
                    pos = pos + 2;
                end
            end
            // Stop Sync: 3u cur_w + 1u !cur_w + 4u white
            pat[pos]   = cur_w;
            pat[pos+1] = cur_w;
            pat[pos+2] = cur_w;
            pat[pos+3] = !cur_w;
            pat[pos+4] = 1'b1;
            pat[pos+5] = 1'b1;
            pat[pos+6] = 1'b1;
            pat[pos+7] = 1'b1;
            strip_units = pat;
        end
    endfunction

    task fail;
        input [8*96-1:0] msg;
        begin
            $display("tb_opt_ctrl FAIL: %0s", msg);
            $finish;
        end
    endtask

    // =========================================================================
    // PART A: Standalone opt_ctrl_rx physical robustness (full 640x480)
    // =========================================================================
    reg        rx_clk = 1'b0;
    reg        rx_rst_n = 1'b0;
    reg        rx_pv = 1'b0;
    reg [15:0] rx_rgb = 16'd0;
    reg [9:0]  rx_col = 10'd0;
    reg        rx_eof = 1'b0;
    wire [45:0] rx_pkt_out;
    wire        rx_tog_out;

    always #10 rx_clk = ~rx_clk;

    opt_ctrl_rx u_rx_dut (
        .clk_cam    (rx_clk),
        .rst_cam_n  (rx_rst_n),
        .pix_valid  (rx_pv),
        .pix_rgb565 (rx_rgb),
        .pix_col    (rx_col),
        .frame_eof  (rx_eof),
        .tx_pkt     (rx_pkt_out),
        .tx_toggle  (rx_tog_out)
    );

    integer rx_fires = 0;
    reg     rx_tog_prev = 1'b0;
    always @(posedge rx_clk) begin
        if (!rx_rst_n) begin
            rx_tog_prev <= 1'b0;
        end else if (rx_tog_out != rx_tog_prev) begin
            rx_tog_prev <= rx_tog_out;
            rx_fires <= rx_fires + 1;
        end
    end

    // Drive one 640x480 card frame with configurable u_top, u_bot, roll_step (div 10), glare, clutter
    task drive_rx_card_frame;
        input [63:0]  pkt;
        input integer u_top;
        input integer u_bot;
        input integer roll_num; // vertical shift = (col - 320) * roll_num / 100 (e.g. +-10 ~= +-6 deg)
        input         glare;
        reg [65:0] sp [0:3];
        integer r, c, ry, sid, local_y, u_cur, x0, dx, unit_idx;
        reg is_w;
        integer y_val;
        begin
            sp[0] = strip_units(2'd0, pkt[63:48]);
            sp[1] = strip_units(2'd1, pkt[47:32]);
            sp[2] = strip_units(2'd2, pkt[31:16]);
            sp[3] = strip_units(2'd3, pkt[15:0]);
            for (r = 0; r < 480; r = r + 1) begin
                for (c = 0; c < 640; c = c + 1) begin
                    @(negedge rx_clk);
                    rx_pv  = 1'b1;
                    rx_col = c[9:0];
                    rx_eof = 1'b0;
                    ry = r - ((c - 320) * roll_num) / 100;
                    // Desk clutter at extreme top/left/right margins
                    if (c < 12) begin
                        y_val = 200;
                    end else if (ry >= 40 && ry < 440) begin
                        local_y = ry - 40; // 0..399 -> 4 strips of 100px (88px active + 12px white gap)
                        sid = local_y / 100;
                        if ((local_y % 100) < 88) begin
                            u_cur = u_top + ((u_bot - u_top) * sid) / 3;
                            x0 = (640 - 66 * u_cur) / 2;
                            dx = c - x0;
                            if (dx >= 0 && dx < 66 * u_cur) begin
                                unit_idx = dx / u_cur;
                                is_w = sp[sid][unit_idx];
                            end else begin
                                is_w = 1'b1;
                            end
                        end else begin
                            is_w = 1'b1;
                        end
                        if (glare) begin
                            y_val = is_w ? (170 + (c * 75) / 640) : (15 + (r * 45) / 480);
                        end else begin
                            y_val = is_w ? 245 : 10;
                        end
                    end else begin
                        y_val = 25;
                    end
                    rx_rgb = gray_to_rgb565(y_val[7:0]);
                end
                @(negedge rx_clk);
                rx_pv = 1'b0;
                repeat (4) @(negedge rx_clk);
            end
            @(negedge rx_clk);
            rx_eof = 1'b1;
            @(negedge rx_clk);
            rx_eof = 1'b0;
            repeat (80) @(negedge rx_clk);
        end
    endtask

    task drive_rx_blank_or_cb;
        input integer mode; // 0=blank white, 1=checkerboard 24px, 2=checkerboard 40px, 3=PRBS noise
        integer r, c, y_val;
        reg [15:0] lfsr;
        begin
            lfsr = 16'hACE1;
            for (r = 0; r < 480; r = r + 1) begin
                for (c = 0; c < 640; c = c + 1) begin
                    @(negedge rx_clk);
                    rx_pv  = 1'b1;
                    rx_col = c[9:0];
                    rx_eof = 1'b0;
                    if (mode == 0) begin
                        y_val = 240;
                    end else if (mode == 1) begin
                        y_val = (((c / 24) ^ (r / 24)) & 1) ? 240 : 12;
                    end else if (mode == 2) begin
                        y_val = (((c / 40) ^ (r / 40)) & 1) ? 240 : 12;
                    end else begin
                        lfsr = {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
                        y_val = lfsr[7:0];
                    end
                    rx_rgb = gray_to_rgb565(y_val[7:0]);
                end
                @(negedge rx_clk);
                rx_pv = 1'b0;
            end
            @(negedge rx_clk);
            rx_eof = 1'b1;
            @(negedge rx_clk);
            rx_eof = 1'b0;
            repeat (80) @(negedge rx_clk);
        end
    endtask

    // =========================================================================
    // PART B: Full mes50hp_board_top #(OPT_CTRL_EN=1) end-to-end closed-loop
    // =========================================================================
    localparam [9:0]  B_CW   = 10'd640;
    localparam [9:0]  B_CH   = 10'd48;
    localparam [10:0] B_PW   = 11'd1024;
    localparam [9:0]  B_PH   = 10'd48;
    localparam [11:0] B_TOP  = 12'd48;
    localparam [11:0] B_BOTY = B_TOP + {2'b00, B_PH}; // 96
    localparam [11:0] B_HACT = B_BOTY + 12'd72;       // 168

    reg        b_clk50 = 1'b0;
    reg        b_rst_n = 1'b0;
    reg        b_pclk  = 1'b0;
    wire       b_rpclk;
    always #10     b_clk50 = ~b_clk50;
    always #10.417 b_pclk  = ~b_pclk;
    assign #1.25 b_rpclk = b_pclk;

    reg        b_lv = 1'b0, b_lh = 1'b0;
    reg [7:0]  b_ld = 8'd0;
    reg        b_rv = 1'b0, b_rh = 1'b0;
    reg [7:0]  b_rd = 8'd0;
    wire       b_lscl, b_rscl, b_hd_scl;
    tri1       b_lsda, b_rsda, b_hd_sda;
    wire       b_cam_l_rst, b_cam_r_rst, b_hd_rst, b_tx;
    wire [7:0] b_led;
    wire       b_hpclk, b_hvs, b_hhs, b_hde;
    wire [23:0] b_hrgb;
    wire       b_mrst, b_mck, b_mckn, b_mcke, b_mcs, b_mras, b_mcas, b_mwe, b_modt;
    wire [14:0] b_ma;
    wire [2:0]  b_mba;
    wire [3:0]  b_mdm;
    wire [3:0]  b_mdqs, b_mdqsn;
    wire [31:0] b_mdq;

    mes50hp_board_top #(
        .CAM_W        (B_CW),
        .CAM_H        (B_CH),
        .PANO_W       (B_PW),
        .PANO_H       (B_PH),
        .SKIP_FRAMES  (4'd0),
        .ONE_SEC_CYC  (1000),
        .VOUT_SEC_CYC (1000),
        .OPT_CTRL_EN  (1)
    ) dut (
        .clk_50m      (b_clk50),
        .sys_rst_n    (b_rst_n),
        .uart_rx      (1'b1),
        .uart_tx      (b_tx),
        .key_n        (3'b111),
        .option_key_n (4'b1111),
        .led          (b_led),
        .cam_l_rst_n  (b_cam_l_rst),
        .cam_r_rst_n  (b_cam_r_rst),
        .cam_l_pclk   (b_pclk),
        .cam_l_vsync  (b_lv),
        .cam_l_href   (b_lh),
        .cam_l_data   (b_ld),
        .cam_l_scl    (b_lscl),
        .cam_l_sda    (b_lsda),
        .cam_r_pclk   (b_rpclk),
        .cam_r_vsync  (b_rv),
        .cam_r_href   (b_rh),
        .cam_r_data   (b_rd),
        .cam_r_scl    (b_rscl),
        .cam_r_sda    (b_rsda),
        .hdmi_rst_n   (b_hd_rst),
        .hdmi_pclk    (b_hpclk),
        .hdmi_vsync   (b_hvs),
        .hdmi_hsync   (b_hhs),
        .hdmi_de      (b_hde),
        .hdmi_rgb     (b_hrgb),
        .hdmi_i2c_scl (b_hd_scl),
        .hdmi_i2c_sda (b_hd_sda),
        .mem_rst_n    (b_mrst),
        .mem_ck       (b_mck),
        .mem_ck_n     (b_mckn),
        .mem_cke      (b_mcke),
        .mem_cs_n     (b_mcs),
        .mem_ras_n    (b_mras),
        .mem_cas_n    (b_mcas),
        .mem_we_n     (b_mwe),
        .mem_odt      (b_modt),
        .mem_a        (b_ma),
        .mem_ba       (b_mba),
        .mem_dm       (b_mdm),
        .mem_dqs      (b_mdqs),
        .mem_dqs_n    (b_mdqsn),
        .mem_dq       (b_mdq)
    );

    defparam dut.hdmi_init.CLK_FREQ = 400000;
    defparam dut.core.FLAT_PRESET = 1;
    defparam dut.core.u_sccb_dual.CLK_FREQ = 800000;
    defparam dut.core.u_vout_timing_gen.H_ACT  = B_PW;
    defparam dut.core.u_vout_timing_gen.H_SYNC = 12'd8;
    defparam dut.core.u_vout_timing_gen.H_BP   = 12'd16;
    defparam dut.core.u_vout_timing_gen.H_FP   = 12'd24;
    defparam dut.core.u_vout_timing_gen.V_ACT  = B_HACT;
    defparam dut.core.u_vout_timing_gen.V_SYNC = 12'd2;
    defparam dut.core.u_vout_timing_gen.V_BP   = 12'd3;
    defparam dut.core.u_vout_timing_gen.V_FP   = 12'd2;
    defparam dut.core.u_osd_overlay.BOTTOM_Y   = B_BOTY;

    // I2C / SCCB ACK responders with transaction recorder & injectable NACK
    reg force_nack_l = 1'b0;
    reg force_nack_r = 1'b0;
    integer sccb_l_writes = 0;
    integer sccb_r_writes = 0;
    reg [23:0] sccb_l_last_rx = 24'd0;
    reg [23:0] sccb_r_last_rx = 24'd0;

    // Behavioral I2C/SCCB ACK responders (matching tb_full_system.v)
    reg ack_l = 1'b0, ack_r = 1'b0, ack_hd = 1'b0;
    assign b_lsda   = ack_l  ? 1'b0 : 1'bz;
    assign b_rsda   = ack_r  ? 1'b0 : 1'bz;
    assign b_hd_sda = ack_hd ? 1'b0 : 1'bz;

    reg [31:0] l_shift = 0, r_shift = 0;
    integer sb_l, sb_r, hb_i;

    always begin
        @(negedge b_lsda);
        if (b_lscl && b_rst_n) begin
            l_shift = 32'd0;
            for (sb_l = 0; sb_l < 32; sb_l = sb_l + 1) begin
                @(posedge b_lscl); l_shift = {l_shift[30:0], b_lsda};
                if ((sb_l & 7) == 7) begin
                    @(negedge b_lscl); ack_l = !force_nack_l;
                    @(negedge b_lscl); ack_l = 1'b0;
                end
            end
            if (!force_nack_l) begin
                sccb_l_writes  = sccb_l_writes + 1;
                sccb_l_last_rx = l_shift[23:0];
            end
        end
    end

    always begin
        @(negedge b_rsda);
        if (b_rscl && b_rst_n) begin
            r_shift = 32'd0;
            for (sb_r = 0; sb_r < 32; sb_r = sb_r + 1) begin
                @(posedge b_rscl); r_shift = {r_shift[30:0], b_rsda};
                if ((sb_r & 7) == 7) begin
                    @(negedge b_rscl); ack_r = !force_nack_r;
                    @(negedge b_rscl); ack_r = 1'b0;
                end
            end
            if (!force_nack_r) begin
                sccb_r_writes  = sccb_r_writes + 1;
                sccb_r_last_rx = r_shift[23:0];
            end
        end
    end

    always begin
        @(negedge b_hd_sda);
        if (b_hd_scl && b_rst_n) begin
            for (hb_i = 0; hb_i < 32; hb_i = hb_i + 1) begin
                @(posedge b_hd_scl);
                if ((hb_i & 7) == 7) begin
                    @(negedge b_hd_scl); ack_hd = 1'b1;
                    @(negedge b_hd_scl); ack_hd = 1'b0;
                end
            end
        end
    end

    initial begin
        #900_000_000;
        fail("GLOBAL WATCHDOG TIMEOUT");
    end

    // HDMI output telemetry strip sniffer (samples REAL hdmi_rgb at y = B_BOTY+40, x = 116..907)
    reg [11:0] hm_x = 0, hm_y = 0;
    reg        hm_vs_d = 0, hm_de_d = 0;
    reg        hm_anchor_l_ok = 0, hm_anchor_r_ok = 0;
    reg [63:0] hm_telem_shift = 0;
    reg [63:0] hm_telem_word = 0;
    reg        hm_telem_valid = 0;
    integer    hm_frames = 0;

    always @(posedge b_hpclk) begin
        if (!b_rst_n) begin
            hm_x <= 0; hm_y <= 0; hm_vs_d <= 0; hm_de_d <= 0;
            hm_telem_word <= 0; hm_telem_valid <= 0; hm_frames <= 0;
            hm_anchor_l_ok <= 0; hm_anchor_r_ok <= 0; hm_telem_shift <= 0;
        end else begin
            hm_vs_d <= b_hvs;
            hm_de_d <= b_hde;
            if (b_hvs && !hm_vs_d) begin
                hm_y <= 0;
                hm_x <= 0;
                hm_frames <= hm_frames + 1;
            end else if (b_hde) begin
                if (hm_y == (B_BOTY + 12'd40)) begin
                    if (hm_x == 12'd122)
                        hm_anchor_l_ok <= (b_hrgb == 24'hFFFFFF);
                    if (hm_x == 12'd902) begin
                        hm_anchor_r_ok <= (b_hrgb == 24'h080C10);
                        hm_telem_word  <= hm_telem_shift;
                        hm_telem_valid <= hm_anchor_l_ok && (b_hrgb == 24'h080C10) &&
                                          (hm_telem_shift[63:56] == 8'hA5) &&
                                          (fn_crc8(hm_telem_shift[63:8]) == hm_telem_shift[7:0]);
                    end
                    if ((hm_x >= 12'd128) && (hm_x <= 12'd895) && (((hm_x - 12'd128) % 12) == 6)) begin
                        hm_telem_shift <= {hm_telem_shift[62:0], (b_hrgb == 24'hFFFFFF)};
                    end
                end
                hm_x <= hm_x + 12'd1;
            end else if (hm_de_d && !b_hde) begin
                hm_x <= 0;
                hm_y <= hm_y + 12'd1;
            end
        end
    end

    // Drive one full DVP frame on left/right OV5640 ports carrying an optical card on left eye
    task drive_board_dvp_card;
        input [63:0]  pkt;
        input         send_card; // 1=optical card, 0=flat mid-gray scene
        input integer u_px;
        reg [65:0] sp [0:3];
        integer r, c, sid, x0, dx, unit_idx;
        reg is_w;
        reg [15:0] pix_l, pix_r;
        begin
            if (send_card) begin
                sp[0] = strip_units(2'd0, pkt[63:48]);
                sp[1] = strip_units(2'd1, pkt[47:32]);
                sp[2] = strip_units(2'd2, pkt[31:16]);
                sp[3] = strip_units(2'd3, pkt[15:0]);
            end
            x0 = (640 - 66 * u_px) / 2;

            // VSYNC active high pulse (4 lines)
            @(negedge b_pclk);
            b_lv = 1'b1; b_rv = 1'b1; b_lh = 1'b0; b_rh = 1'b0;
            repeat (16) @(negedge b_pclk);
            b_lv = 1'b0; b_rv = 1'b0;
            repeat (16) @(negedge b_pclk);

            for (r = 0; r < B_CH; r = r + 1) begin
                sid = r / 12; // 48 rows = 4 strips x 12 rows (rows 1..9 active, 0/10/11 white gap)
                for (c = 0; c < B_CW; c = c + 1) begin
                    if (send_card) begin
                        if ((r % 12) >= 1 && (r % 12) <= 9) begin
                            dx = c - x0;
                            if (dx >= 0 && dx < 66 * u_px) begin
                                unit_idx = dx / u_px;
                                is_w = sp[sid][unit_idx];
                            end else begin
                                is_w = 1'b1;
                            end
                        end else begin
                            is_w = 1'b1;
                        end
                        pix_l = is_w ? gray_to_rgb565(8'd245) : gray_to_rgb565(8'd10);
                    end else begin
                        pix_l = 16'h4408; // greenish mid-gray test scene
                    end
                    pix_r = 16'h4408;

                    // RGB565 high byte then low byte (2 PCLK per pixel)
                    @(negedge b_pclk);
                    b_lh = 1'b1; b_rh = 1'b1;
                    b_ld = pix_l[15:8]; b_rd = pix_r[15:8];
                    @(negedge b_pclk);
                    b_ld = pix_l[7:0];  b_rd = pix_r[7:0];
                end
                @(negedge b_pclk);
                b_lh = 1'b0; b_rh = 1'b0;
                b_ld = 8'd0; b_rd = 8'd0;
                repeat (16) @(negedge b_pclk);
            end
            repeat (32) @(negedge b_pclk);
        end
    endtask

    task wait_hdmi_frames;
        input integer n;
        integer start_f;
        begin
            start_f = hm_frames;
            while (hm_frames < start_f + n) @(posedge b_hpclk);
        end
    endtask

    task pulse_dvp_vsync;
        begin
            @(negedge b_pclk);
            b_lv = 1'b1; b_rv = 1'b1; b_lh = 1'b0; b_rh = 1'b0;
            repeat (16) @(negedge b_pclk);
            b_lv = 1'b0; b_rv = 1'b0;
            repeat (80) @(negedge b_pclk);
        end
    endtask

    // Send an optical card over 2 consecutive DVP frames (+ closing VSYNC so dvp_rx_channel emits Frame 2 EOF)
    task send_opt_and_expect;
        input        force_exec;
        input [5:0]  seq;
        input [7:0]  op_addr;
        input [31:0] data;
        input [1:0]  exp_status;
        reg [63:0] pkt;
        integer tries;
        begin
            pkt = make_pkt(force_exec, seq, op_addr, data);
            drive_board_dvp_card(pkt, 1'b1, 8);
            drive_board_dvp_card(pkt, 1'b1, 8);
            pulse_dvp_vsync;
            // Wait up to 8 HDMI frames for telemetry strip to commit & scan out
            tries = 0;
            while (tries < 8 && !(hm_telem_valid && (hm_telem_word[55:50] == seq))) begin
                wait_hdmi_frames(1);
                tries = tries + 1;
            end
            if (!hm_telem_valid)
                fail("HDMI telemetry strip invalid or CRC8 mismatch");
            if (hm_telem_word[55:50] != seq) begin
                $display("Expected seq=%0d got seq=%0d raw=%h", seq, hm_telem_word[55:50], hm_telem_word);
                fail("HDMI telemetry seq mismatch");
            end
            if (hm_telem_word[49:48] != exp_status) begin
                $display("seq=%0d op=%h expected status=%0d got %0d raw=%h",
                         seq, op_addr, exp_status, hm_telem_word[49:48], hm_telem_word);
                fail("HDMI telemetry status mismatch");
            end
        end
    endtask

    // =========================================================================
    // PART C: MS7200 HDMI_IN1 I2C init + top_dual_stitch #(OPT_HDMI_RX=1)
    // =========================================================================
    reg        c_clk50    = 1'b0;
    reg        c_rst_n    = 1'b0;
    reg        c_rx_pclk  = 1'b0; // ~148.5 MHz (6.734 ns period)
    reg        c_rx_de    = 1'b0;
    reg [7:0]  c_rx_g     = 8'd0;
    always #10    c_clk50   = ~c_clk50;
    always #3.367 c_rx_pclk = ~c_rx_pclk;

    // C-1: opt_ms7200_init + behavioral MS7200 (0xB2) I2C slave model
    wire       c_ms_scl;
    tri1       c_ms_sda;
    wire       c_ms_conn, c_ms_edid, c_ms_lock;
    wire [1:0] c_ms_clk_sts;

    opt_ms7200_init #(
        .CLK_FREQ (800_000)
    ) u_c_ms7200 (
        .clk              (c_clk50),
        .rst_n            (c_rst_n),
        .scl              (c_ms_scl),
        .sda              (c_ms_sda),
        .ms7200_connected (c_ms_conn),
        .ms7200_edid_done (c_ms_edid),
        .ms7200_rx_locked (c_ms_lock),
        .ms7200_clk_sts   (c_ms_clk_sts)
    );

    reg        ms_sda_low = 1'b0;
    assign     c_ms_sda = ms_sda_low ? 1'b0 : 1'bz;
    reg [1:0]  ms_sim_clk_sts = 2'b00;
    reg [7:0]  ms_reg_0003    = 8'h00;
    reg [7:0]  ms_edid_ram [0:255];
    reg        ms_hpd_asserted = 1'b0;
    integer    ms_wr_count     = 0;
    integer    ms_seting_count = 0;

    // Behavioral I2C slave for 16-bit low-byte-first MS7200 @ 0xB2/0xB3
    reg [7:0]  ms_b0, ms_b1, ms_b2, ms_b3, ms_rd_byte;
    reg [15:0] ms_cur_addr;
    integer    ms_k;
    reg        ms_seen_restart;
    always begin
        @(negedge c_ms_sda);
        if (c_ms_scl && c_rst_n) begin
            ms_b0 = 8'd0;
            for (ms_k = 0; ms_k < 8; ms_k = ms_k + 1) begin
                @(posedge c_ms_scl); ms_b0 = {ms_b0[6:0], c_ms_sda};
            end
            if (ms_b0 == 8'hB2) begin
                @(negedge c_ms_scl); ms_sda_low = 1'b1;
                @(negedge c_ms_scl); ms_sda_low = 1'b0;
                ms_b1 = 8'd0;
                for (ms_k = 0; ms_k < 8; ms_k = ms_k + 1) begin
                    @(posedge c_ms_scl); ms_b1 = {ms_b1[6:0], c_ms_sda};
                end
                @(negedge c_ms_scl); ms_sda_low = 1'b1;
                @(negedge c_ms_scl); ms_sda_low = 1'b0;
                ms_b2 = 8'd0;
                for (ms_k = 0; ms_k < 8; ms_k = ms_k + 1) begin
                    @(posedge c_ms_scl); ms_b2 = {ms_b2[6:0], c_ms_sda};
                end
                @(negedge c_ms_scl); ms_sda_low = 1'b1;
                @(negedge c_ms_scl); ms_sda_low = 1'b0;
                ms_cur_addr = {ms_b2, ms_b1};

                // Detect Repeated START (SDA falls while SCL high) vs Write Data byte
                ms_seen_restart = 1'b0;
                @(posedge c_ms_scl);
                ms_b3 = {7'd0, c_ms_sda};
                fork : blk_det_rs
                    begin
                        @(negedge c_ms_sda);
                        if (c_ms_scl) ms_seen_restart = 1'b1;
                        disable blk_det_rs;
                    end
                    begin
                        @(negedge c_ms_scl);
                        disable blk_det_rs;
                    end
                join

                if (ms_seen_restart) begin
                    ms_b0 = 8'd0;
                    for (ms_k = 0; ms_k < 8; ms_k = ms_k + 1) begin
                        @(posedge c_ms_scl); ms_b0 = {ms_b0[6:0], c_ms_sda};
                    end
                    @(negedge c_ms_scl); ms_sda_low = (ms_b0 == 8'hB3);
                    if (ms_cur_addr == 16'h0003)      ms_rd_byte = ms_reg_0003;
                    else if (ms_cur_addr == 16'h209C) ms_rd_byte = 8'h3A;
                    else if (ms_cur_addr == 16'h209D) ms_rd_byte = 8'h1D;
                    else if (ms_cur_addr == 16'h209E) ms_rd_byte = {6'd0, ms_sim_clk_sts};
                    else if (ms_cur_addr == 16'h209F) ms_rd_byte = 8'h00;
                    else                              ms_rd_byte = 8'h00;
                    for (ms_k = 7; ms_k >= 0; ms_k = ms_k - 1) begin
                        @(negedge c_ms_scl); ms_sda_low = !ms_rd_byte[ms_k];
                    end
                    @(negedge c_ms_scl); ms_sda_low = 1'b0;
                    @(posedge c_ms_scl);
                end else begin
                    for (ms_k = 1; ms_k < 8; ms_k = ms_k + 1) begin
                        @(posedge c_ms_scl); ms_b3 = {ms_b3[6:0], c_ms_sda};
                    end
                    @(negedge c_ms_scl); ms_sda_low = 1'b1;
                    @(negedge c_ms_scl); ms_sda_low = 1'b0;
                    ms_wr_count = ms_wr_count + 1;
                    if (ms_cur_addr == 16'h0003) ms_reg_0003 = ms_b3;
                    if (ms_cur_addr[15:8] == 8'h0D) ms_edid_ram[ms_cur_addr[7:0]] = ms_b3;
                    if (ms_cur_addr == 16'h2003 && ms_b3 == 8'h01) ms_hpd_asserted = 1'b1;
                    if (ms_cur_addr == 16'h0215 && ms_b3 == 8'h00) ms_seting_count = ms_seting_count + 1;
                end
            end
        end
    end

    // C-2: Standalone opt_hdmi_rx with default VBLANK_EOF_CYC=4096
    wire [45:0] c_std_pkt;
    wire        c_std_tog, c_std_eof_tog;
    wire [11:0] c_std_w;
    reg         c_std_de = 1'b0;
    reg  [7:0]  c_std_g  = 8'd0;
    opt_hdmi_rx u_c_hdmi_rx_std (
        .clk_rx        (c_rx_pclk),
        .rst_async_n   (c_rst_n),
        .hdmi_de       (c_std_de),
        .hdmi_g        (c_std_g),
        .tx_pkt        (c_std_pkt),
        .tx_toggle     (c_std_tog),
        .rx_eof_toggle (c_std_eof_tog),
        .rx_hact_width (c_std_w)
    );

    // C-3: Full top_dual_stitch #(OPT_CTRL_EN=1, OPT_HDMI_RX=1) closed-loop
    wire        c_ddr_ui, c_ddr_cal, c_ctrl_clk, c_ctrl_rst, c_reinit;
    wire [27:0] c_awaddr, c_araddr;
    wire [3:0]  c_awlen, c_arlen;
    wire        c_awvalid, c_awready, c_wready, c_wlast, c_arvalid, c_arready, c_rvalid, c_rlast;
    wire [255:0] c_wdata, c_rdata;
    wire [31:0] c_wstrb;
    wire        c_lscl, c_rscl;
    tri1        c_lsda, c_rsda;
    wire        c_hpclk, c_hvs, c_hhs, c_hde;
    wire [23:0] c_hrgb;
    wire [7:0]  c_led;

    stitch_ddr3_sim #(B_CW, B_CH) u_c_ddr (
        .resetn(c_rst_n), .ddrphy_clkin(c_ddr_ui), .calibrated(c_ddr_cal),
        .ui_awaddr(c_awaddr), .ui_awlen(c_awlen), .ui_awvalid(c_awvalid), .ui_awready(c_awready),
        .ui_wdata(c_wdata), .ui_wstrb(c_wstrb), .ui_wready(c_wready), .ui_wlast(c_wlast),
        .ui_araddr(c_araddr), .ui_arlen(c_arlen), .ui_arvalid(c_arvalid), .ui_arready(c_arready),
        .ui_rdata(c_rdata), .ui_rvalid(c_rvalid), .ui_rlast(c_rlast)
    );

    top_dual_stitch #(
        .CAM_W        (B_CW),
        .CAM_H        (B_CH),
        .PANO_W       (B_PW),
        .PANO_H       (B_PH),
        .SKIP_FRAMES  (4'd0),
        .ONE_SEC_CYC  (1000),
        .FLAT_PRESET  (1),
        .OSD_DEFAULT  (1'b0),
        .VOUT_SEC_CYC (1000),
        .OPT_CTRL_EN  (1),
        .OPT_HDMI_RX  (1)
    ) u_c_core (
        .clk_50m              (c_clk50),
        .sys_rst_n            (c_rst_n),
        .uart_rx              (1'b1),
        .uart_tx              (),
        .key_n                (4'b1111),
        .sw                   (4'b0000),
        .led                  (c_led),
        .seg_sel              (),
        .seg_data             (),
        .cam_rst_n            (),
        .cam_pwdn             (),
        .cam_l_xclk           (),
        .cam_l_pclk           (b_pclk),
        .cam_l_vsync          (1'b0),
        .cam_l_href           (1'b0),
        .cam_l_data           (8'd0),
        .cam_l_scl            (c_lscl),
        .cam_l_sda            (c_lsda),
        .cam_r_xclk           (),
        .cam_r_pclk           (b_rpclk),
        .cam_r_vsync          (1'b0),
        .cam_r_href           (1'b0),
        .cam_r_data           (8'd0),
        .cam_r_scl            (c_rscl),
        .cam_r_sda            (c_rsda),
        .hdmi_pclk            (c_hpclk),
        .hdmi_vsync           (c_hvs),
        .hdmi_hsync           (c_hhs),
        .hdmi_de              (c_hde),
        .hdmi_rgb             (c_hrgb),
        .eth_rst_n            (),
        .eth_txc              (),
        .eth_tx_ctl           (),
        .eth_txd              (),
        .hdmi_configured      (1'b1),
        .hdmi_reinit_pulse    (c_reinit),
        .phy_pll_reset        (!c_rst_n),
        .phy_ioclk_gate       (c_rst_n),
        .shared_ioclk         (),
        .shared_locked        (),
        .clk_ddr_ui_in        (c_ddr_ui),
        .ddr_calibrated       (c_ddr_cal),
        .clk_ctrl_out         (c_ctrl_clk),
        .rst_ctrl_out         (c_ctrl_rst),
        .ui_awaddr            (c_awaddr),
        .ui_awlen             (c_awlen),
        .ui_awvalid           (c_awvalid),
        .ui_awready           (c_awready),
        .ui_wdata             (c_wdata),
        .ui_wstrb             (c_wstrb),
        .ui_wready            (c_wready),
        .ui_wlast             (c_wlast),
        .ui_araddr            (c_araddr),
        .ui_arlen             (c_arlen),
        .ui_arvalid           (c_arvalid),
        .ui_arready           (c_arready),
        .ui_rdata             (c_rdata),
        .ui_rvalid            (c_rvalid),
        .ui_rlast             (c_rlast),
        .opt_hdmi_pclk        (c_rx_pclk),
        .opt_hdmi_de          (c_rx_de),
        .opt_hdmi_g           (c_rx_g),
        .opt_ms7200_connected (c_ms_conn),
        .opt_ms7200_edid_done (c_ms_edid),
        .opt_ms7200_rx_locked (c_ms_lock),
        .opt_ms7200_clk_sts   (c_ms_clk_sts)
    );

    defparam u_c_core.u_sccb_dual.CLK_FREQ = 800000;
    defparam u_c_core.u_vout_timing_gen.H_ACT  = B_PW;
    defparam u_c_core.u_vout_timing_gen.H_SYNC = 12'd8;
    defparam u_c_core.u_vout_timing_gen.H_BP   = 12'd16;
    defparam u_c_core.u_vout_timing_gen.H_FP   = 12'd24;
    defparam u_c_core.u_vout_timing_gen.V_ACT  = B_HACT;
    defparam u_c_core.u_vout_timing_gen.V_SYNC = 12'd2;
    defparam u_c_core.u_vout_timing_gen.V_BP   = 12'd3;
    defparam u_c_core.u_vout_timing_gen.V_FP   = 12'd2;
    defparam u_c_core.u_osd_overlay.BOTTOM_Y   = B_BOTY;
    defparam u_c_core.gen_opt_ctrl.gen_rx_src.u_opt_rx.VBLANK_EOF_CYC = 64;

    reg c_ack_l = 1'b0, c_ack_r = 1'b0;
    assign c_lsda = c_ack_l ? 1'b0 : 1'bz;
    assign c_rsda = c_ack_r ? 1'b0 : 1'bz;
    integer c_sccb_l_wr = 0, c_sccb_r_wr = 0, c_sb_l, c_sb_r;
    reg [31:0] c_l_sh = 0, c_r_sh = 0;
    reg [23:0] c_sccb_l_last = 0, c_sccb_r_last = 0;

    always begin
        @(negedge c_lsda);
        if (c_lscl && c_rst_n) begin
            c_l_sh = 32'd0;
            for (c_sb_l = 0; c_sb_l < 32; c_sb_l = c_sb_l + 1) begin
                @(posedge c_lscl); c_l_sh = {c_l_sh[30:0], c_lsda};
                if ((c_sb_l & 7) == 7) begin
                    @(negedge c_lscl); c_ack_l = 1'b1;
                    @(negedge c_lscl); c_ack_l = 1'b0;
                end
            end
            c_sccb_l_wr = c_sccb_l_wr + 1;
            c_sccb_l_last = c_l_sh[23:0];
        end
    end
    always begin
        @(negedge c_rsda);
        if (c_rscl && c_rst_n) begin
            c_r_sh = 32'd0;
            for (c_sb_r = 0; c_sb_r < 32; c_sb_r = c_sb_r + 1) begin
                @(posedge c_rscl); c_r_sh = {c_r_sh[30:0], c_rsda};
                if ((c_sb_r & 7) == 7) begin
                    @(negedge c_rscl); c_ack_r = 1'b1;
                    @(negedge c_rscl); c_ack_r = 1'b0;
                end
            end
            c_sccb_r_wr = c_sccb_r_wr + 1;
            c_sccb_r_last = c_r_sh[23:0];
        end
    end

    // Part C HDMI output telemetry sniffer
    reg [11:0] cm_x = 0, cm_y = 0;
    reg        cm_vs_d = 0, cm_de_d = 0, cm_al = 0;
    reg [63:0] cm_shift = 0, cm_word = 0;
    reg        cm_valid = 0;
    integer    cm_frames = 0;
    always @(posedge c_hpclk) begin
        if (!c_rst_n) begin
            cm_x <= 0; cm_y <= 0; cm_vs_d <= 0; cm_de_d <= 0;
            cm_al <= 0; cm_shift <= 0; cm_word <= 0; cm_valid <= 0; cm_frames <= 0;
        end else begin
            cm_vs_d <= c_hvs;
            cm_de_d <= c_hde;
            if (c_hvs && !cm_vs_d) begin
                cm_x <= 0; cm_y <= 0; cm_frames <= cm_frames + 1;
            end else if (c_hde) begin
                if (cm_y == (B_BOTY + 12'd40)) begin
                    if (cm_x == 12'd122) cm_al <= (c_hrgb == 24'hFFFFFF);
                    if (cm_x == 12'd902) begin
                        cm_word  <= cm_shift;
                        cm_valid <= cm_al && (c_hrgb == 24'h080C10) &&
                                    (cm_shift[63:56] == 8'hA5) &&
                                    (fn_crc8(cm_shift[63:8]) == cm_shift[7:0]);
                    end
                    if ((cm_x >= 12'd128) && (cm_x <= 12'd895) && (((cm_x - 12'd128) % 12) == 6))
                        cm_shift <= {cm_shift[62:0], (c_hrgb == 24'hFFFFFF)};
                end
                cm_x <= cm_x + 12'd1;
            end else if (cm_de_d && !c_hde) begin
                cm_x <= 0; cm_y <= cm_y + 12'd1;
            end
        end
    end

    task wait_c_hdmi_frames;
        input integer n;
        integer sf;
        begin
            sf = cm_frames;
            while (cm_frames < sf + n) @(posedge c_hpclk);
        end
    endtask

    task drive_c_hdmi_frame;
        input [63:0]  pkt;
        input integer width;
        input integer u_px;
        input integer mode;    // 0=card, 1=blank white, 2=checkerboard
        input         limited; // 0=RGB full (0/255), 1=YCbCr limited (16/235)
        reg [65:0] sp [0:3];
        integer r, c, sid, x0, dx, ui;
        reg is_w;
        reg [7:0] hi_v, lo_v;
        begin
            hi_v = limited ? 8'd235 : 8'd255;
            lo_v = limited ? 8'd16  : 8'd0;
            if (mode == 0) begin
                sp[0] = strip_units(2'd0, pkt[63:48]);
                sp[1] = strip_units(2'd1, pkt[47:32]);
                sp[2] = strip_units(2'd2, pkt[31:16]);
                sp[3] = strip_units(2'd3, pkt[15:0]);
            end
            x0 = (width - 66 * u_px) / 2;
            for (r = 0; r < 20; r = r + 1) begin
                sid = r / 5;
                for (c = 0; c < width; c = c + 1) begin
                    @(negedge c_rx_pclk);
                    c_rx_de = 1'b1;
                    if (mode == 1) begin
                        is_w = 1'b1;
                    end else if (mode == 2) begin
                        is_w = (((c / 24) ^ (r / 4)) & 1) ? 1'b1 : 1'b0;
                    end else if ((r % 5) < 4) begin
                        dx = c - x0;
                        if (dx >= 0 && dx < 66 * u_px) begin
                            ui = dx / u_px;
                            is_w = sp[sid][ui];
                        end else begin
                            is_w = 1'b1;
                        end
                    end else begin
                        is_w = 1'b1;
                    end
                    c_rx_g = is_w ? hi_v : lo_v;
                end
                @(negedge c_rx_pclk);
                c_rx_de = 1'b0;
                c_rx_g  = 8'd0;
                repeat (16) @(negedge c_rx_pclk);
            end
            repeat (140) @(negedge c_rx_pclk);
        end
    endtask

    task send_c_hdmi_and_expect;
        input         force_exec;
        input [5:0]   seq;
        input [7:0]   op_addr;
        input [31:0]  data;
        input integer width;
        input integer u_px;
        input         limited;
        input [1:0]   exp_status;
        reg [63:0] pkt;
        integer tries;
        begin
            pkt = make_pkt(force_exec, seq, op_addr, data);
            drive_c_hdmi_frame(pkt, width, u_px, 0, limited);
            drive_c_hdmi_frame(pkt, width, u_px, 0, limited);
            tries = 0;
            while (tries < 10 && !(cm_valid && (cm_word[55:50] == seq))) begin
                wait_c_hdmi_frames(1);
                tries = tries + 1;
            end
            if (!cm_valid)
                fail("Part C HDMI telemetry strip invalid or CRC8 mismatch");
            if (cm_word[55:50] != seq) begin
                $display("Part C expected seq=%0d got %0d raw=%h", seq, cm_word[55:50], cm_word);
                fail("Part C HDMI telemetry seq mismatch");
            end
            if (cm_word[49:48] != exp_status) begin
                $display("Part C seq=%0d op=%h expected status=%0d got %0d raw=%h",
                         seq, op_addr, exp_status, cm_word[49:48], cm_word);
                fail("Part C HDMI telemetry status mismatch");
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // Main test sequence
    // -------------------------------------------------------------------------
    reg [63:0] test_pkt;
    integer prev_l_wr, prev_r_wr, wb_tog_snap;

    initial begin
        // =====================================================================
        // PART A: Standalone opt_ctrl_rx tests
        // =====================================================================
        rx_rst_n = 1'b0;
        repeat (10) @(negedge rx_clk);
        rx_rst_n = 1'b1;
        repeat (5) @(negedge rx_clk);

        // A1: Scale sweep u = 4, 6, 8, 9 px
        test_pkt = make_pkt(1'b0, 6'd1, 8'h0F, 32'h1122_3344);
        drive_rx_card_frame(test_pkt, 4, 4, 0, 1'b0);
        drive_rx_card_frame(test_pkt, 4, 4, 0, 1'b0);
        if (rx_fires != 1 || rx_pkt_out != test_pkt[61:16]) fail("A1 u=4 decode failed");

        test_pkt = make_pkt(1'b0, 6'd2, 8'h0F, 32'h5566_7788);
        drive_rx_card_frame(test_pkt, 6, 6, 0, 1'b0);
        drive_rx_card_frame(test_pkt, 6, 6, 0, 1'b0);
        if (rx_fires != 2 || rx_pkt_out != test_pkt[61:16]) fail("A1 u=6 decode failed");

        test_pkt = make_pkt(1'b0, 6'd3, 8'h0F, 32'h99AA_BBCC);
        drive_rx_card_frame(test_pkt, 8, 8, 0, 1'b0);
        drive_rx_card_frame(test_pkt, 8, 8, 0, 1'b0);
        if (rx_fires != 3 || rx_pkt_out != test_pkt[61:16]) fail("A1 u=8 decode failed");

        test_pkt = make_pkt(1'b0, 6'd4, 8'h0F, 32'hDDEE_FF01);
        drive_rx_card_frame(test_pkt, 9, 9, 0, 1'b0);
        drive_rx_card_frame(test_pkt, 9, 9, 0, 1'b0);
        if (rx_fires != 4 || rx_pkt_out != test_pkt[61:16]) fail("A1 u=9 decode failed");

        // A2: Keystone (u=7 top -> u=9 bot) + glare ramp + desk clutter
        test_pkt = make_pkt(1'b0, 6'd5, 8'h30, 32'h0000_00AB);
        drive_rx_card_frame(test_pkt, 7, 9, 0, 1'b1);
        drive_rx_card_frame(test_pkt, 7, 9, 0, 1'b1);
        if (rx_fires != 5 || rx_pkt_out != test_pkt[61:16]) fail("A2 keystone+glare failed");

        // A3: Roll tilt +6 deg & -6 deg with glare
        test_pkt = make_pkt(1'b0, 6'd6, 8'h50, 32'hEB1C_1801);
        drive_rx_card_frame(test_pkt, 7, 7, 10, 1'b1);
        drive_rx_card_frame(test_pkt, 7, 7, 10, 1'b1);
        if (rx_fires != 6 || rx_pkt_out != test_pkt[61:16]) fail("A3 roll +6deg failed");

        test_pkt = make_pkt(1'b0, 6'd7, 8'h50, 32'hDC1E_2801);
        drive_rx_card_frame(test_pkt, 7, 7, -10, 1'b1);
        drive_rx_card_frame(test_pkt, 7, 7, -10, 1'b1);
        if (rx_fires != 7 || rx_pkt_out != test_pkt[61:16]) fail("A3 roll -6deg failed");

        // A4: Edge lock - hold static card 5 frames (force=0) -> still 0 extra fires
        repeat (5) drive_rx_card_frame(test_pkt, 7, 7, 0, 1'b0);
        if (rx_fires != 7) fail("A4 force=0 static hold re-triggered");

        // A5: Edge lock with force=1 held 5 frames -> fires EXACTLY ONCE (no 60Hz spam!)
        test_pkt = make_pkt(1'b1, 6'd7, 8'h0F, 32'hBEEF_F00D);
        repeat (5) drive_rx_card_frame(test_pkt, 8, 8, 0, 1'b0);
        if (rx_fires != 8) fail("A5 force=1 static hold must fire exactly once");

        // A6: 4 blank frames re-arm card_consumed -> same force=1 NOP_PING (0x0F) fires ONCE again
        repeat (4) drive_rx_blank_or_cb(0);
        repeat (3) drive_rx_card_frame(test_pkt, 8, 8, 0, 1'b0);
        if (rx_fires != 9) fail("A6 force=1 NOP_PING re-arm after 4 blank frames failed");

        // A6b (Astra A02): Non-0x0F command (0x31 preset) with force=1 and SAME seq=7 must NOT re-execute
        repeat (4) drive_rx_blank_or_cb(0);
        test_pkt = make_pkt(1'b1, 6'd7, 8'h31, 32'h0000_0005);
        repeat (3) drive_rx_card_frame(test_pkt, 8, 8, 0, 1'b0);
        if (rx_fires != 9) fail("A6b force=1 must be ignored for non-0x0F op_addr (A02)");

        // A7: Negative false-trigger guard (10 frames of checkerboards + PRBS noise)
        repeat (4) drive_rx_blank_or_cb(1); // 24px checkerboard
        repeat (3) drive_rx_blank_or_cb(2); // 40px checkerboard
        repeat (3) drive_rx_blank_or_cb(3); // PRBS noise
        if (rx_fires != 9) fail("A7 false trigger on checkerboard or random noise");
        $display("tb_opt_ctrl: Part A standalone opt_ctrl_rx checks done (fires=%0d)", rx_fires);

        // =====================================================================
        // PART B: Full mes50hp_board_top #(OPT_CTRL_EN=1) closed-loop
        // =====================================================================
        b_rst_n = 1'b0;
        repeat (40) @(negedge b_clk50);
        b_rst_n = 1'b1;

        // Wait for DDR, OV5640 dual SCCB init, and MS7210 init
        while (!(dut.core.ddr_init_done && dut.core.cam_init_done && dut.hdmi_configured))
            @(posedge b_clk50);
        // Prime dvp_rx_channel VSYNC polarity auto-detection with one warm-up scene frame
        drive_board_dvp_card(64'd0, 1'b0, 8);
        wait_hdmi_frames(2);

        // B1: NOP_PING (0x0F) -> verify exact 32-bit cookie echo on HDMI telemetry strip
        send_opt_and_expect(1'b0, 6'd1, 8'h0F, 32'hCAFE_BABE, 2'd1);
        if (hm_telem_word[47:40] != 8'hFF || hm_telem_word[39:8] != 32'hCAFE_BABE)
            fail("B1 NOP_PING echo mismatch on HDMI telemetry strip");

        // B2: HMI_OVERRIDE (0x30): ovr=1, view=1, blend=3, color=1, dp=1, osd=0 -> 0x7B
        send_opt_and_expect(1'b0, 6'd2, 8'h30, 32'h0000_007B, 2'd1);
        send_opt_and_expect(1'b0, 6'd3, 8'h60, 32'h0000_0000, 2'd1);
        // Check view=1 ([29:28]), blend=3 ([27:26]), dp=1 ([24]), osd=0 ([23]), hmi_ovr=1 ([22])
        if (hm_telem_word[37:36] != 2'd1 || hm_telem_word[35:34] != 2'd3 ||
            hm_telem_word[32] != 1'b1 || hm_telem_word[31] != 1'b0 || hm_telem_word[30] != 1'b1)
            fail("B2 HMI_OVERRIDE status telemetry mismatch");

        // B3: SCCB_RAW_WR (0x40): bad target=00 -> BAD_ARG; Left-only, Right-only, Dual, NACK -> SCCB_ERR
        send_opt_and_expect(1'b0, 6'd4, 8'h40, 32'h003A_0F44, 2'd2); // BAD_ARG

        prev_l_wr = sccb_l_writes; prev_r_wr = sccb_r_writes;
        send_opt_and_expect(1'b0, 6'd5, 8'h40, 32'h013A_0F44, 2'd1); // Left only
        if (sccb_l_writes != prev_l_wr + 1 || sccb_r_writes != prev_r_wr || sccb_l_last_rx != 24'h3A0F44)
            fail("B3 SCCB left-only write mismatch");

        prev_l_wr = sccb_l_writes; prev_r_wr = sccb_r_writes;
        send_opt_and_expect(1'b0, 6'd6, 8'h40, 32'h023A_1032, 2'd1); // Right only
        if (sccb_r_writes != prev_r_wr + 1 || sccb_l_writes != prev_l_wr || sccb_r_last_rx != 24'h3A1032)
            fail("B3 SCCB right-only write mismatch");

        force_nack_r = 1'b1;
        send_opt_and_expect(1'b0, 6'd7, 8'h40, 32'h033A_11AA, 2'd3); // Dual with right NACK -> SCCB_ERR
        force_nack_r = 1'b0;
        send_opt_and_expect(1'b0, 6'd8, 8'h60, 32'h0000_0030, 2'd1);
        if (hm_telem_word[38] != 1'b1 || hm_telem_word[37] != 1'b0 || hm_telem_word[31:8] != 24'h3A11AA)
            fail("B3 SCCB telemetry 0x30 mismatch after NACK");

        // B4: WB_MANUAL_SET (0x41): neutral unity R=0x400, B=0x400 -> syncs color_equalizer without double wb_req_toggle
        wb_tog_snap = dut.core.wb_req_toggle;
        send_opt_and_expect(1'b0, 6'd9, 8'h41, 32'h0000_00FF, 2'd2); // R=0 < 0x100 -> BAD_ARG
        send_opt_and_expect(1'b0, 6'd10, 8'h41, (32'h400 << 12) | 32'h400, 2'd1);
        if (dut.core.wb_req_toggle != wb_tog_snap[0])
            fail("B4 WB_MANUAL_SET must not double-trigger color_equalizer.wb_req_toggle");
        send_opt_and_expect(1'b0, 6'd11, 8'h60, 32'h0000_0003, 2'd1);
        if (hm_telem_word[35:24] != 12'h400 || hm_telem_word[18:8] != 11'h400)
            fail("B4 WB_MANUAL_SET color_equalizer telemetry 0x03 mismatch");

        // B4b (Astra A05): Partial WB NACK leaves shadow at INIT, yet preset MUST unconditionally re-flush WB
        send_opt_and_expect(1'b0, 6'd28, 8'h31, 32'h0000_0005, 2'd1); // preset -> resets shadow to WB_R_INIT/WB_B_INIT
        wait_hdmi_frames(2);
        // Wait for factory WB flush triggered by preset to finish on SCCB before injecting NACK
        while (dut.core.opt_sccb_busy) @(posedge b_clk50);
        force_nack_r = 1'b1;
        send_opt_and_expect(1'b0, 6'd29, 8'h41, (32'h500 << 12) | 32'h380, 2'd3); // partial WB fails -> SCCB_ERR
        force_nack_r = 1'b0;
        // Shadow is still at WB_R_INIT/WB_B_INIT; preset must STILL toggle wb_req_toggle in lab mode
        wb_tog_snap = dut.core.wb_req_toggle;
        send_opt_and_expect(1'b0, 6'd30, 8'h31, 32'h0000_0005, 2'd1); // preset recovery
        wait_hdmi_frames(2);
        if (dut.core.wb_req_toggle == wb_tog_snap[0])
            fail("B4b preset must unconditionally re-flush factory WB in lab mode after NACK (A05)");
        while (dut.core.opt_sccb_busy) @(posedge b_clk50);

        // B5: COLOR_GAIN_OVR (0x51): out-of-range rejected, per-channel set, single-channel l:r:off via bit[16], clear all
        send_opt_and_expect(1'b0, 6'd12, 8'h51, (32'd64 << 4) | 32'h1, 2'd2); // < 128 -> BAD_ARG
        send_opt_and_expect(1'b0, 6'd13, 8'h51, (32'd1024 << 4) | 32'h1, 2'd1); // Left R = 2.0x
        if (dut.core.opt_color_ovr_mask != 6'b000001 || dut.core.opt_color_ovr_gain[11:0] != 12'd1024)
            fail("B5 COLOR_GAIN_OVR per-channel mask/gain mismatch");
        send_opt_and_expect(1'b0, 6'd26, 8'h51, (32'd768 << 4) | 32'h7, 2'd1); // Right G (eye=1,ch=1,en=1) = 1.5x
        if (dut.core.opt_color_ovr_mask != 6'b010001 || dut.core.opt_color_ovr_gain[59:48] != 12'd768)
            fail("B5 COLOR_GAIN_OVR Right-G mask/gain mismatch");
        send_opt_and_expect(1'b0, 6'd27, 8'h51, 32'h0001_0000, 2'd1); // l:r:off (bit[16]=1, eye=0, ch=0, en=0)
        if (dut.core.opt_color_ovr_mask != 6'b010000)
            fail("B5 COLOR_GAIN_OVR single-channel l:r:off must preserve other channels");
        send_opt_and_expect(1'b0, 6'd14, 8'h51, 32'h0000_0000, 2'd1); // Clear all 6 masks
        if (dut.core.opt_color_ovr_mask != 6'b000000)
            fail("B5 COLOR_GAIN_OVR clear-all failed");

        // B6: VEG_THRESH_CFG (0x50): invalid ymin>=ymax -> BAD_ARG; valid -> applied
        send_opt_and_expect(1'b0, 6'd15, 8'h50, 32'h6464_2801, 2'd2); // ymin=100 >= ymax=100 -> BAD_ARG
        send_opt_and_expect(1'b0, 6'd16, 8'h50, 32'hDC1E_2801, 2'd1); // exg=40, ymin=30, ymax=220
        if (!dut.core.opt_veg_ovr_en || dut.core.opt_veg_exg_thr != 8'd40 ||
            dut.core.opt_veg_y_min != 8'd30 || dut.core.opt_veg_y_max != 8'd220)
            fail("B6 VEG_THRESH_CFG not applied");

        // B7: Geometry hot-update (H_L_02 + OV_X_START + COMMIT) & telemetry readback + opt_tx_active isolation (A04)
        send_opt_and_expect(1'b0, 6'd17, 8'h02, 32'h0012_0000, 2'd1);
        if (!dut.core.u_calib_param_reg.opt_tx_active)
            fail("B7 calib_param_reg.opt_tx_active must latch during optical staging (A04)");
        send_opt_and_expect(1'b0, 6'd18, 8'h20, 32'd300,       2'd1);
        send_opt_and_expect(1'b0, 6'd19, 8'hFF, 32'd0,         2'd1);
        if (dut.core.u_calib_param_reg.opt_tx_active)
            fail("B7 calib_param_reg.opt_tx_active must clear after COMMIT (A04)");
        wait_hdmi_frames(2);
        send_opt_and_expect(1'b0, 6'd20, 8'h60, 32'h0000_0012, 2'd1);
        if (hm_telem_word[35:8] != 28'h012_0000) fail("B7 H_L_02 commit readback 0x12 mismatch");
        send_opt_and_expect(1'b0, 6'd21, 8'h60, 32'h0000_0022, 2'd1);
        if (hm_telem_word[18:8] != 11'd300) fail("B7 ov_x_start commit readback 0x22 mismatch");

        // B8: Unbrickability - write extreme out-of-bounds H_L_02 + VIEW_RIGHT, still decode release_all!
        send_opt_and_expect(1'b0, 6'd22, 8'h02, 32'h0700_0000, 2'd1);
        send_opt_and_expect(1'b0, 6'd23, 8'hFF, 32'd0,         2'd1);
        send_opt_and_expect(1'b0, 6'd24, 8'h30, 32'h0000_00F5, 2'd1); // VIEW_RIGHT (2) + ovr=1
        wait_hdmi_frames(2);
        send_opt_and_expect(1'b0, 6'd25, 8'h31, 32'h0000_0007, 2'd1); // release_all
        if (dut.core.opt_hmi_ovr_en || dut.core.opt_veg_ovr_en || (dut.core.opt_color_ovr_mask != 6'd0))
            fail("B8 release_all did not restore defaults under bricked warp/VIEW_RIGHT");

        // =====================================================================
        // PART C: MS7200 HDMI_IN1 I2C init + top_dual_stitch #(OPT_HDMI_RX=1)
        // =====================================================================
        begin : part_c_block
            integer ed_i, ed_sum0, ed_sum1, c_l_prev, c_r_prev, std_r, std_c, std_sid, std_dx, std_ui;
            reg [63:0] std_pkt;
            reg [65:0] std_sp [0:3];
            reg        std_w_bit;

            c_rst_n = 1'b0;
            ms_sim_clk_sts = 2'b00;
            repeat (30) @(negedge c_clk50);
            c_rst_n = 1'b1;

            // C1: Wait for MS7200 connect + 292-entry init/EDID + HPD + OV5640 init
            while (!(c_ms_conn && c_ms_edid && u_c_core.cam_init_done && u_c_core.ddr_init_done))
                @(posedge c_clk50);

            if (!ms_hpd_asserted || ms_wr_count < 293)
                fail("C1 MS7200 init/HPD write count incomplete");
            if (c_ms_lock)
                fail("C1 MS7200 must stay unlocked when 0x209E[1:0]==00");

            // Verify 256-byte EDID checksums and 150 MHz TMDS cap
            ed_sum0 = 0; ed_sum1 = 0;
            for (ed_i = 0; ed_i < 128; ed_i = ed_i + 1) begin
                ed_sum0 = ed_sum0 + ms_edid_ram[ed_i];
                ed_sum1 = ed_sum1 + ms_edid_ram[128 + ed_i];
            end
            if (((ed_sum0 & 8'hFF) != 0) || ((ed_sum1 & 8'hFF) != 0))
                fail("C1 MS7200 EDID Block0/Block1 checksum != 0");
            if (ms_edid_ram[8'h00] != 8'h00 || ms_edid_ram[8'h01] != 8'hFF || ms_edid_ram[8'h8F] != 8'h1E)
                fail("C1 MS7200 EDID header or 150 MHz Max TMDS mismatch");

            // C2: Simulate cable plug-in (0x209E[1:0]=2'b10) -> SETING -> lock; unplug -> unlock; replug -> relock
            ms_sim_clk_sts = 2'b10;
            while (!c_ms_lock) @(posedge c_clk50);
            if (ms_seting_count != 1 || c_ms_clk_sts != 2'b10)
                fail("C2 MS7200 initial RXPLL lock failed");

            ms_sim_clk_sts = 2'b00;
            while (c_ms_lock) @(posedge c_clk50);

            // Replug with 2'b11 (observed on real MS7200 720p60 lock) -> must also run SETING & lock!
            ms_sim_clk_sts = 2'b11;
            while (!c_ms_lock) @(posedge c_clk50);
            if (ms_seting_count != 2 || c_ms_clk_sts != 2'b11)
                fail("C2 MS7200 re-lock on clk_sts=2'b11 failed");

            wait_c_hdmi_frames(2);

            // C3: 640x480 RGB Full -> NOP_PING + slot 0x31 diagnostic width/flags check
            send_c_hdmi_and_expect(1'b0, 6'd1, 8'h0F, 32'hA1B2_C3D4, 640, 8, 1'b0, 2'd1);
            if (cm_word[47:40] != 8'hFF || cm_word[39:8] != 32'hA1B2_C3D4)
                fail("C3 640x480 NOP_PING echo mismatch");
            send_c_hdmi_and_expect(1'b0, 6'd2, 8'h60, 32'h0000_0031, 640, 8, 1'b0, 2'd1);
            if (cm_word[39:35] != 5'b11111 || cm_word[19:8] != 12'd640) begin
                $display("C3 slot 0x31 raw=%h", cm_word[39:8]);
                fail("C3 slot 0x31 MS7200 flags or 640 width mismatch");
            end

            // C4: 1024x768 RGB Full -> SCCB_RAW_WR dual LENC probe (0x5000=0x27) + width=1024
            c_l_prev = c_sccb_l_wr; c_r_prev = c_sccb_r_wr;
            send_c_hdmi_and_expect(1'b0, 6'd3, 8'h40, 32'h0350_0027, 1024, 13, 1'b0, 2'd1);
            if (c_sccb_l_wr != c_l_prev + 1 || c_sccb_r_wr != c_r_prev + 1 ||
                c_sccb_l_last != 24'h500027 || c_sccb_r_last != 24'h500027)
                fail("C4 1024x768 SCCB_RAW_WR dual write mismatch");
            send_c_hdmi_and_expect(1'b0, 6'd4, 8'h60, 32'h0000_0031, 1024, 13, 1'b0, 2'd1);
            if (cm_word[19:8] != 12'd1024)
                fail("C4 slot 0x31 width 1024 mismatch");

            // C5: 1280x720 YCbCr Limited (16..235) -> WB_MANUAL_SET (0x41) + slot 0x03 + width=1280
            send_c_hdmi_and_expect(1'b0, 6'd5, 8'h41, (32'h480 << 12) | 32'h3E0, 1280, 17, 1'b1, 2'd1);
            send_c_hdmi_and_expect(1'b0, 6'd6, 8'h60, 32'h0000_0003, 1280, 17, 1'b1, 2'd1);
            if (cm_word[35:24] != 12'h480 || cm_word[18:8] != 11'h3E0)
                fail("C5 1280x720 Limited WB_MANUAL_SET telemetry mismatch");
            send_c_hdmi_and_expect(1'b0, 6'd7, 8'h60, 32'h0000_0031, 1280, 17, 1'b1, 2'd1);
            if (cm_word[19:8] != 12'd1280)
                fail("C5 slot 0x31 width 1280 mismatch");

            // C6: 1920x1080 YCbCr Limited (16..235) @ 148.5 MHz -> COLOR_GAIN_OVR + slot 0x00[17:16]==2'b11 + width=1920
            send_c_hdmi_and_expect(1'b0, 6'd8, 8'h51, (32'd640 << 4) | 32'h5, 1920, 25, 1'b1, 2'd1);
            if (u_c_core.opt_color_ovr_mask != 6'b000010 || u_c_core.opt_color_ovr_gain[23:12] != 12'd640)
                fail("C6 1920x1080 COLOR_GAIN_OVR mismatch");
            send_c_hdmi_and_expect(1'b0, 6'd9, 8'h60, 32'h0000_0000, 1920, 25, 1'b1, 2'd1);
            if (cm_word[25:24] != 2'b11)
                fail("C6 slot 0x00 bits [17:16] must reflect ms7200_edid_done & ms7200_rx_locked");
            send_c_hdmi_and_expect(1'b0, 6'd10, 8'h60, 32'h0000_0031, 1920, 25, 1'b1, 2'd1);
            if (cm_word[19:8] != 12'd1920)
                fail("C6 slot 0x31 width 1920 mismatch");

            // C7: Checkerboard false-trigger guard & force=1 non-0x0F rejection
            repeat (4) drive_c_hdmi_frame(64'd0, 1280, 17, 1, 1'b0);
            repeat (3) drive_c_hdmi_frame(make_pkt(1'b1, 6'd10, 8'h31, 32'h0000_0005), 1280, 17, 0, 1'b0);
            repeat (4) drive_c_hdmi_frame(64'd0, 1280, 17, 2, 1'b0);
            wait_c_hdmi_frames(2);
            if (cm_word[55:50] != 6'd10 || u_c_core.opt_preset_toggle != 1'b0)
                fail("C7 HDMI_IN1 checkerboard or non-0x0F force=1 false trigger");

            // C8: Default VBLANK_EOF_CYC=4096 standalone check (HBLANK=370 must NOT fire, VBLANK=4200 MUST fire)
            std_pkt = make_pkt(1'b0, 6'd12, 8'h0F, 32'hDEAD_BEEF);
            std_sp[0] = strip_units(2'd0, std_pkt[63:48]);
            std_sp[1] = strip_units(2'd1, std_pkt[47:32]);
            std_sp[2] = strip_units(2'd2, std_pkt[31:16]);
            std_sp[3] = strip_units(2'd3, std_pkt[15:0]);
            repeat (2) begin
                for (std_r = 0; std_r < 16; std_r = std_r + 1) begin
                    std_sid = std_r / 4;
                    for (std_c = 0; std_c < 640; std_c = std_c + 1) begin
                        @(negedge c_rx_pclk);
                        c_std_de = 1'b1;
                        std_dx = std_c - 56;
                        if (std_dx >= 0 && std_dx < 528) begin
                            std_ui = std_dx / 8;
                            std_w_bit = std_sp[std_sid][std_ui];
                        end else begin
                            std_w_bit = 1'b1;
                        end
                        c_std_g = std_w_bit ? 8'd235 : 8'd16;
                    end
                    @(negedge c_rx_pclk);
                    c_std_de = 1'b0;
                    c_std_g  = 8'd0;
                    repeat (370) @(negedge c_rx_pclk);
                end
                repeat (4200) @(negedge c_rx_pclk);
            end
            if (c_std_w != 12'd640 || c_std_pkt != std_pkt[61:16])
                fail("C8 default VBLANK_EOF_CYC=4096 decode failed");
            $display("tb_opt_ctrl: Part C MS7200 HDMI_IN1 checks done (edid_sum=0, relock=2, widths=640/1024/1280/1920, vblank4096=OK)");
        end

        $display("tb_opt_ctrl PASS rx_robust=u4..9,keystone,roll+-6,glare,cb_reject=0,edge_lock=OK closed_loop=ping,hmi,sccb,wb,color,veg,geom,unbrick hdmi_in1=ms7200,edid,relock,640..1920,limited,vblank4096");
        $finish;
    end

endmodule
