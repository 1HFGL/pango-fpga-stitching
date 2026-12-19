//==============================================================================
// Module     : opt_vout_bridge
// Description: Lab-only clk_vout bridge receiving CDC #2 mailbox from opt_ctrl_hub,
//              emitting clk_vout control pulses/overrides, multiplexing live
//              telemetry slots, and assembling the 64-bit CRC-8 HDMI status strip.
//==============================================================================
`timescale 1ns / 1ps

module opt_vout_bridge (
    input  wire         clk_vout,
    input  wire         rst_vout_n,
    input  wire         blend_vsync,

    // CDC #2 from opt_ctrl_hub (clk_ctrl)
    input  wire [296:0] vout_mbox_data,
    input  wire         vout_mbox_toggle,

    // Live clk_vout telemetry inputs
    input  wire [1:0]   auto_status,
    input  wire [1:0]   view_mode,
    input  wire [1:0]   blend_mode,
    input  wire         en_color,
    input  wire         en_dp,
    input  wire         en_osd,
    input  wire [7:0]   stat_luma_diff,
    input  wire signed [12:0] auto_dx,
    input  wire signed [10:0] auto_dy,
    input  wire signed [15:0] auto_tilt,
    input  wire signed [15:0] auto_shear,
    input  wire [11:0]  wb_r_gain,
    input  wire [10:0]  wb_b_gain,
    input  wire [1:0]   veg_phase,
    input  wire         veg_paused,
    input  wire [6:0]   veg_period,
    input  wire [4:0]   veg_red_cnt,
    input  wire [4:0]   veg_yel_cnt,
    input  wire [4:0]   veg_gry_cnt,
    input  wire [27:0]  h_l_00, h_l_01, h_l_02,
    input  wire [27:0]  h_l_10, h_l_11, h_l_12,
    input  wire [27:0]  h_l_20, h_l_21, h_l_22,
    input  wire [27:0]  h_r_00, h_r_01, h_r_02,
    input  wire [27:0]  h_r_10, h_r_11, h_r_12,
    input  wire [27:0]  h_r_20, h_r_21, h_r_22,
    input  wire [10:0]  ov_x_start,
    input  wire [10:0]  ov_x_end,

    // clk_vout outputs to board_hmi_ctrl / color_equalizer / veg_monitor
    output reg          opt_auto_start,
    output reg          opt_auto_cancel,
    output reg          opt_preset_toggle,
    output reg          opt_veg_base_confirm,
    output wire         opt_hmi_ovr_en,
    output wire [1:0]   opt_hmi_view,
    output wire [1:0]   opt_hmi_blend,
    output wire         opt_hmi_color,
    output wire         opt_hmi_dp,
    output wire         opt_hmi_osd_val,

    output reg          opt_wb_sync_pulse,
    output wire [11:0]  opt_wb_r_val,
    output wire [10:0]  opt_wb_b_val,

    output wire [5:0]   opt_color_ovr_mask,
    output wire [71:0]  opt_color_ovr_gain,

    output wire         opt_veg_ovr_en,
    output wire [7:0]   opt_veg_exg_thr,
    output wire [7:0]   opt_veg_y_min,
    output wire [7:0]   opt_veg_y_max,

    // To osd_overlay (atomic per-frame telemetry + human-readable status)
    output reg  [5:0]   opt_osd_seq,
    output reg  [1:0]   opt_osd_state,
    output reg  [63:0]  opt_telem_frame
);

    // CDC #2 receiver
    (* ASYNC_REG = "TRUE" *) reg [1:0] mbox_tog_sync;
    reg         mbox_tog_seen;
    reg [296:0] mbox_lat;
    reg         prev_act_tog;
    reg         prev_wb_tog;

    // Unpack latched mailbox
    wire [5:0]  m_last_seq      = mbox_lat[5:0];
    wire [1:0]  m_last_status   = mbox_lat[7:6];
    wire        m_sccb_flight   = mbox_lat[8];
    wire [5:0]  m_pending_seq   = mbox_lat[14:9];
    wire [7:0]  m_telem_sel     = mbox_lat[22:15];
    wire [7:0]  m_rx_cnt        = mbox_lat[30:23];
    wire [31:0] m_ping_data     = mbox_lat[62:31];
    wire        m_hmi_ovr_en    = mbox_lat[63];
    wire        m_hmi_osd_val   = mbox_lat[64];
    wire [2:0]  m_vout_act_code = mbox_lat[67:65];
    wire        m_vout_act_tog  = mbox_lat[68];
    wire        m_wb_sync_tog   = mbox_lat[69];
    wire [11:0] m_wb_sync_r     = mbox_lat[81:70];
    wire [10:0] m_wb_sync_b     = mbox_lat[92:82];
    wire        m_veg_ovr_en    = mbox_lat[93];
    wire [7:0]  m_veg_exg_thr   = mbox_lat[101:94];
    wire [7:0]  m_veg_y_min     = mbox_lat[109:102];
    wire [7:0]  m_veg_y_max     = mbox_lat[117:110];
    wire [5:0]  m_col_mask      = mbox_lat[123:118];
    wire [71:0] m_col_gain      = mbox_lat[195:124];
    wire [27:0] m_sccb_stat     = mbox_lat[223:196];
    wire [34:0] m_ctrl_telem    = mbox_lat[258:224];
    wire [1:0]  m_hmi_view      = mbox_lat[260:259];
    wire [1:0]  m_hmi_blend     = mbox_lat[262:261];
    wire        m_hmi_color     = mbox_lat[263];
    wire        m_hmi_dp        = mbox_lat[264];
    wire [31:0] m_hdmi_rx_diag  = mbox_lat[296:265];
    wire        m_ms7200_edid   = m_hdmi_rx_diag[30];
    wire        m_ms7200_locked = m_hdmi_rx_diag[29];

    wire        m_sccb_err      = m_sccb_stat[27];
    wire        m_sccb_busy     = m_sccb_stat[26];
    wire        m_sccb_l_ok     = m_sccb_stat[25];
    wire        m_sccb_r_ok     = m_sccb_stat[24];
    wire [23:0] m_sccb_word     = m_sccb_stat[23:0];

    wire        m_cam_sync_ok   = m_ctrl_telem[34];
    wire        m_drop_l        = m_ctrl_telem[33];
    wire        m_drop_r        = m_ctrl_telem[32];
    wire [7:0]  m_sync_lines    = m_ctrl_telem[31:24];
    wire [7:0]  m_out_fps       = m_ctrl_telem[23:16];
    wire [7:0]  m_pair_fps      = m_ctrl_telem[15:8];
    wire [7:0]  m_cam_fps       = m_ctrl_telem[7:0];

    assign opt_hmi_ovr_en     = m_hmi_ovr_en;
    assign opt_hmi_view       = m_hmi_view;
    assign opt_hmi_blend      = m_hmi_blend;
    assign opt_hmi_color      = m_hmi_color;
    assign opt_hmi_dp         = m_hmi_dp;
    assign opt_hmi_osd_val    = m_hmi_osd_val;
    assign opt_wb_r_val       = m_wb_sync_r;
    assign opt_wb_b_val       = m_wb_sync_b;
    assign opt_color_ovr_mask = m_col_mask;
    assign opt_color_ovr_gain = m_col_gain;
    assign opt_veg_ovr_en     = m_veg_ovr_en;
    assign opt_veg_exg_thr    = m_veg_exg_thr;
    assign opt_veg_y_min      = m_veg_y_min;
    assign opt_veg_y_max      = m_veg_y_max;

    // Telemetry slot multiplexer
    reg [31:0] telem_mux;
    always @* begin
        case (m_telem_sel)
            8'h00: telem_mux = {
                auto_status, view_mode, blend_mode, en_color, en_dp, en_osd,
                m_hmi_ovr_en, m_cam_sync_ok, m_drop_l, m_drop_r, m_sccb_err,
                m_ms7200_edid, m_ms7200_locked, stat_luma_diff, m_sync_lines
            };
            8'h01: telem_mux = {3'b000, auto_dx, 5'b00000, auto_dy};
            8'h02: telem_mux = {auto_tilt, auto_shear};
            8'h03: telem_mux = {4'b0000, wb_r_gain, 5'b00000, wb_b_gain};
            8'h04: telem_mux = {veg_phase, veg_paused, veg_period, veg_red_cnt, veg_yel_cnt, veg_gry_cnt, 7'd0};
            8'h05: telem_mux = {m_out_fps, m_pair_fps, m_cam_fps, m_rx_cnt};
            8'h10: telem_mux = {4'b0000, h_l_00};
            8'h11: telem_mux = {4'b0000, h_l_01};
            8'h12: telem_mux = {4'b0000, h_l_02};
            8'h13: telem_mux = {4'b0000, h_l_10};
            8'h14: telem_mux = {4'b0000, h_l_11};
            8'h15: telem_mux = {4'b0000, h_l_12};
            8'h16: telem_mux = {4'b0000, h_l_20};
            8'h17: telem_mux = {4'b0000, h_l_21};
            8'h18: telem_mux = {4'b0000, h_l_22};
            8'h19: telem_mux = {4'b0000, h_r_00};
            8'h1A: telem_mux = {4'b0000, h_r_01};
            8'h1B: telem_mux = {4'b0000, h_r_02};
            8'h1C: telem_mux = {4'b0000, h_r_10};
            8'h1D: telem_mux = {4'b0000, h_r_11};
            8'h1E: telem_mux = {4'b0000, h_r_12};
            8'h1F: telem_mux = {4'b0000, h_r_20};
            8'h20: telem_mux = {4'b0000, h_r_21};
            8'h21: telem_mux = {4'b0000, h_r_22};
            8'h22: telem_mux = {5'b00000, ov_x_end, 5'b00000, ov_x_start};
            8'h30: telem_mux = {m_sccb_busy, m_sccb_l_ok, m_sccb_r_ok, 5'b00000, m_sccb_word};
            8'h31: telem_mux = m_hdmi_rx_diag;
            8'hFF: telem_mux = m_ping_data;
            default: telem_mux = 32'd0;
        endcase
    end

    // Serial CRC-8 (poly 0x07, init 0x00, MSB-first over 56 bits) at blend_vsync rise
    reg        vs_d;
    reg        crc_busy;
    reg [5:0]  crc_cnt;
    reg [7:0]  crc_reg;
    reg [55:0] payload56;
    reg [55:0] crc_shift;

    wire       vs_rise  = blend_vsync && !vs_d;
    wire [7:0] crc_next = (crc_reg[7] ^ crc_shift[55]) ?
                          ({crc_reg[6:0], 1'b0} ^ 8'h07) :
                          {crc_reg[6:0], 1'b0};

    // Human-readable OSD state mapping: 00=IDLE(--), 01=OK, 10=ER, 11=BS
    wire [1:0] cur_osd_state = m_sccb_flight ? 2'd3 :
                               (m_last_status == 2'd0) ? 2'd0 :
                               (m_last_status == 2'd1) ? 2'd1 : 2'd2;
    wire [5:0] cur_osd_seq   = m_sccb_flight ? m_pending_seq : m_last_seq;

    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            mbox_tog_sync        <= 2'b00;
            mbox_tog_seen        <= 1'b0;
            mbox_lat             <= 297'd0;
            prev_act_tog         <= 1'b0;
            prev_wb_tog          <= 1'b0;
            opt_auto_start       <= 1'b0;
            opt_auto_cancel      <= 1'b0;
            opt_preset_toggle    <= 1'b0;
            opt_veg_base_confirm <= 1'b0;
            opt_wb_sync_pulse    <= 1'b0;
            vs_d                 <= 1'b0;
            crc_busy             <= 1'b0;
            crc_cnt              <= 6'd0;
            crc_reg              <= 8'd0;
            payload56            <= 56'd0;
            crc_shift            <= 56'd0;
            opt_osd_seq          <= 6'd0;
            opt_osd_state        <= 2'd0;
            opt_telem_frame      <= 64'hA500_0000_0000_0000;
        end else begin
            // Clear 1-cycle pulses
            opt_auto_start       <= 1'b0;
            opt_auto_cancel      <= 1'b0;
            opt_veg_base_confirm <= 1'b0;
            opt_wb_sync_pulse    <= 1'b0;

            // CDC #2 receive
            mbox_tog_sync <= {mbox_tog_sync[0], vout_mbox_toggle};
            if (mbox_tog_sync[1] != mbox_tog_seen) begin
                mbox_tog_seen <= mbox_tog_sync[1];
                mbox_lat      <= vout_mbox_data;
            end

            // Detect action & WB sync toggles after mbox_lat settles
            if (m_vout_act_tog != prev_act_tog) begin
                prev_act_tog <= m_vout_act_tog;
                case (m_vout_act_code)
                    3'd1: opt_auto_start       <= 1'b1;
                    3'd2: opt_auto_cancel      <= 1'b1;
                    3'd3: opt_preset_toggle    <= !opt_preset_toggle;
                    3'd4: opt_veg_base_confirm <= 1'b1;
                    default: ;
                endcase
            end

            if (m_wb_sync_tog != prev_wb_tog) begin
                prev_wb_tog       <= m_wb_sync_tog;
                opt_wb_sync_pulse <= 1'b1;
            end

            // Frame-atomic HDMI telemetry strip + OSD text latch at blend_vsync rise
            vs_d <= blend_vsync;
            if (vs_rise) begin
                opt_osd_seq   <= cur_osd_seq;
                opt_osd_state <= cur_osd_state;
                payload56     <= {8'hA5, m_last_seq, m_last_status, m_telem_sel, telem_mux};
                crc_shift     <= {8'hA5, m_last_seq, m_last_status, m_telem_sel, telem_mux};
                crc_reg       <= 8'd0;
                crc_cnt       <= 6'd56;
                crc_busy      <= 1'b1;
            end else if (crc_busy) begin
                crc_reg   <= crc_next;
                crc_shift <= {crc_shift[54:0], 1'b0};
                if (crc_cnt == 6'd1) begin
                    crc_busy        <= 1'b0;
                    opt_telem_frame <= {payload56, crc_next};
                end else begin
                    crc_cnt <= crc_cnt - 6'd1;
                end
            end
        end
    end

endmodule
