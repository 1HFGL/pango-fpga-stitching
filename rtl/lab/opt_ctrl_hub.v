//==============================================================================
// Module     : opt_ctrl_hub
// Description: Lab-only optical command dispatcher in clk_ctrl domain.
//              Receives 46-bit verified commands from opt_ctrl_rx via staggered-
//              toggle CDC, drives calib_param_reg / sccb_dual_master / board_hmi_ctrl,
//              and publishes consolidated vout_mbox_data across CDC #2 to clk_vout.
//==============================================================================
`timescale 1ns / 1ps

module opt_ctrl_hub #(
    parameter integer ONE_SEC_CYC = 50_000_000,
    parameter integer OPT_HDMI_RX = 0
) (
    input  wire         clk_ctrl,
    input  wire         rst_ctrl_n,

    // CDC #1 from opt_ctrl_rx (cam_l_pclk) or opt_hdmi_rx (hdmi_rx_pclk)
    input  wire [45:0]  rx_pkt,
    input  wire         rx_toggle,

    // HDMI_IN1 RX diagnostics (zero when OPT_HDMI_RX == 0)
    input  wire         hdmi_rx_eof_toggle,
    input  wire [11:0]  hdmi_rx_hact_width,
    input  wire         ms7200_connected,
    input  wire         ms7200_edid_done,
    input  wire         ms7200_rx_locked,
    input  wire [1:0]   ms7200_clk_sts,

    // Same-domain (clk_ctrl) status inputs
    input  wire         cam_init_done,
    input  wire         cam_sync_ok,
    input  wire         cam_drop_err_l,
    input  wire         cam_drop_err_r,
    input  wire [7:0]   cam_sync_line_err,
    input  wire [7:0]   out_fps_val,
    input  wire [7:0]   pair_fps_val,
    input  wire [7:0]   cam_fps_val,

    // Same-domain (clk_ctrl) SCCB handshake
    input  wire         sccb_busy,
    input  wire         sccb_done_pulse,
    input  wire         sccb_l_ok,
    input  wire         sccb_r_ok,
    input  wire [23:0]  sccb_last_word,

    output reg          opt_sccb_raw_req,
    output reg  [1:0]   opt_sccb_target,
    output reg  [23:0]  opt_sccb_word,
    output reg          opt_wb_req,
    output reg  [11:0]  opt_wb_r_gain,
    output reg  [10:0]  opt_wb_b_gain,

    // Same-domain (clk_ctrl) calib_param_reg command injection
    input  wire         calib_fifo_full,
    output reg          opt_calib_valid,
    output reg  [7:0]   opt_calib_addr,
    output reg  [27:0]  opt_calib_data,

    // Same-domain (clk_ctrl) board_hmi_ctrl pulse actions
    output reg          opt_clr_err_pulse,
    output reg          opt_hdmi_reinit_pulse,

    // CDC #2 to opt_vout_bridge (clk_vout): 297-bit held mailbox + staggered toggle
    output reg  [296:0] vout_mbox_data,
    output reg          vout_mbox_toggle
);

    localparam [1:0] ST_IDLE     = 2'd0;
    localparam [1:0] ST_OK       = 2'd1;
    localparam [1:0] ST_BAD_ARG  = 2'd2;
    localparam [1:0] ST_SCCB_ERR = 2'd3;

    // Periodic refresh (~0.25 s in hardware; scaled by ONE_SEC_CYC in sim)
    localparam integer REFRESH_TICKS = (ONE_SEC_CYC >= 4) ? (ONE_SEC_CYC >> 2) : 1;
    localparam [25:0]  REFRESH_LAST  = REFRESH_TICKS - 1;

    // CDC #1 synchronizer
    (* ASYNC_REG = "TRUE" *) reg [1:0] rx_tog_sync;
    reg        rx_tog_seen;
    reg [45:0] rx_pkt_lat;
    reg        pkt_ready;

    // HDMI_IN1 frame EOF & MS7200 status diagnostics (clk_ctrl domain)
    (* ASYNC_REG = "TRUE" *) reg [1:0] rx_eof_sync;
    reg        rx_eof_seen;
    reg [7:0]  hdmi_rx_frames;
    reg [11:0] rx_width_lat;
    reg [4:0]  ms7200_stat_prev;

    // Decoded fields of rx_pkt_lat
    wire [5:0]  cmd_seq  = rx_pkt_lat[45:40];
    wire [7:0]  cmd_addr = rx_pkt_lat[39:32];
    wire [31:0] cmd_data = rx_pkt_lat[31:0];

    wire is_calib_addr = (cmd_addr <= 8'h08) ||
                         ((cmd_addr >= 8'h10) && (cmd_addr <= 8'h18)) ||
                         (cmd_addr == 8'h20) || (cmd_addr == 8'h21) ||
                         (cmd_addr == 8'hFE) || (cmd_addr == 8'hFF);

    wire [1:0]  sccb_target_in = cmd_data[25:24];
    wire [11:0] wb_r_in        = cmd_data[23:12];
    wire [10:0] wb_b_in        = cmd_data[10:0];
    wire [11:0] col_gain_in    = cmd_data[15:4];
    wire        col_eye_in     = cmd_data[1];
    wire [1:0]  col_ch_in      = cmd_data[3:2];

    // Hub state registers
    reg [5:0]  last_seq;
    reg [1:0]  last_status;
    reg        sccb_in_flight;
    reg        sccb_is_wb;
    reg [1:0]  sccb_exp_target;
    reg [5:0]  pending_seq;
    reg [11:0] pending_wb_r;
    reg [10:0] pending_wb_b;
    reg [7:0]  telem_sel;
    reg [7:0]  rx_cnt;
    reg [31:0] ping_data;

    reg        opt_hmi_ovr_en;
    reg [1:0]  opt_hmi_view;
    reg [1:0]  opt_hmi_blend;
    reg        opt_hmi_color;
    reg        opt_hmi_dp;
    reg        hmi_osd_val;
    reg [2:0]  vout_act_code;
    reg        vout_act_tog;

    reg        wb_sync_tog;
    reg [11:0] wb_sync_r;
    reg [10:0] wb_sync_b;

    reg        veg_ovr_en;
    reg [7:0]  veg_exg_thr;
    reg [7:0]  veg_y_min;
    reg [7:0]  veg_y_max;

    reg [5:0]  color_ovr_mask;
    reg [11:0] color_ovr_gain [0:5];

    reg        sccb_err_lat;
    reg        sccb_l_ok_lat;
    reg        sccb_r_ok_lat;
    reg [23:0] sccb_last_word_lat;

    // CDC #2 staggered publish control (2 cycles pre-toggle settle + 8 cycles post-toggle holdoff = 160ns >> 77ns)
    reg        mbox_dirty;
    reg [3:0]  mbox_stagger;
    reg [25:0] refresh_cnt;

    wire rx_gate_ok = (OPT_HDMI_RX != 0) ? 1'b1 : cam_init_done;
    wire rx_new_pkt = rx_gate_ok && (rx_tog_sync[1] != rx_tog_seen);

    wire [4:0]  ms7200_stat_cur = {
        ms7200_connected, ms7200_edid_done, ms7200_rx_locked, ms7200_clk_sts
    };
    wire [31:0] hdmi_rx_diag = {
        ms7200_connected, ms7200_edid_done, ms7200_rx_locked, ms7200_clk_sts,
        3'd0, hdmi_rx_frames, 4'd0, rx_width_lat
    };

    wire [71:0] color_gain_flat = {
        color_ovr_gain[5], color_ovr_gain[4], color_ovr_gain[3],
        color_ovr_gain[2], color_ovr_gain[1], color_ovr_gain[0]
    };

    wire [34:0] ctrl_telem_pack = {
        cam_sync_ok, cam_drop_err_l, cam_drop_err_r,
        cam_sync_line_err, out_fps_val, pair_fps_val, cam_fps_val
    };

    wire [27:0] sccb_stat_pack = {
        sccb_err_lat, sccb_busy, sccb_l_ok_lat, sccb_r_ok_lat, sccb_last_word_lat
    };

    wire sccb_ack_pass =
        ((!sccb_exp_target[0]) || sccb_l_ok) &&
        ((!sccb_exp_target[1]) || sccb_r_ok);

    integer k;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            rx_tog_sync           <= 2'b00;
            rx_tog_seen           <= 1'b0;
            rx_pkt_lat            <= 46'd0;
            pkt_ready             <= 1'b0;
            rx_eof_sync           <= 2'b00;
            rx_eof_seen           <= 1'b0;
            hdmi_rx_frames        <= 8'd0;
            rx_width_lat          <= 12'd0;
            ms7200_stat_prev      <= 5'd0;
            opt_sccb_raw_req      <= 1'b0;
            opt_sccb_target       <= 2'b00;
            opt_sccb_word         <= 24'd0;
            opt_wb_req            <= 1'b0;
            opt_wb_r_gain         <= 12'h528;
            opt_wb_b_gain         <= 11'h485;
            opt_calib_valid       <= 1'b0;
            opt_calib_addr        <= 8'd0;
            opt_calib_data        <= 28'd0;
            opt_hmi_ovr_en        <= 1'b0;
            opt_hmi_view          <= 2'd0;
            opt_hmi_blend         <= 2'd2;
            opt_hmi_color         <= 1'b1;
            opt_hmi_dp            <= 1'b1;
            opt_clr_err_pulse     <= 1'b0;
            opt_hdmi_reinit_pulse <= 1'b0;
            last_seq              <= 6'd0;
            last_status           <= ST_IDLE;
            sccb_in_flight        <= 1'b0;
            sccb_is_wb            <= 1'b0;
            sccb_exp_target       <= 2'b11;
            pending_seq           <= 6'd0;
            pending_wb_r          <= 12'h528;
            pending_wb_b          <= 11'h485;
            telem_sel             <= 8'h00;
            rx_cnt                <= 8'd0;
            ping_data             <= 32'd0;
            hmi_osd_val           <= 1'b1;
            vout_act_code         <= 3'd0;
            vout_act_tog          <= 1'b0;
            wb_sync_tog           <= 1'b0;
            wb_sync_r             <= 12'h528;
            wb_sync_b             <= 11'h485;
            veg_ovr_en            <= 1'b0;
            veg_exg_thr           <= 8'd36;
            veg_y_min             <= 8'd28;
            veg_y_max             <= 8'd235;
            color_ovr_mask        <= 6'd0;
            for (k = 0; k < 6; k = k + 1)
                color_ovr_gain[k] <= 12'd512;
            sccb_err_lat          <= 1'b0;
            sccb_l_ok_lat         <= 1'b1;
            sccb_r_ok_lat         <= 1'b1;
            sccb_last_word_lat    <= 24'd0;
            mbox_dirty            <= 1'b1;
            mbox_stagger          <= 4'd0;
            refresh_cnt           <= 26'd0;
            vout_mbox_data        <= 297'd0;
            vout_mbox_toggle      <= 1'b0;
        end else begin
            // Clear single-cycle pulses
            opt_sccb_raw_req      <= 1'b0;
            opt_wb_req            <= 1'b0;
            opt_calib_valid       <= 1'b0;
            opt_clr_err_pulse     <= 1'b0;
            opt_hdmi_reinit_pulse <= 1'b0;

            // CDC #1 receive (in DVP mode track toggle while !cam_init_done so rst_caml_n
            // reset of u_opt_rx cannot inject a phantom zero-payload command)
            rx_tog_sync <= {rx_tog_sync[0], rx_toggle};
            if (!rx_gate_ok) begin
                rx_tog_seen <= rx_tog_sync[1];
            end else if (rx_tog_sync[1] != rx_tog_seen) begin
                rx_tog_seen <= rx_tog_sync[1];
                rx_pkt_lat  <= rx_pkt;
                pkt_ready   <= 1'b1;
            end

            // HDMI_IN1 frame EOF toggle & MS7200 link status tracking
            rx_eof_sync <= {rx_eof_sync[0], hdmi_rx_eof_toggle};
            if (rx_eof_sync[1] != rx_eof_seen) begin
                rx_eof_seen    <= rx_eof_sync[1];
                hdmi_rx_frames <= hdmi_rx_frames + 8'd1;
                rx_width_lat   <= hdmi_rx_hact_width;
                if ((hdmi_rx_frames == 8'd0) || (rx_width_lat != hdmi_rx_hact_width))
                    mbox_dirty <= 1'b1;
            end
            if (ms7200_stat_cur != ms7200_stat_prev) begin
                ms7200_stat_prev <= ms7200_stat_cur;
                mbox_dirty       <= 1'b1;
            end

            // Periodic telemetry refresh for clk_ctrl counters (FPS/sync)
            if (refresh_cnt == REFRESH_LAST) begin
                refresh_cnt <= 26'd0;
                mbox_dirty  <= 1'b1;
            end else begin
                refresh_cnt <= refresh_cnt + 26'd1;
            end

            // Deferred atomic completion for in-flight SCCB transaction
            if (sccb_in_flight && sccb_done_pulse) begin
                sccb_in_flight     <= 1'b0;
                last_seq           <= pending_seq;
                sccb_l_ok_lat      <= sccb_l_ok;
                sccb_r_ok_lat      <= sccb_r_ok;
                sccb_last_word_lat <= sccb_last_word;
                if (sccb_ack_pass) begin
                    last_status  <= ST_OK;
                    sccb_err_lat <= 1'b0;
                    if (sccb_is_wb) begin
                        wb_sync_r   <= pending_wb_r;
                        wb_sync_b   <= pending_wb_b;
                        wb_sync_tog <= !wb_sync_tog;
                    end
                end else begin
                    last_status  <= ST_SCCB_ERR;
                    sccb_err_lat <= 1'b1;
                end
                mbox_dirty <= 1'b1;
            end else if (sccb_in_flight && !cam_init_done) begin
                // Abort in-flight SCCB if camera reset drops cam_init_done mid-transaction
                sccb_in_flight <= 1'b0;
                last_seq       <= pending_seq;
                last_status    <= ST_SCCB_ERR;
                sccb_err_lat   <= 1'b1;
                mbox_dirty     <= 1'b1;
            end

            // Dispatch newly arrived command (strict single in-flight SCCB serialization;
            // retain pkt_ready while sccb_in_flight so back-to-back commands are not dropped)
            if (pkt_ready && !sccb_in_flight) begin
                if (!rx_new_pkt)
                    pkt_ready <= 1'b0;
                rx_cnt     <= rx_cnt + 8'd1;
                mbox_dirty <= 1'b1;

                if (is_calib_addr) begin
                    if (calib_fifo_full) begin
                        last_seq    <= cmd_seq;
                        last_status <= ST_BAD_ARG;
                    end else begin
                        opt_calib_valid <= 1'b1;
                        opt_calib_addr  <= cmd_addr;
                        opt_calib_data  <= cmd_data[27:0];
                        last_seq        <= cmd_seq;
                        last_status     <= ST_OK;
                    end
                end else begin
                    case (cmd_addr)
                        8'h0F: begin
                            // NOP_PING: echo 32-bit cookie via telem slot 0xFF
                            ping_data   <= cmd_data;
                            telem_sel   <= 8'hFF;
                            last_seq    <= cmd_seq;
                            last_status <= ST_OK;
                        end

                        8'h30: begin
                            // HMI_OVERRIDE
                            opt_hmi_ovr_en <= cmd_data[0];
                            if (cmd_data[0]) begin
                                opt_hmi_view  <= cmd_data[2:1];
                                opt_hmi_blend <= cmd_data[4:3];
                                opt_hmi_color <= cmd_data[5];
                                opt_hmi_dp    <= cmd_data[6];
                                hmi_osd_val   <= cmd_data[7];
                            end
                            last_seq    <= cmd_seq;
                            last_status <= ST_OK;
                        end

                        8'h31: begin
                            // HMI_ACTION
                            case (cmd_data[7:0])
                                8'h01: begin
                                    opt_clr_err_pulse <= 1'b1;
                                    sccb_err_lat      <= 1'b0;
                                    last_seq          <= cmd_seq;
                                    last_status       <= ST_OK;
                                end
                                8'h02: begin
                                    opt_hdmi_reinit_pulse <= 1'b1;
                                    last_seq              <= cmd_seq;
                                    last_status           <= ST_OK;
                                end
                                8'h03: begin
                                    vout_act_code <= 3'd1; // auto_start
                                    vout_act_tog  <= !vout_act_tog;
                                    last_seq      <= cmd_seq;
                                    last_status   <= ST_OK;
                                end
                                8'h04: begin
                                    vout_act_code <= 3'd2; // auto_cancel
                                    vout_act_tog  <= !vout_act_tog;
                                    last_seq      <= cmd_seq;
                                    last_status   <= ST_OK;
                                end
                                8'h05: begin
                                    vout_act_code <= 3'd3; // preset_toggle
                                    vout_act_tog  <= !vout_act_tog;
                                    last_seq      <= cmd_seq;
                                    last_status   <= ST_OK;
                                end
                                8'h06: begin
                                    vout_act_code <= 3'd4; // veg_base_confirm
                                    vout_act_tog  <= !vout_act_tog;
                                    last_seq      <= cmd_seq;
                                    last_status   <= ST_OK;
                                end
                                8'h07: begin
                                    // Release all overrides back to hardware defaults
                                    opt_hmi_ovr_en <= 1'b0;
                                    veg_ovr_en     <= 1'b0;
                                    veg_exg_thr    <= 8'd36;
                                    veg_y_min      <= 8'd28;
                                    veg_y_max      <= 8'd235;
                                    color_ovr_mask <= 6'd0;
                                    last_seq       <= cmd_seq;
                                    last_status    <= ST_OK;
                                end
                                default: begin
                                    last_seq    <= cmd_seq;
                                    last_status <= ST_BAD_ARG;
                                end
                            endcase
                        end

                        8'h40: begin
                            // SCCB_RAW_WR (deferred completion commit)
                            if (sccb_target_in == 2'b00) begin
                                last_seq    <= cmd_seq;
                                last_status <= ST_BAD_ARG;
                            end else if (!cam_init_done) begin
                                last_seq     <= cmd_seq;
                                last_status  <= ST_SCCB_ERR;
                                sccb_err_lat <= 1'b1;
                            end else begin
                                opt_sccb_raw_req <= 1'b1;
                                opt_sccb_target  <= sccb_target_in;
                                opt_sccb_word    <= cmd_data[23:0];
                                sccb_in_flight   <= 1'b1;
                                sccb_is_wb       <= 1'b0;
                                sccb_exp_target  <= sccb_target_in;
                                pending_seq      <= cmd_seq;
                            end
                        end

                        8'h41: begin
                            // WB_MANUAL_SET (deferred completion + color_equalizer sync)
                            if ((wb_r_in < 12'h100) || (wb_b_in < 11'h100)) begin
                                last_seq    <= cmd_seq;
                                last_status <= ST_BAD_ARG;
                            end else if (!cam_init_done) begin
                                last_seq     <= cmd_seq;
                                last_status  <= ST_SCCB_ERR;
                                sccb_err_lat <= 1'b1;
                            end else begin
                                opt_wb_req      <= 1'b1;
                                opt_wb_r_gain   <= wb_r_in;
                                opt_wb_b_gain   <= wb_b_in;
                                sccb_in_flight  <= 1'b1;
                                sccb_is_wb      <= 1'b1;
                                sccb_exp_target <= 2'b11;
                                pending_seq     <= cmd_seq;
                                pending_wb_r    <= wb_r_in;
                                pending_wb_b    <= wb_b_in;
                            end
                        end

                        8'h50: begin
                            // VEG_THRESH_CFG
                            if (!cmd_data[0]) begin
                                veg_ovr_en  <= 1'b0;
                                last_seq    <= cmd_seq;
                                last_status <= ST_OK;
                            end else if (cmd_data[23:16] >= cmd_data[31:24]) begin
                                last_seq    <= cmd_seq;
                                last_status <= ST_BAD_ARG;
                            end else begin
                                veg_ovr_en  <= 1'b1;
                                veg_exg_thr <= cmd_data[15:8];
                                veg_y_min   <= cmd_data[23:16];
                                veg_y_max   <= cmd_data[31:24];
                                last_seq    <= cmd_seq;
                                last_status <= ST_OK;
                            end
                        end

                        8'h51: begin
                            // COLOR_GAIN_OVR (per-channel 6-bit mask; data==0 clears all 6,
                            // data[0]==0 with data[31:1]!=0 (e.g. data[16]=1) clears target eye/ch)
                            if (!cmd_data[0]) begin
                                if (cmd_data[31:1] == 31'd0) begin
                                    color_ovr_mask <= 6'd0;
                                end else if (col_ch_in == 2'd3) begin
                                    if (!col_eye_in)
                                        color_ovr_mask[2:0] <= 3'b000;
                                    else
                                        color_ovr_mask[5:3] <= 3'b000;
                                end else begin
                                    case ({col_eye_in, col_ch_in})
                                        3'd0: color_ovr_mask[0] <= 1'b0;
                                        3'd1: color_ovr_mask[1] <= 1'b0;
                                        3'd2: color_ovr_mask[2] <= 1'b0;
                                        3'd4: color_ovr_mask[3] <= 1'b0;
                                        3'd5: color_ovr_mask[4] <= 1'b0;
                                        default: color_ovr_mask[5] <= 1'b0;
                                    endcase
                                end
                                last_seq    <= cmd_seq;
                                last_status <= ST_OK;
                            end else if ((col_gain_in < 12'd128) || (col_gain_in > 12'd2048)) begin
                                last_seq    <= cmd_seq;
                                last_status <= ST_BAD_ARG;
                            end else begin
                                if (col_ch_in == 2'd3) begin
                                    if (!col_eye_in) begin
                                        color_ovr_mask[2:0] <= 3'b111;
                                        color_ovr_gain[0]   <= col_gain_in;
                                        color_ovr_gain[1]   <= col_gain_in;
                                        color_ovr_gain[2]   <= col_gain_in;
                                    end else begin
                                        color_ovr_mask[5:3] <= 3'b111;
                                        color_ovr_gain[3]   <= col_gain_in;
                                        color_ovr_gain[4]   <= col_gain_in;
                                        color_ovr_gain[5]   <= col_gain_in;
                                    end
                                end else begin
                                    case ({col_eye_in, col_ch_in})
                                        3'd0: begin color_ovr_mask[0] <= 1'b1; color_ovr_gain[0] <= col_gain_in; end
                                        3'd1: begin color_ovr_mask[1] <= 1'b1; color_ovr_gain[1] <= col_gain_in; end
                                        3'd2: begin color_ovr_mask[2] <= 1'b1; color_ovr_gain[2] <= col_gain_in; end
                                        3'd4: begin color_ovr_mask[3] <= 1'b1; color_ovr_gain[3] <= col_gain_in; end
                                        3'd5: begin color_ovr_mask[4] <= 1'b1; color_ovr_gain[4] <= col_gain_in; end
                                        default: begin color_ovr_mask[5] <= 1'b1; color_ovr_gain[5] <= col_gain_in; end
                                    endcase
                                end
                                last_seq    <= cmd_seq;
                                last_status <= ST_OK;
                            end
                        end

                        8'h60: begin
                            // TELEM_SELECT
                            telem_sel   <= cmd_data[7:0];
                            last_seq    <= cmd_seq;
                            last_status <= ST_OK;
                        end

                        default: begin
                            last_seq    <= cmd_seq;
                            last_status <= ST_BAD_ARG;
                        end
                    endcase
                end
            end

            // CDC #2 staggered mailbox publisher (defer if a command/SCCB event updates state this cycle;
            // hold vout_mbox_data stable for 2 cycles before toggle and 8 cycles = 160ns after toggle)
            if (mbox_stagger == 4'd0) begin
                if (mbox_dirty && !(pkt_ready && !sccb_in_flight) &&
                    !(rx_eof_sync[1] != rx_eof_seen) &&
                    !(sccb_in_flight && (sccb_done_pulse || !cam_init_done))) begin
                    vout_mbox_data <= {
                        hdmi_rx_diag,      // [296:265] 32b
                        opt_hmi_dp,        // [264]      1b
                        opt_hmi_color,     // [263]      1b
                        opt_hmi_blend,     // [262:261]  2b
                        opt_hmi_view,      // [260:259]  2b
                        ctrl_telem_pack,   // [258:224] 35b
                        sccb_stat_pack,    // [223:196] 28b
                        color_gain_flat,   // [195:124] 72b
                        color_ovr_mask,    // [123:118]  6b
                        veg_y_max,         // [117:110]  8b
                        veg_y_min,         // [109:102]  8b
                        veg_exg_thr,       // [101:94]   8b
                        veg_ovr_en,        // [93]       1b
                        wb_sync_b,         // [92:82]   11b
                        wb_sync_r,         // [81:70]   12b
                        wb_sync_tog,       // [69]       1b
                        vout_act_tog,      // [68]       1b
                        vout_act_code,     // [67:65]    3b
                        hmi_osd_val,       // [64]       1b
                        opt_hmi_ovr_en,    // [63]       1b
                        ping_data,         // [62:31]   32b
                        rx_cnt,            // [30:23]    8b
                        telem_sel,         // [22:15]    8b
                        pending_seq,       // [14:9]     6b
                        sccb_in_flight,    // [8]        1b
                        last_status,       // [7:6]      2b
                        last_seq           // [5:0]      6b
                    };
                    mbox_dirty   <= 1'b0;
                    mbox_stagger <= 4'd1;
                end
            end else if (mbox_stagger == 4'd1) begin
                mbox_stagger <= 4'd2;
            end else if (mbox_stagger == 4'd2) begin
                vout_mbox_toggle <= !vout_mbox_toggle;
                mbox_stagger     <= 4'd3;
            end else if (mbox_stagger == 4'd10) begin
                mbox_stagger <= 4'd0;
            end else begin
                mbox_stagger <= mbox_stagger + 4'd1;
            end
        end
    end

endmodule
