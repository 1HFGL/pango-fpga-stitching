//==============================================================================
// Module     : opt_hdmi_rx
// Description: Lab-only 150 MHz pipelined 4-strip Biphase-Mark (BMC) command
//              decoder operating directly on MS7200 HDMI_IN1 digital pixels
//              (hdmi_rx_pclk, hdmi_rx_de, hdmi_rx_g[7:0] = D[15:8] G/Y).
//              Resolution-independent (640x480 .. 2560x1600, u in [3..48] px),
//              polarity-agnostic VBLANK EOF, zero BRAM, strict Verilog-2001,
//              4-cycle staggered CDC #1 output matching opt_ctrl_hub.
//==============================================================================
`timescale 1ns / 1ps

module opt_hdmi_rx #(
    parameter integer VBLANK_EOF_CYC = 4096
) (
    input  wire        clk_rx,
    input  wire        rst_async_n,

    input  wire        hdmi_de,
    input  wire [7:0]  hdmi_g,

    output reg  [45:0] tx_pkt,
    output reg         tx_toggle,

    // Live frame diagnostics (clk_rx domain; latched stable before rx_eof_toggle)
    output reg         rx_eof_toggle,
    output reg  [11:0] rx_hact_width
);

    localparam [15:0] VBLANK_LIM = VBLANK_EOF_CYC;

    // -------------------------------------------------------------------------
    // 1. Local async-assert, sync-deassert reset in clk_rx domain
    // -------------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg [1:0] rst_sync;
    always @(posedge clk_rx or negedge rst_async_n) begin
        if (!rst_async_n) rst_sync <= 2'b00;
        else              rst_sync <= {rst_sync[0], 1'b1};
    end
    wire rst_rx_n = rst_sync[1];

    // -------------------------------------------------------------------------
    // 2. CRC-4 (poly x^4 + x + 1 = 0x3, init 4'hF, MSB-first over 18 bits)
    // -------------------------------------------------------------------------
    function [3:0] crc4_18;
        input [17:0] bits;
        reg [3:0] c;
        integer k;
        begin
            c = 4'hF;
            for (k = 17; k >= 0; k = k - 1) begin
                if (c[3] ^ bits[k])
                    c = {c[2:0], 1'b0} ^ 4'h3;
                else
                    c = {c[2:0], 1'b0};
            end
            crc4_18 = c;
        end
    endfunction

    // -------------------------------------------------------------------------
    // Stage 1: Input registration + line/frame boundary & width measurement
    // -------------------------------------------------------------------------
    reg        de_r, de_d1;
    reg [7:0]  g_r;
    reg        seen_active_line;
    reg [15:0] blank_cyc;
    reg [11:0] cur_hact;
    reg [11:0] last_hact;
    reg        frame_eof_p;

    // -------------------------------------------------------------------------
    // Stage 2: Fast 2-level hysteresis binarizer & 12-bit RLE event emitter
    // -------------------------------------------------------------------------
    reg        bin_cur;
    reg [11:0] run_len;
    reg        ev_valid;
    reg        ev_color;
    reg [11:0] ev_len;
    reg        line_clr_s2;

    // -------------------------------------------------------------------------
    // Stage 3A: Registered run shift window & Sync sum (zero deep comb path)
    // Stage 3A2: Registered start-sync comparator (150 MHz timing closure)
    // -------------------------------------------------------------------------
    reg [11:0] r_prev, r0, r1, r2;
    reg        ev_d1;
    reg        ev_color_d1;
    reg [11:0] ev_len_d1;
    reg [11:0] r_prev_d1, r0_d1, r1_d1, r2_d1;
    reg [13:0] sync_s_d1;
    reg        line_clr_s3;

    reg        ev_d2;
    reg [11:0] ev_len_d2;
    reg [11:0] sync_s_d2;
    reg        start_sync_hit_d2;

    // -------------------------------------------------------------------------
    // Stage 3B: BMC decoder using pre-registered Q9.3 u_q3 thresholds
    // -------------------------------------------------------------------------
    localparam ST_SEARCH = 1'b0;
    localparam ST_BITS   = 1'b1;

    reg        dec_state;
    reg [11:0] u_q3;
    reg [14:0] thr_half, thr_1p5, thr_2p25, thr_2p625, thr_4p0;
    reg [4:0]  bit_cnt;
    reg        half_one;
    reg [21:0] shift_bits;

    // Stage 3C: Dedicated cycle for CRC-4 + 3-line per-strip consensus
    reg        cand_valid;
    reg [21:0] cand_bits;
    reg [3:0]  strip_locked;
    reg [2:0]  strip_votes [0:3];
    reg [15:0] strip_cand  [0:3];
    reg [15:0] strip_data  [0:3];

    // Stage 3A2 start-sync check on registered sync_s_d1 (u in [3..48] px -> S in [24..384])
    // Narrow 9-bit S -> 13-bit products & 13-bit comparators for >150 MHz Fmax
    wire [8:0]  s9  = sync_s_d1[8:0];
    wire [12:0] s1  = {4'd0, s9};
    wire [12:0] s3  = {3'd0, s9, 1'b0} + s1;
    wire [12:0] s5  = {2'd0, s9, 2'b00} + s1;
    wire [12:0] s13 = {1'b0, s9, 3'b000} + {2'd0, s9, 2'b00} + s1;
    wire [12:0] s19 = {s9, 4'b0000} + {3'd0, s9, 1'b0} + s1;

    wire [12:0] r0_x32    = {r0_d1[7:0],     5'b00000};
    wire [12:0] r1_x16    = {1'b0, r1_d1[7:0], 4'b0000};
    wire [12:0] r2_x16    = {1'b0, r2_d1[7:0], 4'b0000};
    wire [12:0] r3_x16    = {1'b0, ev_len_d1[7:0], 4'b0000};

    wire r_prev_ok = (r_prev_d1[11:7] != 5'd0) || ({4'd0, r_prev_d1[6:0], 2'b00} >= s1);
    wire start_sync_hit =
        ev_color_d1 &&
        (sync_s_d1 >= 14'd24) && (sync_s_d1 <= 14'd384) &&
        r_prev_ok &&
        (r0_d1[11:8] == 4'd0)     && (r0_x32 >= s13) && (r0_x32 <= s19) &&
        (r1_d1[11:8] == 4'd0)     && (r1_x16 >= s1)  && (r1_x16 <= s3)  &&
        (r2_d1[11:8] == 4'd0)     && (r2_x16 >= s3)  && (r2_x16 <= s5)  &&
        (ev_len_d1[11:8] == 4'd0) && (r3_x16 >= s1)  && (r3_x16 <= s3);

    wire [14:0] r_q3_d2     = {ev_len_d2, 3'b000};
    wire        is_run_1u   = (r_q3_d2 >= thr_half) && (r_q3_d2 < thr_1p5);
    wire        is_run_2u   = (r_q3_d2 >= thr_1p5)  && (r_q3_d2 <= thr_2p625);
    wire        is_run_stop = (r_q3_d2 >= thr_2p25) && (r_q3_d2 <= thr_4p0);

    // 1/8 EMA tracking for u_q3 (clamped to [20, 400])
    wire [11:0] u_ema_1u_raw = u_q3 - {3'b000, u_q3[11:3]} + {3'b000, r_q3_d2[11:3]};
    wire [11:0] u_ema_2u_raw = u_q3 - {3'b000, u_q3[11:3]} + {3'b000, r_q3_d2[12:4]};
    wire [11:0] u_ema_1u = (u_ema_1u_raw < 12'd20)  ? 12'd20  :
                           (u_ema_1u_raw > 12'd400) ? 12'd400 : u_ema_1u_raw;
    wire [11:0] u_ema_2u = (u_ema_2u_raw < 12'd20)  ? 12'd20  :
                           (u_ema_2u_raw > 12'd400) ? 12'd400 : u_ema_2u_raw;

    wire [1:0]  cand_sid    = cand_bits[21:20];
    wire [15:0] cand_sdata  = cand_bits[19:4];
    wire        cand_crc_ok = (crc4_18(cand_bits[21:4]) == cand_bits[3:0]);

    // -------------------------------------------------------------------------
    // Stage 4: End-of-frame serial CRC-16/CCITT-FALSE + 2-frame match + CDC #1
    // -------------------------------------------------------------------------
    reg        crc16_busy;
    reg [5:0]  crc16_cnt;
    reg [15:0] crc16_reg;
    reg [47:0] crc16_shift;
    reg [63:0] eof_pkt;

    wire [15:0] crc16_next = (crc16_reg[15] ^ crc16_shift[47]) ?
                             ({crc16_reg[14:0], 1'b0} ^ 16'h1021) :
                             {crc16_reg[14:0], 1'b0};

    reg        prev_valid;
    reg [47:0] prev_body;
    reg        card_consumed;
    reg [47:0] last_exec_body;
    reg [5:0]  last_exec_seq;
    reg [2:0]  blank_frames;
    reg [2:0]  tx_stagger;
    reg [2:0]  eof_stagger;

    wire        eof_flags_v0 = (eof_pkt[63] == 1'b0);
    wire        eof_force    = eof_pkt[62];
    wire [5:0]  eof_seq      = eof_pkt[61:56];
    wire [7:0]  eof_op_addr  = eof_pkt[55:48];
    wire        eof_force_ok = eof_force && (eof_op_addr == 8'h0F);
    wire [47:0] eof_body     = eof_pkt[63:16];

    // Fast 1-LUT white/black hysteresis thresholds (>=160 white, <96 black)
    wire pix_hi = (g_r[7:5] >= 3'b101);
    wire pix_lo = (g_r[7:5] <  3'b011);
    wire next_bin_s2 = bin_cur ? !pix_lo : pix_hi;

    integer idx;
    always @(posedge clk_rx or negedge rst_rx_n) begin
        if (!rst_rx_n) begin
            de_r             <= 1'b0;
            de_d1            <= 1'b0;
            g_r              <= 8'd0;
            seen_active_line <= 1'b0;
            blank_cyc        <= 16'd0;
            cur_hact         <= 12'd0;
            last_hact        <= 12'd0;
            frame_eof_p      <= 1'b0;

            bin_cur          <= 1'b0;
            run_len          <= 12'd0;
            ev_valid         <= 1'b0;
            ev_color         <= 1'b0;
            ev_len           <= 12'd0;
            line_clr_s2      <= 1'b0;

            r_prev           <= 12'd0;
            r0               <= 12'd0;
            r1               <= 12'd0;
            r2               <= 12'd0;
            ev_d1            <= 1'b0;
            ev_color_d1      <= 1'b0;
            ev_len_d1        <= 12'd0;
            r_prev_d1        <= 12'd0;
            r0_d1            <= 12'd0;
            r1_d1            <= 12'd0;
            r2_d1            <= 12'd0;
            sync_s_d1        <= 14'd0;
            line_clr_s3      <= 1'b0;
            ev_d2            <= 1'b0;
            ev_len_d2        <= 12'd0;
            sync_s_d2        <= 12'd0;
            start_sync_hit_d2 <= 1'b0;

            dec_state        <= ST_SEARCH;
            u_q3             <= 12'd136;
            thr_half         <= 15'd68;
            thr_1p5          <= 15'd204;
            thr_2p25         <= 15'd306;
            thr_2p625        <= 15'd357;
            thr_4p0          <= 15'd544;
            bit_cnt          <= 5'd0;
            half_one         <= 1'b0;
            shift_bits       <= 22'd0;

            cand_valid       <= 1'b0;
            cand_bits        <= 22'd0;
            strip_locked     <= 4'b0000;
            for (idx = 0; idx < 4; idx = idx + 1) begin
                strip_votes[idx] <= 3'd0;
                strip_cand[idx]  <= 16'd0;
                strip_data[idx]  <= 16'd0;
            end

            crc16_busy       <= 1'b0;
            crc16_cnt        <= 6'd0;
            crc16_reg        <= 16'hFFFF;
            crc16_shift      <= 48'd0;
            eof_pkt          <= 64'd0;
            prev_valid       <= 1'b0;
            prev_body        <= 48'd0;
            card_consumed    <= 1'b0;
            last_exec_body   <= 48'd0;
            last_exec_seq    <= 6'd0;
            blank_frames     <= 3'd0;
            tx_pkt           <= 46'd0;
            tx_toggle        <= 1'b0;
            tx_stagger       <= 3'd0;
            rx_eof_toggle    <= 1'b0;
            rx_hact_width    <= 12'd0;
            eof_stagger      <= 3'd0;
        end else begin
            // -----------------------------------------------------------------
            // Staggered CDC toggles (4 clk_rx cycles >= 26.7 ns @ 150 MHz)
            // -----------------------------------------------------------------
            if (tx_stagger == 3'd4) begin
                tx_stagger <= 3'd0;
                tx_toggle  <= !tx_toggle;
            end else if (tx_stagger != 3'd0) begin
                tx_stagger <= tx_stagger + 3'd1;
            end

            if (eof_stagger == 3'd4) begin
                eof_stagger   <= 3'd0;
                rx_eof_toggle <= !rx_eof_toggle;
            end else if (eof_stagger != 3'd0) begin
                eof_stagger <= eof_stagger + 3'd1;
            end

            // -----------------------------------------------------------------
            // Stage 1: Register raw inputs & detect polarity-agnostic VBLANK EOF
            // -----------------------------------------------------------------
            de_r        <= hdmi_de;
            de_d1       <= de_r;
            g_r         <= hdmi_g;
            frame_eof_p <= 1'b0;

            if (de_r) begin
                blank_cyc <= 16'd0;
                if (!de_d1) begin
                    cur_hact <= 12'd1;
                end else if (cur_hact != 12'hFFF) begin
                    cur_hact <= cur_hact + 12'd1;
                end
            end else begin
                if (de_d1) begin
                    seen_active_line <= 1'b1;
                    last_hact        <= cur_hact;
                end
                if (seen_active_line) begin
                    if (blank_cyc == VBLANK_LIM) begin
                        seen_active_line <= 1'b0;
                        frame_eof_p      <= 1'b1;
                        rx_hact_width    <= last_hact;
                        eof_stagger      <= 3'd1;
                    end else begin
                        blank_cyc <= blank_cyc + 16'd1;
                    end
                end
            end

            // -----------------------------------------------------------------
            // Stage 2: Fast binarizer & run-length event pulse generator
            // -----------------------------------------------------------------
            ev_valid    <= 1'b0;
            line_clr_s2 <= 1'b0;
            if (de_r) begin
                if (!de_d1) begin
                    bin_cur     <= g_r[7];
                    run_len     <= 12'd1;
                    line_clr_s2 <= 1'b1;
                end else if (next_bin_s2 == bin_cur) begin
                    if (run_len != 12'hFFF)
                        run_len <= run_len + 12'd1;
                end else begin
                    ev_valid <= 1'b1;
                    ev_color <= bin_cur;
                    ev_len   <= run_len;
                    bin_cur  <= next_bin_s2;
                    run_len  <= 12'd1;
                end
            end else if (de_d1) begin
                // Flush trailing run at end of active scanline
                ev_valid <= 1'b1;
                ev_color <= bin_cur;
                ev_len   <= run_len;
            end

            // -----------------------------------------------------------------
            // Stage 3A: Shift run history & pre-add sync_s (13-bit add)
            // -----------------------------------------------------------------
            ev_d1 <= 1'b0;
            if (line_clr_s2) begin
                r_prev <= 12'd0;
                r0     <= 12'd0;
                r1     <= 12'd0;
                r2     <= 12'd0;
            end else if (ev_valid) begin
                ev_d1       <= 1'b1;
                ev_color_d1 <= ev_color;
                ev_len_d1   <= ev_len;
                r_prev_d1   <= r_prev;
                r0_d1       <= r0;
                r1_d1       <= r1;
                r2_d1       <= r2;
                sync_s_d1   <= {2'b00, r0} + {2'b00, r1} + {2'b00, r2} + {2'b00, ev_len};
                r_prev      <= r0;
                r0          <= r1;
                r1          <= r2;
                r2          <= ev_len;
            end

            // -----------------------------------------------------------------
            // Stage 3A2: Register start_sync_hit & align line_clr for Stage 3B
            // -----------------------------------------------------------------
            line_clr_s3 <= line_clr_s2;
            ev_d2       <= ev_d1 && !line_clr_s2;
            if (ev_d1) begin
                ev_len_d2         <= ev_len_d1;
                sync_s_d2         <= sync_s_d1[11:0];
                start_sync_hit_d2 <= start_sync_hit;
            end else begin
                start_sync_hit_d2 <= 1'b0;
            end

            // -----------------------------------------------------------------
            // Stage 3B: Registered threshold refresh (from current u_q3) + BMC FSM
            // -----------------------------------------------------------------
            thr_half  <= {4'd0, u_q3[11:1]};
            thr_1p5   <= {3'd0, u_q3} + {4'd0, u_q3[11:1]};
            thr_2p25  <= {2'd0, u_q3, 1'b0} + {5'd0, u_q3[11:2]};
            thr_2p625 <= {2'd0, u_q3, 1'b0} + {4'd0, u_q3[11:1]} + {6'd0, u_q3[11:3]};
            thr_4p0   <= {1'b0, u_q3, 2'b00};

            cand_valid <= 1'b0;
            if (line_clr_s3) begin
                dec_state <= ST_SEARCH;
                bit_cnt   <= 5'd0;
                half_one  <= 1'b0;
            end else if (ev_d2) begin
                if (dec_state == ST_SEARCH) begin
                    if (start_sync_hit_d2) begin
                        dec_state  <= ST_BITS;
                        u_q3       <= sync_s_d2;
                        bit_cnt    <= 5'd0;
                        half_one   <= 1'b0;
                        shift_bits <= 22'd0;
                    end
                end else begin
                    if (bit_cnt < 5'd22) begin
                        if (is_run_1u) begin
                            u_q3 <= u_ema_1u;
                            if (!half_one) begin
                                half_one <= 1'b1;
                            end else begin
                                half_one   <= 1'b0;
                                shift_bits <= {shift_bits[20:0], 1'b1};
                                bit_cnt    <= bit_cnt + 5'd1;
                            end
                        end else if (!half_one && is_run_2u) begin
                            u_q3       <= u_ema_2u;
                            shift_bits <= {shift_bits[20:0], 1'b0};
                            bit_cnt    <= bit_cnt + 5'd1;
                        end else begin
                            dec_state <= ST_SEARCH;
                        end
                    end else begin
                        if (is_run_stop) begin
                            cand_valid <= 1'b1;
                            cand_bits  <= shift_bits;
                        end
                        dec_state <= ST_SEARCH;
                    end
                end
            end

            // -----------------------------------------------------------------
            // Stage 3C: CRC-4 + 3-line per-strip consensus (own clock cycle)
            // -----------------------------------------------------------------
            if (cand_valid && cand_crc_ok && !strip_locked[cand_sid]) begin
                if ((strip_votes[cand_sid] != 3'd0) && (strip_cand[cand_sid] == cand_sdata)) begin
                    if (strip_votes[cand_sid] >= 3'd2) begin
                        strip_locked[cand_sid] <= 1'b1;
                        strip_data[cand_sid]   <= cand_sdata;
                        strip_votes[cand_sid]  <= 3'd3;
                    end else begin
                        strip_votes[cand_sid] <= strip_votes[cand_sid] + 3'd1;
                    end
                end else begin
                    strip_cand[cand_sid]  <= cand_sdata;
                    strip_votes[cand_sid] <= 3'd1;
                end
            end

            // -----------------------------------------------------------------
            // Stage 4: Frame EOF -> Serial CRC-16 + 2-frame match + edge lock
            // -----------------------------------------------------------------
            if (frame_eof_p) begin
                strip_locked <= 4'b0000;
                for (idx = 0; idx < 4; idx = idx + 1)
                    strip_votes[idx] <= 3'd0;

                if (&strip_locked) begin
                    eof_pkt     <= {strip_data[0], strip_data[1], strip_data[2], strip_data[3]};
                    crc16_busy  <= 1'b1;
                    crc16_cnt   <= 6'd48;
                    crc16_reg   <= 16'hFFFF;
                    crc16_shift <= {strip_data[0], strip_data[1], strip_data[2]};
                end else begin
                    prev_valid <= 1'b0;
                    if (blank_frames < 3'd4)
                        blank_frames <= blank_frames + 3'd1;
                    if (blank_frames >= 3'd3)
                        card_consumed <= 1'b0;
                end
            end else if (crc16_busy) begin
                crc16_reg   <= crc16_next;
                crc16_shift <= {crc16_shift[46:0], 1'b0};
                if (crc16_cnt == 6'd1) begin
                    crc16_busy <= 1'b0;
                    if ((crc16_next == eof_pkt[15:0]) && eof_flags_v0) begin
                        blank_frames <= 3'd0;
                        if (prev_valid && (prev_body == eof_body)) begin
                            if ((!card_consumed || (eof_body != last_exec_body)) &&
                                ((eof_seq != last_exec_seq) || eof_force_ok)) begin
                                tx_pkt         <= eof_body[45:0];
                                tx_stagger     <= 3'd1;
                                card_consumed  <= 1'b1;
                                last_exec_body <= eof_body;
                                last_exec_seq  <= eof_seq;
                            end
                        end else begin
                            prev_valid <= 1'b1;
                            prev_body  <= eof_body;
                        end
                    end else begin
                        prev_valid <= 1'b0;
                        if (blank_frames < 3'd4)
                            blank_frames <= blank_frames + 3'd1;
                        if (blank_frames >= 3'd3)
                            card_consumed <= 1'b0;
                    end
                end else begin
                    crc16_cnt <= crc16_cnt - 6'd1;
                end
            end
        end
    end

endmodule
