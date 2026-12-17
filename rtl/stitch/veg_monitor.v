// veg_monitor | PGL50H dual-camera vegetation restoration monitoring
`timescale 1ns / 1ps
`include "stitch_params.vh"

module veg_monitor #(
    parameter [10:0]  PANO_W  = `DEF_PANO_W,
    parameter [9:0]   PANO_H  = `DEF_PANO_H,
    parameter integer SEC_CYC = 49_200_000,
    parameter         FIELD_MODE = 1'b1  // 0 restores the 7D71F186 rules
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    input  wire        blend_vsync,
    input  wire        blend_de,
    input  wire        blend_in_pano,
    input  wire        blend_valid_mask,
    input  wire [10:0] blend_pano_x,
    input  wire [9:0]  blend_pano_y,
    input  wire [23:0] blend_rgb,

    input  wire [1:0]  view_mode,
    input  wire        scan_vsync,
    input  wire        geometry_changed,
    input  wire        auto_busy,
    input  wire        disp_fresh_toggle,
    input  wire        base_confirm,

    output wire [35:0]  veg_cell_state,
    output wire [125:0] veg_cell_cov,
    output wire [17:0]  veg_cell_valid,
    output reg  [1:0]   veg_phase,
    output wire         veg_paused,
    output reg  [6:0]   veg_period,
    output reg  [3:0]   veg_sample_idx,
    output reg  [4:0]   veg_red_cnt,
    output reg  [4:0]   veg_yel_cnt,
    output reg  [4:0]   veg_gry_cnt
);

    localparam integer CELL_W = (PANO_W >= 1024) ? 128 : ((PANO_W >= 384) ? 48 : ((PANO_W >= 192) ? 24 : 16));
    localparam integer CELL_H = (PANO_H >= 480)  ? 128 : ((PANO_H >= 120) ? 32 : ((PANO_H >= 36)  ? 12 : 4));
    localparam integer GRID_X0 = (PANO_W - 6 * CELL_W) / 2;
    localparam integer GRID_Y0 = (PANO_H - 3 * CELL_H) / 2;
    localparam integer INSET_X = (CELL_W >= 128) ? 8 : ((CELL_W >= 24) ? 2 : 0);
    localparam integer INSET_Y = (CELL_H >= 128) ? 8 : ((CELL_H >= 12) ? 2 : 0);
    localparam integer INNER_W = CELL_W - 2 * INSET_X;
    localparam integer INNER_H = CELL_H - 2 * INSET_Y;
    localparam integer INNER_AREA = INNER_W * INNER_H;
    localparam integer MIN_VALID_V = (INNER_AREA * 9 + 9) / 10;

    localparam [1:0] PHASE_LIVE = 2'd0, PHASE_BASE = 2'd1, PHASE_RUN = 2'd2, PHASE_REBASE = 2'd3;
    localparam [1:0] CS_NORMAL = 2'd0, CS_WATCH = 2'd1, CS_PRIORITY = 2'd2, CS_MISSING = 2'd3;

    // -------------------------------------------------------------------------
    // 1. Fresh-frame CDC (1-bit toggle) & pause gating
    // -------------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg fresh_meta, fresh_sync;
    reg fresh_prev, frame_has_new, cur_frame_fresh, no_new_frame;
    reg [1:0] stale_cnt;

    wire view_single = (view_mode == `VIEW_LEFT) || (view_mode == `VIEW_RIGHT);
    assign veg_paused = view_single || auto_busy || no_new_frame;

    // Capture the source selection on the same VSYNC as warp_coord_gen.
    // Keep the verdict through the delayed end of this frame, including
    // transitions back to panorama and cancelled calibration probes.
    reg scan_blocked, discard_frame;
    wire source_blocked = view_single || auto_busy;

    // -------------------------------------------------------------------------
    // 2. Pixel coordinate decode + ExG / luma classification (1 pipeline stage)
    // -------------------------------------------------------------------------
    wire in_gx = (blend_pano_x >= GRID_X0) && (blend_pano_x < GRID_X0 + 6 * CELL_W);
    wire in_gy = (blend_pano_y >= GRID_Y0) && (blend_pano_y < GRID_Y0 + 3 * CELL_H);
    wire [10:0] rx = blend_pano_x - GRID_X0;
    wire [9:0]  ry = blend_pano_y - GRID_Y0;

    reg [2:0] cell_col;
    reg [7:0] lx;
    always @* begin
        if (rx < CELL_W)          begin cell_col = 3'd0; lx = rx[7:0]; end
        else if (rx < 2 * CELL_W) begin cell_col = 3'd1; lx = rx - CELL_W; end
        else if (rx < 3 * CELL_W) begin cell_col = 3'd2; lx = rx - 2 * CELL_W; end
        else if (rx < 4 * CELL_W) begin cell_col = 3'd3; lx = rx - 3 * CELL_W; end
        else if (rx < 5 * CELL_W) begin cell_col = 3'd4; lx = rx - 4 * CELL_W; end
        else                      begin cell_col = 3'd5; lx = rx - 5 * CELL_W; end
    end

    reg [1:0] cell_row;
    reg [7:0] ly;
    always @* begin
        if (ry < CELL_H)          begin cell_row = 2'd0; ly = ry[7:0]; end
        else if (ry < 2 * CELL_H) begin cell_row = 2'd1; ly = ry - CELL_H; end
        else                      begin cell_row = 2'd2; ly = ry - 2 * CELL_H; end
    end

    wire [4:0] row_x6   = {1'b0, cell_row, 2'b00} + {2'b00, cell_row, 1'b0};
    wire [4:0] cell_idx = row_x6 + {2'b00, cell_col};

    wire [7:0] pix_r = blend_rgb[23:16];
    wire [7:0] pix_g = blend_rgb[15:8];
    wire [7:0] pix_b = blend_rgb[7:0];
    wire [9:0] luma_sum = {2'b00, pix_r} + {1'b0, pix_g, 1'b0} + {2'b00, pix_b};
    wire [7:0] luma_y = luma_sum[9:2];
    wire [9:0] g2 = {1'b0, pix_g, 1'b0};
    wire [9:0] rb24 = {2'b00, pix_r} + {2'b00, pix_b} + 10'd24;

    wire in_inner = in_gx && in_gy &&
                    (lx >= INSET_X) && (lx < CELL_W - INSET_X) &&
                    (ly >= INSET_Y) && (ly < CELL_H - INSET_Y);
    wire pix_v = blend_de && blend_in_pano && blend_valid_mask && in_inner &&
                 (luma_y >= 8'd28) && (luma_y <= 8'd235);
    // In shade keep a green margin above RGB565 rounding noise. Require
    // ExG >= max(12, floor(Y/4)). The original branch still covers bright pixels.
    wire [9:0] shade_min = (luma_y < 8'd48) ? 10'd12 : {4'd0, luma_y[7:2]};
    wire shade_green = luma_y < 8'd96 &&
                       {1'b0,pix_g} >= {1'b0,pix_b} + 9'd5 &&
                       g2 >= {2'b00,pix_r} + {2'b00,pix_b} + shade_min;
    wire pix_k = pix_v && (pix_g > pix_r) && (pix_g > pix_b) &&
                 ((g2 >= rb24) || (FIELD_MODE && shade_green));

    // Dark objects intruding from the lower edge can obscure the last row.
    // Only optically black pixels with valid geometry in the lower half of
    // row C contribute to this allowance. Never include them in K or V.
    localparam integer MIN_VISIBLE = (INNER_AREA * 3 + 4) / 5;
    wire edge_black = FIELD_MODE && blend_de && blend_in_pano && blend_valid_mask &&
                      in_inner && cell_row == 2'd2 && ly >= CELL_H/2 && luma_y < 8'd20;
    reg s1_edge_black;
    reg [13:0] edge_count [0:5];

    reg       s1_v, s1_k, vs_s1, vs_s2;
    reg [4:0] s1_idx;
    wire vs_rise = vs_s1 && !vs_s2;
    wire vs_fall = !blend_vsync && vs_s1;

    // -------------------------------------------------------------------------
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            scan_blocked <= 1'b1;
            discard_frame <= 1'b1;
        end else begin
            if (scan_vsync) scan_blocked <= source_blocked;
            if (vs_fall) discard_frame <= scan_blocked || source_blocked;
            else if (source_blocked || geometry_changed) discard_frame <= 1'b1;
        end
    end

    // 3. Per-cell V / K accumulators and VBLANK divider + period commit FSM
    // -------------------------------------------------------------------------
    reg [14:0] acc_v [0:17];
    reg [14:0] acc_k [0:17];
    reg        live_valid [0:17];
    reg [6:0]  live_cov   [0:17];

    reg        base_valid   [0:17];
    reg [6:0]  base_cov     [0:17];
    reg [6:0]  hist1_cov    [0:17];
    reg [6:0]  hist2_cov    [0:17];
    reg [1:0]  drop_streak  [0:17];
    reg [1:0]  low_streak   [0:17];
    reg [1:0]  rec_streak   [0:17];
    reg [1:0]  alert_state  [0:17];
    reg        curr_missing [0:17];

    reg [1:0]  disp_state   [0:17];
    reg [6:0]  disp_cov     [0:17];
    reg        disp_valid   [0:17];

    genvar g;
    generate for (g = 0; g < 18; g = g + 1) begin : pack_cells
        assign veg_cell_state[g*2 +: 2] = disp_state[g];
        assign veg_cell_cov[g*7 +: 7]   = disp_cov[g];
        assign veg_cell_valid[g]        = disp_valid[g];
    end endgenerate

    localparam [2:0]
        ST_IDLE        = 3'd0,
        ST_DIV_LOAD    = 3'd1,
        ST_DIV_RUN     = 3'd2,
        ST_DIV_DONE    = 3'd3,
        ST_LIVE_PUB    = 3'd4,
        ST_SAMPLE_WR   = 3'd5,
        ST_COMMIT_RD   = 3'd6,
        ST_COMMIT_SORT = 3'd7;

    reg [2:0]  fsm_state;
    reg [4:0]  idx;
    reg [2:0]  div_step;
    reg [14:0] div_den;
    reg [20:0] div_rem;
    reg [6:0]  div_q;
    reg        frame_usable_lat, pending_base, sec_armed;
    localparam integer TIMER_BITS = SEC_CYC <= 1 ? 1 : $clog2(SEC_CYC);
    localparam [TIMER_BITS-1:0] SECOND_LAST = SEC_CYC-1;
    reg [TIMER_BITS-1:0] sec_ticks;
    wire collecting = veg_phase==PHASE_BASE || veg_phase==PHASE_RUN;
    reg [3:0]  slot_idx, sort_step, v_cnt;
    reg [6:0]  sort_buf [0:9];
    reg [4:0]  cnt_r, cnt_y, cnt_g;

    reg [14:0] idx_acc_v, idx_acc_k;
    reg        idx_live_valid, idx_base_valid;
    reg [6:0]  idx_live_cov, idx_base_cov, idx_hist2_cov;
    reg [1:0]  idx_drop_streak, idx_low_streak, idx_rec_streak, idx_alert_state;
    always @* begin
        case (idx)
            5'd0, 5'd1, 5'd2, 5'd3, 5'd4, 5'd5, 5'd6, 5'd7, 5'd8,
            5'd9, 5'd10, 5'd11, 5'd12, 5'd13, 5'd14, 5'd15, 5'd16, 5'd17: begin
                idx_acc_v       = acc_v[idx];
                idx_acc_k       = acc_k[idx];
                idx_live_valid  = live_valid[idx];
                idx_live_cov    = live_cov[idx];
                idx_base_valid  = base_valid[idx];
                idx_base_cov    = base_cov[idx];
                idx_hist2_cov   = hist2_cov[idx];
                idx_drop_streak = drop_streak[idx];
                idx_low_streak  = low_streak[idx];
                idx_rec_streak  = rec_streak[idx];
                idx_alert_state = alert_state[idx];
            end
            default: begin
                idx_acc_v       = 15'd0;
                idx_acc_k       = 15'd0;
                idx_live_valid  = 1'b0;
                idx_live_cov    = 7'd0;
                idx_base_valid  = 1'b0;
                idx_base_cov    = 7'd0;
                idx_hist2_cov   = 7'd0;
                idx_drop_streak = 2'd0;
                idx_low_streak  = 2'd0;
                idx_rec_streak  = 2'd0;
                idx_alert_state = 2'd0;
            end
        endcase
    end

    // 10-sample x 18-cell memory ({sample[3:0], cell[4:0]}, 1-cycle synchronous read)
    reg [7:0] sample_mem [0:511];
    reg [7:0] mem_rdata;
    wire       mem_we    = (fsm_state == ST_SAMPLE_WR);
    wire [8:0] mem_addr  = mem_we ? {veg_sample_idx, idx} : {slot_idx, idx};
    wire [7:0] mem_wdata = {idx_live_valid, idx_live_valid ? idx_live_cov : 7'd127};
    always @(posedge clk_vout) begin
        if (mem_we) sample_mem[mem_addr] <= mem_wdata;
        mem_rdata <= sample_mem[mem_addr];
    end

    wire [21:0] shifted_den = ({7'd0, div_den} << div_step);
    wire        div_ge      = ({1'b0, div_rem} >= shifted_den);
    wire [20:0] div_rem_nxt = div_ge ? (div_rem - shifted_den[20:0]) : div_rem;
    wire [6:0]  div_q_nxt   = div_ge ? (div_q | (7'd1 << div_step)) : div_q;

    // Odd-even comparator pairs for 10-element sort buffer
    wire [6:0] cmp01_lo = (sort_buf[0] <= sort_buf[1]) ? sort_buf[0] : sort_buf[1];
    wire [6:0] cmp01_hi = (sort_buf[0] <= sort_buf[1]) ? sort_buf[1] : sort_buf[0];
    wire [6:0] cmp23_lo = (sort_buf[2] <= sort_buf[3]) ? sort_buf[2] : sort_buf[3];
    wire [6:0] cmp23_hi = (sort_buf[2] <= sort_buf[3]) ? sort_buf[3] : sort_buf[2];
    wire [6:0] cmp45_lo = (sort_buf[4] <= sort_buf[5]) ? sort_buf[4] : sort_buf[5];
    wire [6:0] cmp45_hi = (sort_buf[4] <= sort_buf[5]) ? sort_buf[5] : sort_buf[4];
    wire [6:0] cmp67_lo = (sort_buf[6] <= sort_buf[7]) ? sort_buf[6] : sort_buf[7];
    wire [6:0] cmp67_hi = (sort_buf[6] <= sort_buf[7]) ? sort_buf[7] : sort_buf[6];
    wire [6:0] cmp89_lo = (sort_buf[8] <= sort_buf[9]) ? sort_buf[8] : sort_buf[9];
    wire [6:0] cmp89_hi = (sort_buf[8] <= sort_buf[9]) ? sort_buf[9] : sort_buf[8];

    wire [6:0] cmp12_lo = (sort_buf[1] <= sort_buf[2]) ? sort_buf[1] : sort_buf[2];
    wire [6:0] cmp12_hi = (sort_buf[1] <= sort_buf[2]) ? sort_buf[2] : sort_buf[1];
    wire [6:0] cmp34_lo = (sort_buf[3] <= sort_buf[4]) ? sort_buf[3] : sort_buf[4];
    wire [6:0] cmp34_hi = (sort_buf[3] <= sort_buf[4]) ? sort_buf[4] : sort_buf[3];
    wire [6:0] cmp56_lo = (sort_buf[5] <= sort_buf[6]) ? sort_buf[5] : sort_buf[6];
    wire [6:0] cmp56_hi = (sort_buf[5] <= sort_buf[6]) ? sort_buf[6] : sort_buf[5];
    wire [6:0] cmp78_lo = (sort_buf[7] <= sort_buf[8]) ? sort_buf[7] : sort_buf[8];
    wire [6:0] cmp78_hi = (sort_buf[7] <= sort_buf[8]) ? sort_buf[8] : sort_buf[7];

    wire [7:0] sum_34 = {1'b0, sort_buf[3]} + {1'b0, sort_buf[4]};
    wire [7:0] sum_45 = {1'b0, sort_buf[4]} + {1'b0, sort_buf[5]};
    wire       period_valid = (v_cnt >= 4'd8);
    wire [6:0] period_cov   = (v_cnt == 4'd8) ? sum_34[7:1] :
                              (v_cnt == 4'd9) ? sort_buf[4] : sum_45[7:1];

    wire        fresh_edge   = (fresh_sync != fresh_prev);
    wire [14:0] cur_v        = idx_acc_v;
    wire [14:0] cur_k        = idx_acc_k;
    reg [13:0] idx_edge;
    always @* begin
        case (idx)
            5'd12, 5'd13, 5'd14, 5'd15, 5'd16, 5'd17: idx_edge = edge_count[idx-5'd12];
            default: idx_edge = 14'd0;
        endcase
    end
    wire partial_ok = FIELD_MODE && cur_v >= MIN_VISIBLE &&
                      ({1'b0,cur_v} + {2'b00,idx_edge} >= MIN_VALID_V);
    wire [4:0]  nx_live_g    = cnt_g + {4'd0, !idx_live_valid};
    wire        drop15       = (idx_base_cov >= 7'd15) && (period_cov <= idx_base_cov - 7'd15);
    wire        low30        = (period_cov < 7'd30);
    wire        rec_ok       = (period_cov >= 7'd35) && ({1'b0, period_cov} + 8'd10 > {1'b0, idx_base_cov});
    wire [1:0]  nx_drop      = drop15 ? (idx_drop_streak == 2'd3 ? 2'd3 : idx_drop_streak + 2'd1) : 2'd0;
    wire [1:0]  nx_low       = low30  ? (idx_low_streak  == 2'd3 ? 2'd3 : idx_low_streak  + 2'd1) : 2'd0;
    wire [1:0]  nx_rec       = rec_ok ? (idx_rec_streak  == 2'd2 ? 2'd2 : idx_rec_streak  + 2'd1) : 2'd0;
    wire        trig_drop3   = (nx_drop == 2'd3);
    wire        trig_low3    = (nx_low == 2'd3) && ({1'b0, period_cov} < {1'b0, idx_hist2_cov} + 8'd5);
    wire [1:0]  legacy_alert = (trig_drop3 || trig_low3) ? CS_PRIORITY :
                               (idx_alert_state == CS_PRIORITY) ? ((nx_rec == 2'd2) ? CS_NORMAL : CS_PRIORITY) :
                               (drop15 || low30) ? CS_WATCH :
                               (idx_alert_state == CS_WATCH) ? ((nx_rec == 2'd2) ? CS_NORMAL : CS_WATCH) : CS_NORMAL;
    // Sustained loss with appreciable green remaining is a watch, not bare
    // ground. Stable sparse sites also need evidence of loss or very low cover.
    wire loss5 = ({1'b0,period_cov} + 8'd5 <= {1'b0,idx_base_cov});
    wire priority_now = low30 && (trig_drop3 || (trig_low3 && (loss5 || period_cov < 7'd12)));
    wire was_priority = (idx_alert_state == CS_PRIORITY);
    wire field_red = priority_now || (was_priority && low30);
    wire needs_watch = drop15 || low30 ||
                       ((idx_alert_state != CS_NORMAL) && nx_rec != 2'd2);
    wire [1:0] field_alert = field_red ? CS_PRIORITY : needs_watch ? CS_WATCH : CS_NORMAL;
    wire [1:0] nx_alert = FIELD_MODE ? field_alert : legacy_alert;
    wire        commit_add_r = (veg_phase != PHASE_BASE) && idx_base_valid && period_valid && (nx_alert == CS_PRIORITY);
    wire        commit_add_y = (veg_phase != PHASE_BASE) && idx_base_valid && period_valid && (nx_alert == CS_WATCH);
    wire        commit_add_g = (veg_phase == PHASE_BASE) ? !period_valid : (!idx_base_valid || !period_valid);
    wire [4:0]  nx_commit_r  = cnt_r + {4'd0, commit_add_r};
    wire [4:0]  nx_commit_y  = cnt_y + {4'd0, commit_add_y};
    wire [4:0]  nx_commit_g  = cnt_g + {4'd0, commit_add_g};

    integer i;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            fresh_meta <= 1'b0; fresh_sync <= 1'b0; fresh_prev <= 1'b0;
            frame_has_new <= 1'b0; cur_frame_fresh <= 1'b0;
            no_new_frame <= 1'b1; stale_cnt <= 2'd2;
            {s1_v, s1_k, vs_s1, vs_s2, s1_idx} <= 0;
            s1_edge_black <= 1'b0;
            for (i = 0; i < 6; i = i + 1) edge_count[i] <= 14'd0;
            fsm_state <= ST_IDLE;
            idx <= 5'd0; div_step <= 3'd0; div_den <= 15'd0; div_rem <= 21'd0; div_q <= 7'd0;
            frame_usable_lat <= 1'b0; pending_base <= 1'b0; sec_armed <= 1'b0;
            sec_ticks <= 0;
            slot_idx <= 4'd0; sort_step <= 4'd0; v_cnt <= 4'd0;
            veg_phase <= PHASE_LIVE; veg_period <= 7'd0; veg_sample_idx <= 4'd0;
            {veg_red_cnt, veg_yel_cnt, veg_gry_cnt} <= 0;
            {cnt_r, cnt_y, cnt_g} <= 0;
            for (i = 0; i < 10; i = i + 1) sort_buf[i] <= 7'd127;
            for (i = 0; i < 18; i = i + 1) begin
                acc_v[i] <= 15'd0; acc_k[i] <= 15'd0;
                live_valid[i] <= 1'b0; live_cov[i] <= 7'd0;
                base_valid[i] <= 1'b0; base_cov[i] <= 7'd0;
                hist1_cov[i] <= 7'd0; hist2_cov[i] <= 7'd0;
                drop_streak[i] <= 2'd0; low_streak[i] <= 2'd0; rec_streak[i] <= 2'd0;
                alert_state[i] <= CS_NORMAL; curr_missing[i] <= 1'b0;
                disp_state[i] <= CS_NORMAL; disp_cov[i] <= 7'd0; disp_valid[i] <= 1'b0;
            end
        end else begin
            // 1. Fresh-frame 2-FF sync & vs_fall alignment
            fresh_meta <= disp_fresh_toggle;
            fresh_sync <= fresh_meta;
            fresh_prev <= fresh_sync;

            vs_s1 <= blend_vsync;
            vs_s2 <= vs_s1;
            if (vs_fall) begin
                cur_frame_fresh <= frame_has_new || fresh_edge;
                frame_has_new   <= 1'b0;
                if (frame_has_new || fresh_edge) begin
                    stale_cnt    <= 2'd0;
                    no_new_frame <= 1'b0;
                end else if (stale_cnt < 2'd2) begin
                    stale_cnt <= stale_cnt + 2'd1;
                    if (stale_cnt == 2'd1) no_new_frame <= 1'b1;
                end
            end else if (fresh_edge) begin
                frame_has_new <= 1'b1;
                stale_cnt     <= 2'd0;
                no_new_frame  <= 1'b0;
            end

            // 2. Pixel pipeline & accumulation (zero-gap aligned with vs_s1)
            s1_edge_black <= edge_black;
            if (s1_edge_black)
                edge_count[s1_idx-5'd12] <= edge_count[s1_idx-5'd12] + 14'd1;
            s1_v   <= pix_v;
            s1_k   <= pix_k;
            s1_idx <= cell_idx;
            if (s1_v) begin
                acc_v[s1_idx] <= acc_v[s1_idx] + 15'd1;
                if (s1_k) acc_k[s1_idx] <= acc_k[s1_idx] + 15'd1;
            end

            // 3. Latch baseline confirm request if FSM is busy
            if (base_confirm && fsm_state != ST_IDLE) pending_base <= 1'b1;

            // A tick requests one sample. Waiting for a usable frame never
            // shifts the next deadline. Coalesce missed ticks, never catch up
            // by counting the same image twice.
            if (collecting && !veg_paused) begin
                if (sec_ticks == SECOND_LAST) begin
                    sec_ticks <= 0;
                    sec_armed <= 1'b1;
                end else sec_ticks <= sec_ticks + 1'b1;
            end

            // 5. Control FSM
            case (fsm_state)
                ST_IDLE: begin
                    if (geometry_changed || pending_base || base_confirm) begin
                        // Geometry only changes at input SOF, while the blend
                        // stream is still idle. Never compare different ROIs.
                        pending_base   <= 1'b0;
                        veg_phase      <= geometry_changed ?
                            (veg_phase==PHASE_LIVE ? PHASE_LIVE : PHASE_REBASE) : PHASE_BASE;
                        veg_period     <= 7'd0;
                        veg_sample_idx <= 4'd0;
                        sec_ticks      <= 0;
                        sec_armed      <= !geometry_changed;
                        if (vs_rise || geometry_changed)
                            for (i = 0; i < 6; i = i + 1) edge_count[i] <= 14'd0;
                        if (geometry_changed) veg_gry_cnt <= 5'd18;
                        veg_red_cnt    <= 5'd0;
                        veg_yel_cnt    <= 5'd0;
                        for (i = 0; i < 18; i = i + 1) begin
                            if (vs_rise || geometry_changed) begin
                                acc_v[i] <= 15'd0;
                                acc_k[i] <= 15'd0;
                            end
                            base_valid[i]   <= 1'b0;
                            drop_streak[i]  <= 2'd0;
                            low_streak[i]   <= 2'd0;
                            rec_streak[i]   <= 2'd0;
                            alert_state[i]  <= CS_NORMAL;
                            curr_missing[i] <= 1'b0;
                            if (geometry_changed) begin
                                disp_valid[i] <= 1'b0;
                                disp_cov[i]   <= 7'd0;
                            end
                            disp_state[i] <= (geometry_changed || !disp_valid[i]) ? CS_MISSING : CS_NORMAL;
                        end
                    end else if (vs_rise) begin
                        frame_usable_lat <= !discard_frame && !source_blocked && cur_frame_fresh;
                        idx              <= 5'd0;
                        fsm_state        <= ST_DIV_LOAD;
                    end
                end

                ST_DIV_LOAD: begin
                    acc_v[idx] <= 15'd0;
                    acc_k[idx] <= 15'd0;
                    if (idx >= 12 && idx <= 17) edge_count[idx-5'd12] <= 14'd0;
                    if (cur_v < MIN_VALID_V && !partial_ok) begin
                        live_valid[idx] <= 1'b0;
                        live_cov[idx]   <= 7'd127;
                        if (idx == 5'd17) fsm_state <= ST_DIV_DONE;
                        else idx <= idx + 5'd1;
                    end else begin
                        div_den   <= cur_v;
                        div_rem   <= ({6'd0, cur_k} << 6) + ({6'd0, cur_k} << 5) +
                                     ({6'd0, cur_k} << 2) + {7'd0, cur_v[14:1]};
                        div_q     <= 7'd0;
                        div_step  <= 3'd6;
                        fsm_state <= ST_DIV_RUN;
                    end
                end

                ST_DIV_RUN: begin
                    div_rem <= div_rem_nxt;
                    div_q   <= div_q_nxt;
                    if (div_step != 3'd0) begin
                        div_step <= div_step - 3'd1;
                    end else begin
                        live_valid[idx] <= 1'b1;
                        live_cov[idx]   <= (div_q_nxt > 7'd100) ? 7'd100 : div_q_nxt;
                        if (idx == 5'd17) fsm_state <= ST_DIV_DONE;
                        else begin
                            idx       <= idx + 5'd1;
                            fsm_state <= ST_DIV_LOAD;
                        end
                    end
                end

                ST_DIV_DONE: begin
                    if (!frame_usable_lat) begin
                        fsm_state <= ST_IDLE;
                    end else if (!collecting) begin
                        idx       <= 5'd0;
                        {cnt_r, cnt_y, cnt_g} <= 0;
                        fsm_state <= ST_LIVE_PUB;
                    end else if (sec_armed) begin
                        idx       <= 5'd0;
                        sec_armed <= 1'b0;
                        fsm_state <= ST_SAMPLE_WR;
                    end else if (veg_phase == PHASE_BASE) begin
                        idx       <= 5'd0;
                        {cnt_r, cnt_y, cnt_g} <= 0;
                        fsm_state <= ST_LIVE_PUB;
                    end else begin
                        fsm_state <= ST_IDLE;
                    end
                end

                ST_LIVE_PUB: begin
                    disp_valid[idx] <= live_valid[idx];
                    disp_cov[idx]   <= live_valid[idx] ? live_cov[idx] : 7'd0;
                    disp_state[idx] <= live_valid[idx] ? CS_NORMAL : CS_MISSING;
                    cnt_g           <= nx_live_g;
                    if (idx == 5'd17) begin
                        veg_red_cnt <= 5'd0;
                        veg_yel_cnt <= 5'd0;
                        veg_gry_cnt <= nx_live_g;
                        fsm_state   <= ST_IDLE;
                    end else begin
                        idx <= idx + 5'd1;
                    end
                end

                ST_SAMPLE_WR: begin
                    if (idx < 5'd17) begin
                        idx <= idx + 5'd1;
                    end else if (veg_sample_idx < 4'd9) begin
                        veg_sample_idx <= veg_sample_idx + 4'd1;
                        if (veg_phase == PHASE_BASE) begin
                            idx       <= 5'd0;
                            {cnt_r, cnt_y, cnt_g} <= 0;
                            fsm_state <= ST_LIVE_PUB;
                        end else begin
                            fsm_state <= ST_IDLE;
                        end
                    end else begin
                        veg_sample_idx <= 4'd0;
                        idx            <= 5'd0;
                        slot_idx       <= 4'd0;
                        v_cnt          <= 4'd0;
                        {cnt_r, cnt_y, cnt_g} <= 0;
                        fsm_state      <= ST_COMMIT_RD;
                    end
                end

                ST_COMMIT_RD: begin
                    if (slot_idx >= 4'd1) begin
                        sort_buf[slot_idx - 4'd1] <= mem_rdata[7] ? mem_rdata[6:0] : 7'd127;
                        if (mem_rdata[7]) v_cnt <= v_cnt + 4'd1;
                    end
                    if (slot_idx == 4'd10) begin
                        sort_step <= 4'd0;
                        fsm_state <= ST_COMMIT_SORT;
                    end else begin
                        slot_idx <= slot_idx + 4'd1;
                    end
                end

                ST_COMMIT_SORT: begin
                    if (sort_step < 4'd10) begin
                        if (!sort_step[0]) begin
                            sort_buf[0] <= cmp01_lo; sort_buf[1] <= cmp01_hi;
                            sort_buf[2] <= cmp23_lo; sort_buf[3] <= cmp23_hi;
                            sort_buf[4] <= cmp45_lo; sort_buf[5] <= cmp45_hi;
                            sort_buf[6] <= cmp67_lo; sort_buf[7] <= cmp67_hi;
                            sort_buf[8] <= cmp89_lo; sort_buf[9] <= cmp89_hi;
                        end else begin
                            sort_buf[1] <= cmp12_lo; sort_buf[2] <= cmp12_hi;
                            sort_buf[3] <= cmp34_lo; sort_buf[4] <= cmp34_hi;
                            sort_buf[5] <= cmp56_lo; sort_buf[6] <= cmp56_hi;
                            sort_buf[7] <= cmp78_lo; sort_buf[8] <= cmp78_hi;
                        end
                        sort_step <= sort_step + 4'd1;
                    end else begin
                        if (veg_phase == PHASE_BASE) begin
                            base_valid[idx]   <= period_valid;
                            base_cov[idx]     <= period_cov;
                            disp_valid[idx]   <= period_valid;
                            disp_cov[idx]     <= period_valid ? period_cov : 7'd0;
                            hist1_cov[idx]    <= period_cov;
                            hist2_cov[idx]    <= period_cov;
                            drop_streak[idx]  <= 2'd0;
                            low_streak[idx]   <= 2'd0;
                            rec_streak[idx]   <= 2'd0;
                            alert_state[idx]  <= CS_NORMAL;
                            curr_missing[idx] <= !period_valid;
                            disp_state[idx]   <= period_valid ? CS_NORMAL : CS_MISSING;
                        end else if (!base_valid[idx]) begin
                            disp_valid[idx]   <= 1'b0;
                            disp_cov[idx]     <= 7'd0;
                            curr_missing[idx] <= 1'b1;
                            alert_state[idx]  <= CS_NORMAL;
                            disp_state[idx]   <= CS_MISSING;
                        end else if (!period_valid) begin
                            // Missing sample: display "--", break streaks, preserve baseline & prior record
                            disp_valid[idx]   <= 1'b0;
                            disp_cov[idx]     <= 7'd0;
                            curr_missing[idx] <= 1'b1;
                            drop_streak[idx]  <= 2'd0;
                            low_streak[idx]   <= 2'd0;
                            rec_streak[idx]   <= 2'd0;
                            disp_state[idx]   <= CS_MISSING;
                        end else begin
                            disp_valid[idx]   <= 1'b1;
                            disp_cov[idx]     <= period_cov;
                            curr_missing[idx] <= 1'b0;
                            hist2_cov[idx]    <= hist1_cov[idx];
                            hist1_cov[idx]    <= period_cov;
                            drop_streak[idx]  <= nx_drop;
                            low_streak[idx]   <= nx_low;
                            rec_streak[idx]   <= nx_rec;
                            alert_state[idx]  <= nx_alert;
                            disp_state[idx]   <= nx_alert;
                        end

                        cnt_r <= nx_commit_r; cnt_y <= nx_commit_y; cnt_g <= nx_commit_g;
                        if (idx == 5'd17) begin
                            veg_red_cnt <= nx_commit_r;
                            veg_yel_cnt <= nx_commit_y;
                            veg_gry_cnt <= nx_commit_g;
                            if (veg_phase == PHASE_BASE) begin
                                veg_phase  <= PHASE_RUN;
                                veg_period <= 7'd0;
                                sec_ticks  <= 0;
                                sec_armed  <= 1'b0;
                            end else begin
                                veg_period <= (veg_period == 7'd99) ? 7'd99 : (veg_period + 7'd1);
                            end
                            fsm_state <= ST_IDLE;
                        end else begin
                            idx       <= idx + 5'd1;
                            slot_idx  <= 4'd0;
                            v_cnt     <= 4'd0;
                            fsm_state <= ST_COMMIT_RD;
                        end
                    end
                end

                default: fsm_state <= ST_IDLE;
            endcase
        end
    end

endmodule
