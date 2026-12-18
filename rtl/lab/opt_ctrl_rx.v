//==============================================================================
// Module     : opt_ctrl_rx
// Description: Lab-only streaming stacked 1D Biphase-Mark (BMC) optical command
//              decoder operating directly on raw left-eye DVP pixels (cam_l_pclk).
//              Zero BRAM; strict Verilog-2001; staggered-toggle CDC output.
//==============================================================================
`timescale 1ns / 1ps

module opt_ctrl_rx (
    input  wire        clk_cam,
    input  wire        rst_cam_n,

    input  wire        pix_valid,
    input  wire [15:0] pix_rgb565,
    input  wire [9:0]  pix_col,
    input  wire        frame_eof,

    output reg  [45:0] tx_pkt,
    output reg         tx_toggle
);

    // -------------------------------------------------------------------------
    // 1. Zero-multiplier luma & 3-tap horizontal smoothing
    // -------------------------------------------------------------------------
    wire [7:0] r8 = {pix_rgb565[15:11], pix_rgb565[15:13]};
    wire [7:0] g8 = {pix_rgb565[10:5],  pix_rgb565[10:9]};
    wire [7:0] b8 = {pix_rgb565[4:0],   pix_rgb565[4:2]};
    wire [9:0] y_sum = {2'b00, r8} + {1'b0, g8, 1'b0} + {2'b00, b8};
    wire [7:0] y_cur = y_sum[9:2];

    reg [7:0] y_d1, y_d2;
    wire [9:0] yf_sum = {2'b00, y_d2} + {1'b0, y_d1, 1'b0} + {2'b00, y_cur};
    wire [7:0] yf = (pix_col == 10'd0) ? y_cur : yf_sum[9:2];

    // -------------------------------------------------------------------------
    // 2. Per-scanline adaptive peak/valley envelope & symmetric hysteresis
    // -------------------------------------------------------------------------
    reg [7:0] env_hi, env_lo;
    reg       bin_cur, bin_valid;

    wire [7:0] env_span = (env_hi >= env_lo) ? (env_hi - env_lo) : 8'd0;
    wire [8:0] thr_sum  = {1'b0, env_hi} + {1'b0, env_lo};
    wire [7:0] env_thr  = thr_sum[8:1];
    wire [7:0] hyst_raw = {4'd0, env_span[7:4]};
    wire [7:0] env_hyst = (hyst_raw < 8'd6) ? 8'd6 : hyst_raw;

    reg next_bin;
    reg next_bin_valid;
    always @* begin
        next_bin = bin_cur;
        next_bin_valid = bin_valid;
        if (env_span >= 8'd48) begin
            if (!bin_valid) begin
                next_bin = (yf >= env_thr);
                next_bin_valid = 1'b1;
            end else if (!bin_cur) begin
                if ({1'b0, yf} > ({1'b0, env_thr} + {1'b0, env_hyst}))
                    next_bin = 1'b1;
            end else begin
                if (({1'b0, yf} + {1'b0, env_hyst}) < {1'b0, env_thr})
                    next_bin = 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // 3. CRC-4 (poly x^4 + x + 1 = 0x3, init 4'hF, MSB-first over 18 bits)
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
    // 4. RLE, 4B:1W:2B:1W Start Sync, Adaptive-u BMC & per-strip consensus
    // -------------------------------------------------------------------------
    localparam ST_SEARCH = 1'b0;
    localparam ST_BITS   = 1'b1;

    reg        dec_state;
    reg [9:0]  run_len;
    reg [9:0]  r_prev, r0, r1, r2;
    reg [10:0] u_q3;
    reg [4:0]  bit_cnt;
    reg        half_one;
    reg [21:0] shift_bits;

    // 4-strip consensus registers for the current frame
    reg [3:0]  strip_locked;
    reg [2:0]  strip_votes [0:3];
    reg [15:0] strip_cand  [0:3];
    reg [15:0] strip_data  [0:3];

    // Start Sync arithmetic (S = r0 + r1 + r2 + cur_run = 8u; zero division)
    wire [10:0] sync_s  = {1'b0, r0} + {1'b0, r1} + {1'b0, r2} + {1'b0, run_len};
    wire [15:0] sync_s1 = {5'd0, sync_s};
    wire [15:0] sync_s3 = {4'd0, sync_s, 1'b0} + sync_s1;
    wire [15:0] sync_s5 = {3'd0, sync_s, 2'b00} + sync_s1;
    wire [15:0] sync_s13 = {2'd0, sync_s, 3'b000} + {3'd0, sync_s, 2'b00} + sync_s1;
    wire [15:0] sync_s19 = {1'b0, sync_s, 4'b0000} + {4'd0, sync_s, 1'b0} + sync_s1;

    wire [15:0] r_prev_x4 = {4'd0, r_prev, 2'b00};
    wire [15:0] r0_x32    = {1'b0, r0, 5'b00000};
    wire [15:0] r1_x16    = {2'd0, r1, 4'b0000};
    wire [15:0] r2_x16    = {2'd0, r2, 4'b0000};
    wire [15:0] r3_x16    = {2'd0, run_len, 4'b0000};

    wire start_sync_hit =
        bin_cur &&
        (sync_s >= 11'd24) && (sync_s <= 11'd88) &&
        (r_prev_x4 >= sync_s1) &&
        (r0_x32 >= sync_s13) && (r0_x32 <= sync_s19) &&
        (r1_x16 >= sync_s1)  && (r1_x16 <= sync_s3) &&
        (r2_x16 >= sync_s3)  && (r2_x16 <= sync_s5) &&
        (r3_x16 >= sync_s1)  && (r3_x16 <= sync_s3);

    // BMC run classification (Q8.3)
    wire [12:0] r_q3     = {run_len, 3'b000};
    wire [12:0] u_ext    = {2'b00, u_q3};
    wire [12:0] u_half   = {3'b000, u_q3[10:1]};
    wire [12:0] u_qtr    = {4'b0000, u_q3[10:2]};
    wire [12:0] u_eighth = {5'b00000, u_q3[10:3]};
    wire [12:0] u_1p5    = u_ext + u_half;
    wire [12:0] u_2p25   = {1'b0, u_q3, 1'b0} + u_qtr;
    wire [12:0] u_2p625  = {1'b0, u_q3, 1'b0} + u_half + u_eighth;
    wire [12:0] u_4p0    = {u_q3, 2'b00};

    wire is_run_1u   = (r_q3 >= u_half) && (r_q3 < u_1p5);
    wire is_run_2u   = (r_q3 >= u_1p5)  && (r_q3 <= u_2p625);
    wire is_run_stop = (r_q3 >= u_2p25) && (r_q3 <= u_4p0);

    // 1/8 EMA tracking for u_q3 (clamped to [20, 96])
    wire [10:0] u_ema_1u_raw = u_q3 - {3'b000, u_q3[10:3]} + {3'b000, r_q3[10:3]};
    wire [10:0] u_ema_2u_raw = u_q3 - {3'b000, u_q3[10:3]} + {3'b000, r_q3[11:4]};
    wire [10:0] u_ema_1u = (u_ema_1u_raw < 11'd20) ? 11'd20 :
                           (u_ema_1u_raw > 11'd96) ? 11'd96 : u_ema_1u_raw;
    wire [10:0] u_ema_2u = (u_ema_2u_raw < 11'd20) ? 11'd20 :
                           (u_ema_2u_raw > 11'd96) ? 11'd96 : u_ema_2u_raw;

    wire [1:0]  rx_sid   = shift_bits[21:20];
    wire [15:0] rx_sdata = shift_bits[19:4];
    wire        rx_crc_ok = (crc4_18(shift_bits[21:4]) == shift_bits[3:0]);

    // -------------------------------------------------------------------------
    // 5. End-of-frame serial CRC-16/CCITT-FALSE + 2-frame match + edge lock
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
    reg [1:0]  tx_stagger;

    wire       eof_flags_v0 = (eof_pkt[63] == 1'b0);
    wire       eof_force    = eof_pkt[62];
    wire [5:0] eof_seq      = eof_pkt[61:56];
    wire [7:0] eof_op_addr  = eof_pkt[55:48];
    wire       eof_force_ok = eof_force && (eof_op_addr == 8'h0F);
    wire [47:0] eof_body    = eof_pkt[63:16];

    integer idx;
    always @(posedge clk_cam or negedge rst_cam_n) begin
        if (!rst_cam_n) begin
            y_d1           <= 8'd0;
            y_d2           <= 8'd0;
            env_hi         <= 8'd0;
            env_lo         <= 8'd0;
            bin_cur        <= 1'b0;
            bin_valid      <= 1'b0;
            dec_state      <= ST_SEARCH;
            run_len        <= 10'd0;
            r_prev         <= 10'd0;
            r0             <= 10'd0;
            r1             <= 10'd0;
            r2             <= 10'd0;
            u_q3           <= 11'd48;
            bit_cnt        <= 5'd0;
            half_one       <= 1'b0;
            shift_bits     <= 22'd0;
            strip_locked   <= 4'b0000;
            for (idx = 0; idx < 4; idx = idx + 1) begin
                strip_votes[idx] <= 3'd0;
                strip_cand[idx]  <= 16'd0;
                strip_data[idx]  <= 16'd0;
            end
            crc16_busy     <= 1'b0;
            crc16_cnt      <= 6'd0;
            crc16_reg      <= 16'hFFFF;
            crc16_shift    <= 48'd0;
            eof_pkt        <= 64'd0;
            prev_valid     <= 1'b0;
            prev_body      <= 48'd0;
            card_consumed  <= 1'b0;
            last_exec_body <= 48'd0;
            last_exec_seq  <= 6'd0;
            blank_frames   <= 3'd0;
            tx_pkt         <= 46'd0;
            tx_toggle      <= 1'b0;
            tx_stagger     <= 2'd0;
        end else begin
            // Staggered toggle CDC (2 cam_l_pclk cycles after tx_pkt latches)
            if (tx_stagger == 2'd1) begin
                tx_stagger <= 2'd2;
            end else if (tx_stagger == 2'd2) begin
                tx_stagger <= 2'd0;
                tx_toggle  <= !tx_toggle;
            end

            // Active scanline streaming pixel decode
            if (pix_valid) begin
                if (pix_col == 10'd0) begin
                    y_d1      <= y_cur;
                    y_d2      <= y_cur;
                    env_hi    <= y_cur;
                    env_lo    <= y_cur;
                    bin_cur   <= 1'b0;
                    bin_valid <= 1'b0;
                    dec_state <= ST_SEARCH;
                    run_len   <= 10'd0;
                    r_prev    <= 10'd0;
                    r0        <= 10'd0;
                    r1        <= 10'd0;
                    r2        <= 10'd0;
                    bit_cnt   <= 5'd0;
                    half_one  <= 1'b0;
                end else begin
                    y_d2 <= y_d1;
                    y_d1 <= y_cur;

                    // Envelope update
                    if (yf > env_hi)
                        env_hi <= yf;
                    else if ((pix_col[2:0] == 3'd7) && (env_span > 8'd32))
                        env_hi <= env_hi - 8'd1;

                    if (yf < env_lo)
                        env_lo <= yf;
                    else if ((pix_col[2:0] == 3'd7) && (env_span > 8'd32))
                        env_lo <= env_lo + 8'd1;

                    bin_valid <= next_bin_valid;
                    bin_cur   <= next_bin;

                    if (!bin_valid) begin
                        run_len <= next_bin_valid ? 10'd1 : 10'd0;
                    end else if (next_bin == bin_cur) begin
                        if (run_len != 10'd1023)
                            run_len <= run_len + 10'd1;
                    end else begin
                        // Edge detected: run_len holds completed run of color bin_cur
                        run_len <= 10'd1;
                        r_prev  <= r0;
                        r0      <= r1;
                        r1      <= r2;
                        r2      <= run_len;

                        if (dec_state == ST_SEARCH) begin
                            if (start_sync_hit) begin
                                dec_state  <= ST_BITS;
                                u_q3       <= sync_s;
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
                                // Stop Sync check + CRC-4 + per-strip 3-line consensus
                                if (is_run_stop && rx_crc_ok && !strip_locked[rx_sid]) begin
                                    if ((strip_votes[rx_sid] != 3'd0) && (strip_cand[rx_sid] == rx_sdata)) begin
                                        if (strip_votes[rx_sid] >= 3'd2) begin
                                            strip_locked[rx_sid] <= 1'b1;
                                            strip_data[rx_sid]   <= rx_sdata;
                                            strip_votes[rx_sid]  <= 3'd3;
                                        end else begin
                                            strip_votes[rx_sid] <= strip_votes[rx_sid] + 3'd1;
                                        end
                                    end else begin
                                        strip_cand[rx_sid]  <= rx_sdata;
                                        strip_votes[rx_sid] <= 3'd1;
                                    end
                                end
                                dec_state <= ST_SEARCH;
                            end
                        end
                    end
                end
            end

            // Frame EOF: kick serial CRC-16 if all 4 strips locked, else count blank
            if (frame_eof) begin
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
                                tx_stagger     <= 2'd1;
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
