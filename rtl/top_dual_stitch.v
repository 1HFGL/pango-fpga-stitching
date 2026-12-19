//==============================================================================
// Module     : top_dual_stitch
// Project    : 2026 SCUT Pango Cup - Dual-Camera Real-Time Stitching (Pure FPGA)
// Target     : Pango Logos PGL50H-6FBG484 (MES50HP / 盘古50) - Route A (VGA@60fps)
// Display    : CLB7INH 7寸 1024x600@60.1Hz HDMI屏 + 板载千兆网 UDP 图像上传
// Core video and capture interconnect. mes50hp_board_top owns physical DDR3 and HDMI I2C.
// Description: 纯结构化顶层模块，完整例化成员 A / B / C 全部 17 类子模块并固定
//              保留五条冻结像素流接口。
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module top_dual_stitch #(
    parameter [9:0]   CAM_W       = `DEF_CAM_W,
    parameter [9:0]   CAM_H       = `DEF_CAM_H,
    parameter [10:0]  PANO_W      = `DEF_PANO_W,
    parameter [9:0]   PANO_H      = `DEF_PANO_H,
    parameter [3:0]   SKIP_FRAMES = 4'd8,
    parameter integer ONE_SEC_CYC = 50_000_000,
    parameter integer FLAT_PRESET = 0,
    parameter [0:0]   OSD_DEFAULT = 1'b0,
    parameter integer VOUT_SEC_CYC = 49_200_000,
    parameter integer OPT_CTRL_EN  = 0,
    parameter integer OPT_HDMI_RX  = 0
) (
    // 板载系统时钟、复位与串口
    input  wire        clk_50m,
    input  wire        sys_rst_n,
    input  wire        uart_rx,
    output wire        uart_tx,

    // 板载人机交互外设 (按键、拨码、LED、数码管)
    input  wire [3:0]  key_n,
    input  wire [3:0]  sw,
    output wire [7:0]  led,
    output wire [5:0]  seg_sel,
    output wire [7:0]  seg_data,

    // 双目 OV5640 共用硬件复位与电源控制
    output wire        cam_rst_n,
    output wire        cam_pwdn,

    // 左目 OV5640 DVP & SCCB 接口
    output wire        cam_l_xclk,
    input  wire        cam_l_pclk,
    input  wire        cam_l_vsync,
    input  wire        cam_l_href,
    input  wire [7:0]  cam_l_data,
    output wire        cam_l_scl,
    inout  wire        cam_l_sda,

    // 右目 OV5640 DVP & SCCB 接口
    output wire        cam_r_xclk,
    input  wire        cam_r_pclk,
    input  wire        cam_r_vsync,
    input  wire        cam_r_href,
    input  wire [7:0]  cam_r_data,
    output wire        cam_r_scl,
    inout  wire        cam_r_sda,

    // 板载 HDMI TX 输出接口 (MS7210 / Sil9134 RGB24 -> CLB7INH 1024x600)
    output wire        hdmi_pclk,
    output wire        hdmi_vsync,
    output wire        hdmi_hsync,
    output wire        hdmi_de,
    output wire [23:0] hdmi_rgb,

    // 板载千兆以太网 RGMII 发送接口 (UDP 图像上传至上位机)
    output wire        eth_rst_n,
    output wire        eth_txc,
    output wire        eth_tx_ctl,
    output wire [3:0]  eth_txd,
    input wire hdmi_configured,
    output wire hdmi_reinit_pulse,
    input wire phy_pll_reset,phy_ioclk_gate,
    output wire shared_ioclk,shared_locked,
    input wire clk_ddr_ui_in,ddr_calibrated,
    output wire clk_ctrl_out,rst_ctrl_out,
    output wire [27:0] ui_awaddr,
    output wire [3:0] ui_awlen,
    output wire ui_awvalid,
    input wire ui_awready,
    output wire [255:0] ui_wdata,
    output wire [31:0] ui_wstrb,
    input wire ui_wready,
    input wire ui_wlast,
    output wire [27:0] ui_araddr,
    output wire [3:0] ui_arlen,
    output wire ui_arvalid,
    input wire ui_arready,
    input wire [255:0] ui_rdata,
    input wire ui_rvalid,
    input wire ui_rlast,
    input wire        opt_hdmi_pclk,
    input wire        opt_hdmi_de,
    input wire [7:0]  opt_hdmi_g,
    input wire        opt_ms7200_connected,
    input wire        opt_ms7200_edid_done,
    input wire        opt_ms7200_rx_locked,
    input wire [1:0]  opt_ms7200_clk_sts
);

    assign uart_tx = 1'b1;

    //--------------------------------------------------------------------------
    // 1. 全局时钟、复位与同步状态总线
    //--------------------------------------------------------------------------
    wire        clk_ctrl;
    wire        clk_vout,clk_eth_tx,clk_eth_tx90;
    wire        clk_ddr_ui;
    wire        pll_locked;
    wire        rst_ctrl_n;
    assign clk_ctrl_out=clk_ctrl;
    assign rst_ctrl_out=rst_ctrl_n;
    wire        rst_vout_n;
    wire        rst_ddr_n;
    wire        rst_caml_n;
    wire        rst_camr_n;
    wire        ddr_init_done;
    wire        cam_init_done;

    wire        cam_sync_ok;
    wire [7:0]  cam_sync_line_err;
    wire [7:0]  cam_fps_val;
    wire [7:0]  pair_fps_val,out_fps_val;
    wire        pair_commit,disp_new_frame,disp_fresh_toggle;
    wire        cam_drop_err_l;
    wire        cam_drop_err_r;
    wire        clr_err_pulse_ctrl;

    //--------------------------------------------------------------------------
    // 2. 成员 A: 采集通道与 DDR3 三缓冲 <-> 成员 B 行预取总线
    //--------------------------------------------------------------------------
    wire        frame_vsync_l,frame_vsync_r;
    wire        rx_l_pix_valid;
    wire [15:0] rx_l_pix_rgb565;
    wire [9:0]  rx_l_pix_col;
    wire [9:0]  rx_l_pix_row;
    wire        rx_l_frame_sof;
    wire        rx_l_frame_eof;
    wire        rx_l_drop_err;

    wire        rx_r_pix_valid;
    wire [15:0] rx_r_pix_rgb565;
    wire [9:0]  rx_r_pix_col;
    wire [9:0]  rx_r_pix_row;
    wire        rx_r_frame_sof;
    wire        rx_r_frame_eof;
    wire        rx_r_drop_err;

    // 冻结边界 1: 顺序行预取总线 (clk_vout 域)
    wire        pf_l_req;
    wire [9:0]  pf_l_row_idx;
    wire        pf_l_ack;
    wire        pf_l_pix_valid;
    wire [15:0] pf_l_pix_rgb565;
    wire [9:0]  pf_l_pix_col;
    wire [9:0]  pf_l_pix_row;
    wire        pf_l_row_done;

    wire        pf_r_req;
    wire [9:0]  pf_r_row_idx;
    wire        pf_r_ack;
    wire        pf_r_pix_valid;
    wire [15:0] pf_r_pix_rgb565;
    wire [9:0]  pf_r_pix_col;
    wire [9:0]  pf_r_pix_row;
    wire        pf_r_row_done;

    //--------------------------------------------------------------------------
    // 3. 成员 C 扫描时序基准 (冻结边界 2) 与控制模式信号
    //--------------------------------------------------------------------------
    wire        scan_frame_sof;
    wire        scan_vsync;
    wire        scan_hsync;
    wire        scan_de;
    wire [11:0] scan_x;
    wire [11:0] scan_y;
    wire        scan_in_pano;
    wire [10:0] scan_pano_x;
    wire [9:0]  scan_pano_y;

    wire [1:0]  view_mode_vout;
    wire [1:0]  blend_mode_vout;
    wire        en_color_comp_vout;
    wire        en_dp_seam_vout;
    wire        en_osd_vout;
    wire        en_eth_tx_vout;
    wire        eth_link_up;

    //--------------------------------------------------------------------------
    // 4. 成员 B: 标定参数、反向映射坐标、4-Bank 邻域与对齐像素对 (冻结边界 3)
    //--------------------------------------------------------------------------
    wire signed [`H_COEFF_W-1:0] h_l_00, h_l_01, h_l_02;
    wire signed [`H_COEFF_W-1:0] h_l_10, h_l_11, h_l_12;
    wire signed [`H_COEFF_W-1:0] h_l_20, h_l_21, h_l_22;
    wire signed [`H_COEFF_W-1:0] h_r_00, h_r_01, h_r_02;
    wire signed [`H_COEFF_W-1:0] h_r_10, h_r_11, h_r_12;
    wire signed [`H_COEFF_W-1:0] h_r_20, h_r_21, h_r_22;
    wire [10:0] ov_x_start;
    wire [10:0] ov_x_end;
    wire        param_updated_led, geometry_changed;
    wire auto_start, auto_cancel_key, auto_preempt, auto_busy, auto_trial;
    wire auto_commit, auto_raw_capture, auto_geometry_ok;
    wire [1:0] auto_status;
    wire signed [12:0] auto_dx;
    wire signed [10:0] auto_dy;
    wire signed [15:0] auto_tilt, auto_shear;
    wire auto_final_view;
    wire [559:0] auto_words;
    wire auto_cancel = auto_cancel_key || auto_preempt;

    wire signed [`COORD_W-1:0] coord_u_l, coord_v_l;
    wire signed [`COORD_W-1:0] coord_u_r, coord_v_r;
    wire        coord_valid_l, coord_valid_r;
    wire        coord_vsync, coord_hsync, coord_de;
    wire [11:0] coord_x, coord_y;
    wire        coord_in_pano;
    wire [10:0] coord_pano_x;
    wire [9:0]  coord_pano_y;

    wire [15:0] nbr_l_p00, nbr_l_p10, nbr_l_p01, nbr_l_p11;
    wire [3:0]  nbr_l_u_frac, nbr_l_v_frac;
    wire        nbr_l_valid;
    wire        nbr_vsync, nbr_hsync, nbr_de;
    wire [11:0] nbr_x, nbr_y;
    wire        nbr_in_pano;
    wire [10:0] nbr_pano_x;
    wire [9:0]  nbr_pano_y;

    wire [15:0] nbr_r_p00, nbr_r_p10, nbr_r_p01, nbr_r_p11;
    wire [3:0]  nbr_r_u_frac, nbr_r_v_frac;
    wire        nbr_r_valid;

    wire        warp_vsync, warp_hsync, warp_de;
    wire [11:0] warp_x, warp_y;
    wire        warp_in_pano;
    wire [10:0] warp_pano_x;
    wire [9:0]  warp_pano_y;
    wire [23:0] warp_l_rgb, warp_r_rgb;
    wire        warp_valid_l, warp_valid_r;
    wire        warp_in_ov = warp_in_pano && warp_valid_l && warp_valid_r &&
                             warp_pano_x>=ov_x_start && warp_pano_x<=ov_x_end;

    //--------------------------------------------------------------------------
    // 5. 成员 C: 亮色均衡 -> DP 缝合线 & Alpha 融合 -> OSD -> HDMI TX / UDP上传
    //--------------------------------------------------------------------------
    wire        eq_vsync, eq_hsync, eq_de;
    wire [11:0] eq_x, eq_y;
    wire        eq_in_pano;
    wire [10:0] eq_pano_x;
    wire [9:0]  eq_pano_y;
    wire [23:0] eq_l_rgb, eq_r_rgb;
    wire        eq_valid_l, eq_valid_r, eq_in_ov;
    wire [7:0]  stat_luma_diff;

    wire [9:0]  seam_rd_y;
    wire [10:0] seam_x_cur;
    wire        seam_ready;

    wire        blend_vsync, blend_hsync, blend_de;
    wire [11:0] blend_x, blend_y;
    wire        blend_in_pano;
    wire [10:0] blend_pano_x;
    wire [9:0]  blend_pano_y;
    wire [23:0] blend_rgb, blend_l_rgb, blend_r_rgb;
    wire        blend_valid_mask, blend_on_seam, blend_dp_used;

    wire        osd_vsync, osd_hsync, osd_de;
    wire [23:0] osd_rgb, osd_l_rgb, osd_r_rgb;
    wire        osd_valid_mask, osd_on_seam;

    wire [35:0]  veg_cell_state;
    wire [125:0] veg_cell_cov;
    wire [17:0]  veg_cell_valid;
    wire [1:0]   veg_phase;
    wire         veg_paused;
    wire [6:0]   veg_period;
    wire [3:0]   veg_sample_idx;
    wire [4:0]   veg_red_cnt, veg_yel_cnt, veg_gry_cnt;
    wire         veg_base_armed_vout, veg_base_confirm_vout;

    // Lab-only optical closed-loop interconnect (synthesizes away when OPT_CTRL_EN == 0)
    wire         opt_sccb_raw_req;
    wire [1:0]   opt_sccb_target;
    wire [23:0]  opt_sccb_word;
    wire         opt_wb_req;
    wire [11:0]  opt_wb_r_gain;
    wire [10:0]  opt_wb_b_gain;
    wire         opt_sccb_busy;
    wire         opt_sccb_done_pulse;
    wire         opt_sccb_l_ok;
    wire         opt_sccb_r_ok;
    wire [23:0]  opt_sccb_last_word;
    wire         opt_calib_valid;
    wire [7:0]   opt_calib_addr;
    wire [27:0]  opt_calib_data;
    wire         opt_calib_fifo_full;
    wire         opt_clr_err_pulse;
    wire         opt_hdmi_reinit_pulse;
    wire         opt_hmi_ovr_en;
    wire [1:0]   opt_hmi_view;
    wire [1:0]   opt_hmi_blend;
    wire         opt_hmi_color;
    wire         opt_hmi_dp;
    wire         opt_hmi_osd_val;
    wire         opt_auto_start;
    wire         opt_auto_cancel;
    wire         opt_preset_toggle;
    wire         opt_veg_base_confirm;
    wire         opt_wb_sync_pulse;
    wire [11:0]  opt_wb_r_val;
    wire [10:0]  opt_wb_b_val;
    wire [5:0]   opt_color_ovr_mask;
    wire [71:0]  opt_color_ovr_gain;
    wire         opt_veg_ovr_en;
    wire [7:0]   opt_veg_exg_thr;
    wire [7:0]   opt_veg_y_min;
    wire [7:0]   opt_veg_y_max;
    wire [5:0]   opt_osd_seq;
    wire [1:0]   opt_osd_state;
    wire [63:0]  opt_telem_frame;

    //==========================================================================
    // 例化区 1: 成员 A (时钟复位、并行SCCB、双目采集、同步监测、DDR3枢纽、UDP上传)
    //==========================================================================
    sys_clk_rst u_sys_clk_rst (
        .clk_50m        (clk_50m),
        .sys_rst_n      (sys_rst_n),
        .cam_l_pclk     (cam_l_pclk),
        .cam_r_pclk     (cam_r_pclk),
        .clk_ddr_ui_in  (clk_ddr_ui_in),
        .phy_pll_reset(phy_pll_reset),.phy_ioclk_gate(phy_ioclk_gate),
        .shared_ioclk(shared_ioclk),.shared_locked(shared_locked),
        .clk_eth_tx(clk_eth_tx),.clk_eth_tx90(clk_eth_tx90),
        .ddr_init_done  (ddr_init_done),
        .clk_ctrl       (clk_ctrl),
        .clk_vout       (clk_vout),
        .clk_ddr_ui     (clk_ddr_ui),
        .cam_l_xclk     (cam_l_xclk),
        .cam_r_xclk     (cam_r_xclk),
        .pll_locked     (pll_locked),
        .rst_ctrl_n     (rst_ctrl_n),
        .rst_vout_n     (rst_vout_n),
        .rst_ddr_n      (rst_ddr_n),
        .rst_caml_n     (rst_caml_n),
        .rst_camr_n     (rst_camr_n),
        .cam_rst_n_sync (cam_rst_n),
        .cam_pwdn_sync  (cam_pwdn)
    );

    wire        auto_wb_trigger;
    wire        wb_req_toggle;
    wire [11:0] wb_r_gain;
    wire [10:0] wb_b_gain;
    sccb_dual_master #(
        .OPT_CTRL_EN    (OPT_CTRL_EN)
    ) u_sccb_dual (
        .clk_ctrl            (clk_ctrl),
        .rst_ctrl_n          (rst_ctrl_n),
        .cam_rst_n_sync      (cam_rst_n),
        .cam_l_scl           (cam_l_scl),
        .cam_l_sda           (cam_l_sda),
        .cam_r_scl           (cam_r_scl),
        .cam_r_sda           (cam_r_sda),
        .wb_req_toggle       (wb_req_toggle),
        .wb_r_gain           (wb_r_gain),
        .wb_b_gain           (wb_b_gain),
        .cam_init_done       (cam_init_done),
        .opt_sccb_raw_req    (opt_sccb_raw_req),
        .opt_sccb_target     (opt_sccb_target),
        .opt_sccb_word       (opt_sccb_word),
        .opt_wb_req          (opt_wb_req),
        .opt_wb_r_gain       (opt_wb_r_gain),
        .opt_wb_b_gain       (opt_wb_b_gain),
        .opt_sccb_busy       (opt_sccb_busy),
        .opt_sccb_done_pulse (opt_sccb_done_pulse),
        .opt_sccb_l_ok       (opt_sccb_l_ok),
        .opt_sccb_r_ok       (opt_sccb_r_ok),
        .opt_sccb_last_word  (opt_sccb_last_word)
    );

    dvp_rx_channel #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H),
        .SKIP_FRAMES    (SKIP_FRAMES)
    ) u_dvp_l (
        .cam_pclk       (cam_l_pclk),
        .rst_cam_n      (rst_caml_n),
        .cam_init_done  (cam_init_done),
        .cam_vsync      (cam_l_vsync),
        .cam_href       (cam_l_href),
        .cam_data       (cam_l_data),
        .rx_pix_valid   (rx_l_pix_valid),
        .rx_pix_rgb565  (rx_l_pix_rgb565),
        .rx_pix_col     (rx_l_pix_col),
        .rx_pix_row     (rx_l_pix_row),
        .rx_frame_sof   (rx_l_frame_sof),
        .rx_frame_eof   (rx_l_frame_eof),
        .frame_vsync    (frame_vsync_l),
        .rx_drop_err    (rx_l_drop_err)
    );

    dvp_rx_channel #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H),
        .SKIP_FRAMES    (SKIP_FRAMES)
    ) u_dvp_r (
        .cam_pclk       (cam_r_pclk),
        .rst_cam_n      (rst_camr_n),
        .cam_init_done  (cam_init_done),
        .cam_vsync      (cam_r_vsync),
        .cam_href       (cam_r_href),
        .cam_data       (cam_r_data),
        .rx_pix_valid   (rx_r_pix_valid),
        .rx_pix_rgb565  (rx_r_pix_rgb565),
        .rx_pix_col     (rx_r_pix_col),
        .rx_pix_row     (rx_r_pix_row),
        .rx_frame_sof   (rx_r_frame_sof),
        .rx_frame_eof   (rx_r_frame_eof),
        .frame_vsync    (frame_vsync_r),
        .rx_drop_err    (rx_r_drop_err)
    );

    wire capture_overflow_l,capture_overflow_r;
    reg [1:0] drop_l,drop_r;
    always @(posedge cam_l_pclk or negedge rst_caml_n)
        if(!rst_caml_n) drop_l<=0;
        else drop_l<={rx_l_drop_err || capture_overflow_l || drop_l[0],capture_overflow_l};
    always @(posedge cam_r_pclk or negedge rst_camr_n)
        if(!rst_camr_n) drop_r<=0;
        else drop_r<={rx_r_drop_err || capture_overflow_r || drop_r[0],capture_overflow_r};

    cam_sync_mon #(
        .ONE_SEC_CYC    (ONE_SEC_CYC)
    ) u_cam_sync_mon (
        .clk_ctrl          (clk_ctrl),
        .rst_ctrl_n        (rst_ctrl_n),
        .clr_err_pulse     (clr_err_pulse_ctrl),
        .cam_init_done     (cam_init_done),
        .cam_l_vsync       (frame_vsync_l),
        .cam_l_href        (cam_l_href),
        .cam_r_vsync       (frame_vsync_r),
        .cam_r_href        (cam_r_href),
        .rx_drop_err_l     (drop_l[1]),
        .rx_drop_err_r     (drop_r[1]),
        .cam_sync_ok       (cam_sync_ok),
        .cam_sync_line_err (cam_sync_line_err),
        .cam_fps_val       (cam_fps_val),
        .cam_drop_err_l    (cam_drop_err_l),
        .cam_drop_err_r    (cam_drop_err_r)
    );

    ddr3_frame_hub #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H),
        .ONE_SEC_CYC    (ONE_SEC_CYC)
    ) u_ddr3_frame_hub (
        .clk_ctrl(clk_ctrl),.rst_ctrl_n(rst_ctrl_n),
        .pair_commit(pair_commit),.disp_new_frame(disp_new_frame),.disp_fresh_toggle(disp_fresh_toggle),
        .capture_overflow_l(capture_overflow_l),.capture_overflow_r(capture_overflow_r),
        .pair_fps_val(pair_fps_val),.out_fps_val(out_fps_val),
        .ddr_calibrated(ddr_calibrated),
        .ui_awaddr(ui_awaddr),
        .ui_awlen(ui_awlen),
        .ui_awvalid(ui_awvalid),
        .ui_awready(ui_awready),
        .ui_wdata(ui_wdata),
        .ui_wstrb(ui_wstrb),
        .ui_wready(ui_wready),
        .ui_wlast(ui_wlast),
        .ui_araddr(ui_araddr),
        .ui_arlen(ui_arlen),
        .ui_arvalid(ui_arvalid),
        .ui_arready(ui_arready),
        .ui_rdata(ui_rdata),
        .ui_rvalid(ui_rvalid),
        .ui_rlast(ui_rlast),
        .clk_ddr_ui      (clk_ddr_ui),
        .rst_ddr_n       (rst_ddr_n),
        .clk_vout        (clk_vout),
        .rst_vout_n      (rst_vout_n),
        .cam_l_pclk      (cam_l_pclk),
        .rst_caml_n      (rst_caml_n),
        .cam_r_pclk      (cam_r_pclk),
        .rst_camr_n      (rst_camr_n),
        .rx_l_pix_valid  (rx_l_pix_valid),
        .rx_l_pix_rgb565 (rx_l_pix_rgb565),
        .rx_l_pix_col    (rx_l_pix_col),
        .rx_l_pix_row    (rx_l_pix_row),
        .rx_l_frame_sof  (rx_l_frame_sof),
        .rx_l_frame_eof  (rx_l_frame_eof),
        .rx_r_pix_valid  (rx_r_pix_valid),
        .rx_r_pix_rgb565 (rx_r_pix_rgb565),
        .rx_r_pix_col    (rx_r_pix_col),
        .rx_r_pix_row    (rx_r_pix_row),
        .rx_r_frame_sof  (rx_r_frame_sof),
        .rx_r_frame_eof  (rx_r_frame_eof),
        .scan_frame_sof  (scan_frame_sof),
        .pf_l_req        (pf_l_req),
        .pf_l_row_idx    (pf_l_row_idx),
        .pf_l_ack        (pf_l_ack),
        .pf_l_pix_valid  (pf_l_pix_valid),
        .pf_l_pix_rgb565 (pf_l_pix_rgb565),
        .pf_l_pix_col    (pf_l_pix_col),
        .pf_l_pix_row    (pf_l_pix_row),
        .pf_l_row_done   (pf_l_row_done),
        .pf_r_req        (pf_r_req),
        .pf_r_row_idx    (pf_r_row_idx),
        .pf_r_ack        (pf_r_ack),
        .pf_r_pix_valid  (pf_r_pix_valid),
        .pf_r_pix_rgb565 (pf_r_pix_rgb565),
        .pf_r_pix_col    (pf_r_pix_col),
        .pf_r_pix_row    (pf_r_pix_row),
        .pf_r_row_done   (pf_r_row_done),
        .ddr_init_done   (ddr_init_done)
    );

    eth_udp_tx u_eth_udp_tx (
        .clk_eth_tx(clk_eth_tx),.clk_eth_tx90(clk_eth_tx90),
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .en_eth_tx   (en_eth_tx_vout),
        .osd_vsync   (osd_vsync),
        .osd_hsync   (osd_hsync),
        .osd_de      (osd_de),
        .osd_rgb     (osd_rgb),
        .eth_rst_n   (eth_rst_n),
        .eth_txc     (eth_txc),
        .eth_tx_ctl  (eth_tx_ctl),
        .eth_txd     (eth_txd),
        .eth_link_up (eth_link_up)
    );

    //==========================================================================
    // 例化区 2: 成员 B (参数寄存器、反向映射、双路 4-Bank 滑动缓存、双线性插值)
    //==========================================================================
    auto_calib_engine u_auto_calib (
        .clk(clk_vout), .rst_n(rst_vout_n), .sof(scan_frame_sof),
        .start(auto_start), .cancel(auto_cancel), .geometry_ok(auto_geometry_ok),
        .raw_l_valid(pf_l_pix_valid), .raw_l_x(pf_l_pix_col), .raw_l_y(pf_l_pix_row),
        .raw_l_rgb(pf_l_pix_rgb565), .raw_r_valid(pf_r_pix_valid),
        .raw_r_x(pf_r_pix_col), .raw_r_y(pf_r_pix_row), .raw_r_rgb(pf_r_pix_rgb565),
        .pix_valid(warp_in_pano && warp_valid_l && warp_valid_r),
        .pix_x(warp_pano_x), .pix_y(warp_pano_y), .pix_l_rgb(warp_l_rgb), .pix_r_rgb(warp_r_rgb),
        .busy(auto_busy), .trial(auto_trial), .commit(auto_commit), .raw_capture(auto_raw_capture),
        .wb_trigger(auto_wb_trigger),
        .status(auto_status), .dx_q4(auto_dx), .dy_q4(auto_dy), .tilt_q16(auto_tilt), .shear_q16(auto_shear), .final_view(auto_final_view)
    );
    auto_calib_geometry #(.CAM_W(CAM_W),.PANO_W(PANO_W),.CAM_H(CAM_H)) u_auto_geometry (
        .dx_q4(auto_dx), .dy_q4(auto_dy), .tilt_q16(auto_tilt), .shear_q16(auto_shear), .final_view(auto_final_view), .words(auto_words), .safe(auto_geometry_ok)
    );

    // SOF starts vertical blanking. The engine updates its candidate on SOF
    // and resolves a coordinate-descent step the next clock. Freeze the warp
    // coefficients two clocks later, before active pixels. Cancel may arrive
    // at any pixel; this bank keeps the displayed frame geometrically intact.
    reg [1:0] start_of_blank;
    reg use_probe_frame;
    reg [503:0] probe_coeffs;
    localparam [27:0] RAW_X = -(((PANO_W-CAM_W)/2)*65536);
    localparam [251:0] RAW_EYE = {28'd65536,28'd0,28'd0,28'd0,28'd65536,28'd0,
                                  RAW_X,28'd0,28'd65536};
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin start_of_blank <= 0; use_probe_frame <= 0; end
        else begin
            start_of_blank <= {start_of_blank[0],scan_frame_sof};
            if (start_of_blank[1])
                use_probe_frame <= auto_raw_capture || (auto_trial && auto_geometry_ok);
        end
    end
    always @(posedge clk_vout) if (start_of_blank[1])
        probe_coeffs <= auto_raw_capture ? {RAW_EYE,RAW_EYE} : auto_words[503:0];
    wire [503:0] warp_coeffs = use_probe_frame ? probe_coeffs :
        {h_r_22,h_r_21,h_r_20,h_r_12,h_r_11,h_r_10,h_r_02,h_r_01,h_r_00,
         h_l_22,h_l_21,h_l_20,h_l_12,h_l_11,h_l_10,h_l_02,h_l_01,h_l_00};

    calib_param_reg #(
        .CAM_W             (CAM_W),
        .PANO_W            (PANO_W),
        .FLAT_PRESET       (FLAT_PRESET),
        .OPT_CTRL_EN       (OPT_CTRL_EN)
    ) u_calib_param_reg (
        .clk_ctrl          (clk_ctrl),
        .rst_ctrl_n        (rst_ctrl_n),
        .clk_vout          (clk_vout),
        .rst_vout_n        (rst_vout_n),
        .uart_rx           (uart_rx),
        .scan_frame_sof    (scan_frame_sof),
        .preset_toggle     (FLAT_PRESET != 0 ? en_eth_tx_vout : 1'b0),
        .auto_commit       (auto_commit && auto_geometry_ok && !auto_cancel),
        .auto_words        (auto_words),
        .auto_preempt      (auto_preempt),
        .h_l_00 (h_l_00), .h_l_01 (h_l_01), .h_l_02 (h_l_02),
        .h_l_10 (h_l_10), .h_l_11 (h_l_11), .h_l_12 (h_l_12),
        .h_l_20 (h_l_20), .h_l_21 (h_l_21), .h_l_22 (h_l_22),
        .h_r_00 (h_r_00), .h_r_01 (h_r_01), .h_r_02 (h_r_02),
        .h_r_10 (h_r_10), .h_r_11 (h_r_11), .h_r_12 (h_r_12),
        .h_r_20 (h_r_20), .h_r_21 (h_r_21), .h_r_22 (h_r_22),
        .ov_x_start        (ov_x_start),
        .ov_x_end          (ov_x_end),
        .geometry_changed  (geometry_changed),
        .param_updated_led (param_updated_led),
        .opt_cmd_valid     (opt_calib_valid),
        .opt_cmd_addr      (opt_calib_addr),
        .opt_cmd_data      (opt_calib_data),
        .opt_fifo_full     (opt_calib_fifo_full)
    );

    warp_coord_gen #(
        .PANO_W(PANO_W),
        .CAM_W         (CAM_W),
        .CAM_H         (CAM_H)
    ) u_warp_coord_gen (
        .clk_vout      (clk_vout),
        .rst_vout_n    (rst_vout_n),
        .view_mode     (auto_busy ? `VIEW_PANO : view_mode_vout),
        .scan_vsync    (scan_vsync),
        .scan_hsync    (scan_hsync),
        .scan_de       (scan_de),
        .scan_x        (scan_x),
        .scan_y        (scan_y),
        .scan_in_pano  (scan_in_pano),
        .scan_pano_x   (scan_pano_x),
        .scan_pano_y   (scan_pano_y),
        .h_l_00(warp_coeffs[0+:28]),   .h_l_01(warp_coeffs[28+:28]),  .h_l_02(warp_coeffs[56+:28]),
        .h_l_10(warp_coeffs[84+:28]),  .h_l_11(warp_coeffs[112+:28]), .h_l_12(warp_coeffs[140+:28]),
        .h_l_20(warp_coeffs[168+:28]), .h_l_21(warp_coeffs[196+:28]), .h_l_22(warp_coeffs[224+:28]),
        .h_r_00(warp_coeffs[252+:28]), .h_r_01(warp_coeffs[280+:28]), .h_r_02(warp_coeffs[308+:28]),
        .h_r_10(warp_coeffs[336+:28]), .h_r_11(warp_coeffs[364+:28]), .h_r_12(warp_coeffs[392+:28]),
        .h_r_20(warp_coeffs[420+:28]), .h_r_21(warp_coeffs[448+:28]), .h_r_22(warp_coeffs[476+:28]),
        .coord_u_l     (coord_u_l),
        .coord_v_l     (coord_v_l),
        .coord_valid_l (coord_valid_l),
        .coord_u_r     (coord_u_r),
        .coord_v_r     (coord_v_r),
        .coord_valid_r (coord_valid_r),
        .coord_vsync   (coord_vsync),
        .coord_hsync   (coord_hsync),
        .coord_de      (coord_de),
        .coord_x       (coord_x),
        .coord_y       (coord_y),
        .coord_in_pano (coord_in_pano),
        .coord_pano_x  (coord_pano_x),
        .coord_pano_y  (coord_pano_y)
    );

    strip_cache_4b #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H)
    ) u_strip_cache_l (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .scan_frame_sof (scan_frame_sof),
        .pf_req         (pf_l_req),
        .pf_row_idx     (pf_l_row_idx),
        .pf_ack         (pf_l_ack),
        .pf_pix_valid   (pf_l_pix_valid),
        .pf_pix_rgb565  (pf_l_pix_rgb565),
        .pf_pix_col     (pf_l_pix_col),
        .pf_pix_row     (pf_l_pix_row),
        .pf_row_done    (pf_l_row_done),
        .coord_u        (coord_u_l),
        .coord_v        (coord_v_l),
        .coord_valid    (coord_valid_l),
        .coord_vsync    (coord_vsync),
        .coord_hsync    (coord_hsync),
        .coord_de       (coord_de),
        .coord_x        (coord_x),
        .coord_y        (coord_y),
        .coord_in_pano  (coord_in_pano),
        .coord_pano_x   (coord_pano_x),
        .coord_pano_y   (coord_pano_y),
        .nbr_p00        (nbr_l_p00),
        .nbr_p10        (nbr_l_p10),
        .nbr_p01        (nbr_l_p01),
        .nbr_p11        (nbr_l_p11),
        .nbr_u_frac     (nbr_l_u_frac),
        .nbr_v_frac     (nbr_l_v_frac),
        .nbr_valid      (nbr_l_valid),
        .nbr_vsync      (nbr_vsync),
        .nbr_hsync      (nbr_hsync),
        .nbr_de         (nbr_de),
        .nbr_x          (nbr_x),
        .nbr_y          (nbr_y),
        .nbr_in_pano    (nbr_in_pano),
        .nbr_pano_x     (nbr_pano_x),
        .nbr_pano_y     (nbr_pano_y)
    );

    strip_cache_4b #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H)
    ) u_strip_cache_r (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .scan_frame_sof (scan_frame_sof),
        .pf_req         (pf_r_req),
        .pf_row_idx     (pf_r_row_idx),
        .pf_ack         (pf_r_ack),
        .pf_pix_valid   (pf_r_pix_valid),
        .pf_pix_rgb565  (pf_r_pix_rgb565),
        .pf_pix_col     (pf_r_pix_col),
        .pf_pix_row     (pf_r_pix_row),
        .pf_row_done    (pf_r_row_done),
        .coord_u        (coord_u_r),
        .coord_v        (coord_v_r),
        .coord_valid    (coord_valid_r),
        .coord_vsync    (coord_vsync),
        .coord_hsync    (coord_hsync),
        .coord_de       (coord_de),
        .coord_x        (coord_x),
        .coord_y        (coord_y),
        .coord_in_pano  (coord_in_pano),
        .coord_pano_x   (coord_pano_x),
        .coord_pano_y   (coord_pano_y),
        .nbr_p00        (nbr_r_p00),
        .nbr_p10        (nbr_r_p10),
        .nbr_p01        (nbr_r_p01),
        .nbr_p11        (nbr_r_p11),
        .nbr_u_frac     (nbr_r_u_frac),
        .nbr_v_frac     (nbr_r_v_frac),
        .nbr_valid      (nbr_r_valid),
        .nbr_vsync      (),               // 左右等延迟，随路时序由左路统一驱动
        .nbr_hsync      (),
        .nbr_de         (),
        .nbr_x          (),
        .nbr_y          (),
        .nbr_in_pano    (),
        .nbr_pano_x     (),
        .nbr_pano_y     ()
    );

    bilinear_interp u_bilinear_l (
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .nbr_p00     (nbr_l_p00),
        .nbr_p10     (nbr_l_p10),
        .nbr_p01     (nbr_l_p01),
        .nbr_p11     (nbr_l_p11),
        .nbr_u_frac  (nbr_l_u_frac),
        .nbr_v_frac  (nbr_l_v_frac),
        .nbr_valid   (nbr_l_valid),
        .nbr_vsync   (nbr_vsync),
        .nbr_hsync   (nbr_hsync),
        .nbr_de      (nbr_de),
        .nbr_x       (nbr_x),
        .nbr_y       (nbr_y),
        .nbr_in_pano (nbr_in_pano),
        .nbr_pano_x  (nbr_pano_x),
        .nbr_pano_y  (nbr_pano_y),
        .out_rgb888  (warp_l_rgb),
        .out_valid   (warp_valid_l),
        .out_vsync   (warp_vsync),
        .out_hsync   (warp_hsync),
        .out_de      (warp_de),
        .out_x       (warp_x),
        .out_y       (warp_y),
        .out_in_pano (warp_in_pano),
        .out_pano_x  (warp_pano_x),
        .out_pano_y  (warp_pano_y)
    );

    bilinear_interp u_bilinear_r (
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .nbr_p00     (nbr_r_p00),
        .nbr_p10     (nbr_r_p10),
        .nbr_p01     (nbr_r_p01),
        .nbr_p11     (nbr_r_p11),
        .nbr_u_frac  (nbr_r_u_frac),
        .nbr_v_frac  (nbr_r_v_frac),
        .nbr_valid   (nbr_r_valid),
        .nbr_vsync   (nbr_vsync),
        .nbr_hsync   (nbr_hsync),
        .nbr_de      (nbr_de),
        .nbr_x       (nbr_x),
        .nbr_y       (nbr_y),
        .nbr_in_pano (nbr_in_pano),
        .nbr_pano_x  (nbr_pano_x),
        .nbr_pano_y  (nbr_pano_y),
        .out_rgb888  (warp_r_rgb),
        .out_valid   (warp_valid_r),
        .out_vsync   (),                 // 避免多驱动, 时序由左路 u_bilinear_l 输出
        .out_hsync   (),
        .out_de      (),
        .out_x       (),
        .out_y       (),
        .out_in_pano (),
        .out_pano_x  (),
        .out_pano_y  ()
    );

    //==========================================================================
    // 例化区 3: 成员 C (1024x600时序、亮色均衡、DP缝合、Alpha、OSD、HDMI、HMI)
    //==========================================================================
    vout_timing_gen #(
        .PANO_W         (PANO_W),
        .PANO_H         (PANO_H)
    ) u_vout_timing_gen (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .scan_frame_sof (scan_frame_sof),
        .scan_vsync     (scan_vsync),
        .scan_hsync     (scan_hsync),
        .scan_de        (scan_de),
        .scan_x         (scan_x),
        .scan_y         (scan_y),
        .scan_in_pano   (scan_in_pano),
        .scan_pano_x    (scan_pano_x),
        .scan_pano_y    (scan_pano_y)
    );

    color_equalizer #(
        .OPT_CTRL_EN    (OPT_CTRL_EN)
    ) u_color_equalizer (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .en_color_comp  (en_color_comp_vout),
        .warp_vsync     (warp_vsync),
        .warp_hsync     (warp_hsync),
        .warp_de        (warp_de),
        .warp_x         (warp_x),
        .warp_y         (warp_y),
        .warp_in_pano   (warp_in_pano),
        .warp_pano_x    (warp_pano_x),
        .warp_pano_y    (warp_pano_y),
        .warp_l_rgb     (warp_l_rgb),
        .warp_r_rgb     (warp_r_rgb),
        .warp_valid_l   (warp_valid_l),
        .warp_valid_r   (warp_valid_r),
        .warp_in_ov     (warp_in_ov),
        .eq_vsync       (eq_vsync),
        .eq_hsync       (eq_hsync),
        .eq_de          (eq_de),
        .eq_x           (eq_x),
        .eq_y           (eq_y),
        .eq_in_pano     (eq_in_pano),
        .eq_pano_x      (eq_pano_x),
        .eq_pano_y      (eq_pano_y),
        .eq_l_rgb       (eq_l_rgb),
        .eq_r_rgb       (eq_r_rgb),
        .eq_valid_l     (eq_valid_l),
        .eq_valid_r     (eq_valid_r),
        .eq_in_ov       (eq_in_ov),
        .stat_luma_diff (stat_luma_diff),
        .wb_cal_trigger (auto_wb_trigger),
        .wb_reset_toggle(FLAT_PRESET != 0 ? en_eth_tx_vout : 1'b0),
        .wb_req_toggle  (wb_req_toggle),
        .wb_r_gain      (wb_r_gain),
        .wb_b_gain      (wb_b_gain),
        .opt_wb_sync_pulse (opt_wb_sync_pulse),
        .opt_wb_r_val      (opt_wb_r_val),
        .opt_wb_b_val      (opt_wb_b_val),
        .opt_color_ovr_mask(opt_color_ovr_mask),
        .opt_color_ovr_gain(opt_color_ovr_gain)
    );

    dp_seam_finder #(
        .PANO_H      (PANO_H)
    ) u_dp_seam_finder (
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .en_dp_seam  (en_dp_seam_vout),
        .ov_x_start  (ov_x_start),
        .ov_x_end    (ov_x_end),
        .eq_vsync    (eq_vsync),
        .eq_de       (eq_de),
        .eq_in_ov    (eq_in_ov),
        .eq_pano_x   (eq_pano_x),
        .eq_pano_y   (eq_pano_y),
        .eq_l_rgb    (eq_l_rgb),
        .eq_r_rgb    (eq_r_rgb),
        .seam_rd_y   (seam_rd_y),
        .seam_x_cur  (seam_x_cur),
        .seam_ready  (seam_ready)
    );

    alpha_blender u_alpha_blender (
        .clk_vout         (clk_vout),
        .rst_vout_n       (rst_vout_n),
        .blend_mode       (blend_mode_vout),
        .ov_x_start       (ov_x_start),
        .ov_x_end         (ov_x_end),
        .seam_x_cur       (seam_x_cur),
        .seam_ready       (seam_ready),
        .eq_vsync         (eq_vsync),
        .eq_hsync         (eq_hsync),
        .eq_de            (eq_de),
        .eq_x             (eq_x),
        .eq_y             (eq_y),
        .eq_in_pano       (eq_in_pano),
        .eq_pano_x        (eq_pano_x),
        .eq_pano_y        (eq_pano_y),
        .eq_l_rgb         (eq_l_rgb),
        .eq_r_rgb         (eq_r_rgb),
        .eq_valid_l       (eq_valid_l),
        .eq_valid_r       (eq_valid_r),
        .eq_in_ov         (eq_in_ov),
        .seam_rd_y        (seam_rd_y),
        .blend_vsync      (blend_vsync),
        .blend_hsync      (blend_hsync),
        .blend_de         (blend_de),
        .blend_x          (blend_x),
        .blend_y          (blend_y),
        .blend_in_pano    (blend_in_pano),
        .blend_pano_x     (blend_pano_x),
        .blend_pano_y     (blend_pano_y),
        .blend_rgb        (blend_rgb),
        .blend_l_rgb      (blend_l_rgb),
        .blend_r_rgb      (blend_r_rgb),
        .blend_valid_mask (blend_valid_mask),
        .blend_dp_used    (blend_dp_used),
        .blend_on_seam    (blend_on_seam)
    );

    veg_monitor #(
        .PANO_W            (PANO_W),
        .PANO_H            (PANO_H),
        .SEC_CYC           (VOUT_SEC_CYC),
        .OPT_CTRL_EN       (OPT_CTRL_EN)
    ) u_veg_monitor (
        .clk_vout          (clk_vout),
        .rst_vout_n        (rst_vout_n),
        .blend_vsync       (blend_vsync),
        .blend_de          (blend_de),
        .blend_in_pano     (blend_in_pano),
        .blend_valid_mask  (blend_valid_mask),
        .blend_pano_x      (blend_pano_x),
        .blend_pano_y      (blend_pano_y),
        .blend_rgb         (blend_rgb),
        .view_mode         (view_mode_vout),
        .scan_vsync        (scan_vsync),
        .geometry_changed  (geometry_changed),
        .auto_busy         (auto_busy || use_probe_frame),
        .disp_fresh_toggle (disp_fresh_toggle),
        .base_confirm      (veg_base_confirm_vout),
        .veg_cell_state    (veg_cell_state),
        .veg_cell_cov      (veg_cell_cov),
        .veg_cell_valid    (veg_cell_valid),
        .veg_phase         (veg_phase),
        .veg_paused        (veg_paused),
        .veg_period        (veg_period),
        .veg_sample_idx    (veg_sample_idx),
        .veg_red_cnt       (veg_red_cnt),
        .veg_yel_cnt       (veg_yel_cnt),
        .veg_gry_cnt       (veg_gry_cnt),
        .opt_veg_ovr_en    (opt_veg_ovr_en),
        .opt_veg_exg_thr   (opt_veg_exg_thr),
        .opt_veg_y_min     (opt_veg_y_min),
        .opt_veg_y_max     (opt_veg_y_max)
    );

    osd_overlay #(.PANO_W(PANO_W),.PANO_H(PANO_H),.OPT_CTRL_EN(OPT_CTRL_EN)) u_osd_overlay (
        .auto_status_vout(auto_status),
        .pair_fps_val(pair_fps_val),.out_fps_val(out_fps_val),
        .clk_ctrl(clk_ctrl),.rst_ctrl_n(rst_ctrl_n),
        .clk_vout          (clk_vout),
        .rst_vout_n        (rst_vout_n),
        .en_osd            (en_osd_vout),
        .view_mode         (view_mode_vout),
        .blend_mode        (blend_mode_vout),
        .en_color_comp     (en_color_comp_vout),
        .eth_link_up       (eth_link_up),
        .cam_fps_val       (cam_fps_val),
        .cam_sync_line_err (cam_sync_line_err),
        .cam_sync_ok       (cam_sync_ok),
        .stat_luma_diff    (stat_luma_diff),
        .veg_cell_state    (veg_cell_state),
        .veg_cell_cov      (veg_cell_cov),
        .veg_cell_valid    (veg_cell_valid),
        .veg_phase         (veg_phase),
        .veg_paused        (veg_paused),
        .veg_base_armed    (veg_base_armed_vout),
        .veg_period        (veg_period),
        .veg_sample_idx    (veg_sample_idx),
        .veg_red_cnt       (veg_red_cnt),
        .veg_yel_cnt       (veg_yel_cnt),
        .veg_gry_cnt       (veg_gry_cnt),
        .blend_vsync       (blend_vsync),
        .blend_hsync       (blend_hsync),
        .blend_de          (blend_de),
        .blend_x           (blend_x),
        .blend_y           (blend_y),
        .blend_in_pano     (blend_in_pano),
        .blend_pano_x      (blend_pano_x),
        .blend_pano_y      (blend_pano_y),
        .blend_rgb         (blend_rgb),
        .blend_l_rgb       (blend_l_rgb),
        .blend_r_rgb       (blend_r_rgb),
        .blend_valid_mask  (blend_valid_mask),
        .blend_dp_used     (blend_dp_used),
        .blend_on_seam     (blend_on_seam),
        .osd_vsync         (osd_vsync),
        .osd_hsync         (osd_hsync),
        .osd_de            (osd_de),
        .osd_rgb           (osd_rgb),
        .osd_l_rgb         (osd_l_rgb),
        .osd_r_rgb         (osd_r_rgb),
        .osd_valid_mask    (osd_valid_mask),
        .osd_on_seam       (osd_on_seam),
        .opt_osd_seq       (opt_osd_seq),
        .opt_osd_state     (opt_osd_state),
        .opt_telem_frame   (opt_telem_frame)
    );

    hdmi_tx_packer u_hdmi_tx_packer (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .view_mode      (view_mode_vout),
        .osd_vsync      (osd_vsync),
        .osd_hsync      (osd_hsync),
        .osd_de         (osd_de),
        .osd_rgb        (osd_rgb),
        .osd_l_rgb      (osd_l_rgb),
        .osd_r_rgb      (osd_r_rgb),
        .osd_valid_mask (osd_valid_mask),
        .osd_on_seam    (osd_on_seam),
        .hdmi_pclk      (hdmi_pclk),
        .hdmi_vsync     (hdmi_vsync),
        .hdmi_hsync     (hdmi_hsync),
        .hdmi_de        (hdmi_de),
        .hdmi_rgb       (hdmi_rgb)
    );

    board_hmi_ctrl #(
        .CLK_FREQ             (ONE_SEC_CYC),
        .VOUT_FREQ            (VOUT_SEC_CYC),
        .OSD_DEFAULT          (OSD_DEFAULT),
        .OPT_CTRL_EN          (OPT_CTRL_EN)
    ) u_board_hmi_ctrl (
        .auto_busy_vout(auto_busy), .auto_start_vout(auto_start), .auto_cancel_vout(auto_cancel_key),
        .veg_base_armed_vout(veg_base_armed_vout), .veg_base_confirm_vout(veg_base_confirm_vout),
        .disp_new_frame(disp_new_frame),.out_fps_val(out_fps_val),
        .clk_ctrl             (clk_ctrl),
        .rst_ctrl_n           (rst_ctrl_n),
        .clk_vout             (clk_vout),
        .rst_vout_n           (rst_vout_n),
        .key_n                (key_n),
        .sw                   (sw),
        .pll_locked           (pll_locked),
        .ddr_init_done        (ddr_init_done),
        .cam_init_done        (cam_init_done),
        .cam_sync_ok          (cam_sync_ok),
        .cam_drop_err_l       (cam_drop_err_l),
        .cam_drop_err_r       (cam_drop_err_r),
        .param_updated_led    (param_updated_led),
        .hdmi_configured      (hdmi_configured),
        .cam_fps_val          (cam_fps_val),
        .cam_sync_line_err    (cam_sync_line_err),
        .view_mode_vout       (view_mode_vout),
        .blend_mode_vout      (blend_mode_vout),
        .en_color_comp_vout   (en_color_comp_vout),
        .en_dp_seam_vout      (en_dp_seam_vout),
        .en_osd_vout          (en_osd_vout),
        .en_eth_tx_vout       (en_eth_tx_vout),
        .clr_err_pulse_ctrl   (clr_err_pulse_ctrl),
        .hdmi_reinit_pulse_ctrl(hdmi_reinit_pulse),
        .led                  (led),
        .seg_sel              (seg_sel),
        .seg_data             (seg_data),
        .opt_clr_err_pulse    (opt_clr_err_pulse),
        .opt_hdmi_reinit_pulse(opt_hdmi_reinit_pulse),
        .opt_hmi_ovr_en       (opt_hmi_ovr_en),
        .opt_hmi_view         (opt_hmi_view),
        .opt_hmi_blend        (opt_hmi_blend),
        .opt_hmi_color        (opt_hmi_color),
        .opt_hmi_dp           (opt_hmi_dp),
        .opt_hmi_osd_val      (opt_hmi_osd_val),
        .opt_auto_start       (opt_auto_start),
        .opt_auto_cancel      (opt_auto_cancel),
        .opt_preset_toggle    (opt_preset_toggle),
        .opt_veg_base_confirm (opt_veg_base_confirm)
    );

    //==========================================================================
    // 例化区 4: 联调专用光学闭环控制与遥测 (OPT_CTRL_EN == 0 时零综合开销)
    //==========================================================================
    generate if (OPT_CTRL_EN != 0) begin : gen_opt_ctrl
        wire [45:0]  opt_rx_pkt;
        wire         opt_rx_toggle;
        wire         opt_rx_eof_toggle;
        wire [11:0]  opt_rx_hact_width;
        wire [296:0] opt_vout_mbox_data;
        wire         opt_vout_mbox_toggle;

        if (OPT_HDMI_RX != 0) begin : gen_rx_src
            opt_hdmi_rx u_opt_rx (
                .clk_rx        (opt_hdmi_pclk),
                .rst_async_n   (rst_ctrl_n),
                .hdmi_de       (opt_hdmi_de),
                .hdmi_g        (opt_hdmi_g),
                .tx_pkt        (opt_rx_pkt),
                .tx_toggle     (opt_rx_toggle),
                .rx_eof_toggle (opt_rx_eof_toggle),
                .rx_hact_width (opt_rx_hact_width)
            );
        end else begin : gen_rx_src
            opt_ctrl_rx u_opt_rx (
                .clk_cam    (cam_l_pclk),
                .rst_cam_n  (rst_caml_n),
                .pix_valid  (rx_l_pix_valid),
                .pix_rgb565 (rx_l_pix_rgb565),
                .pix_col    (rx_l_pix_col),
                .frame_eof  (rx_l_frame_eof),
                .tx_pkt     (opt_rx_pkt),
                .tx_toggle  (opt_rx_toggle)
            );
            assign opt_rx_eof_toggle = 1'b0;
            assign opt_rx_hact_width = 12'd0;
        end

        opt_ctrl_hub #(
            .ONE_SEC_CYC (ONE_SEC_CYC),
            .OPT_HDMI_RX (OPT_HDMI_RX)
        ) u_opt_hub (
            .clk_ctrl             (clk_ctrl),
            .rst_ctrl_n           (rst_ctrl_n),
            .rx_pkt               (opt_rx_pkt),
            .rx_toggle            (opt_rx_toggle),
            .hdmi_rx_eof_toggle   (opt_rx_eof_toggle),
            .hdmi_rx_hact_width   (opt_rx_hact_width),
            .ms7200_connected     (opt_ms7200_connected),
            .ms7200_edid_done     (opt_ms7200_edid_done),
            .ms7200_rx_locked     (opt_ms7200_rx_locked),
            .ms7200_clk_sts       (opt_ms7200_clk_sts),
            .cam_init_done        (cam_init_done),
            .cam_sync_ok          (cam_sync_ok),
            .cam_drop_err_l       (cam_drop_err_l),
            .cam_drop_err_r       (cam_drop_err_r),
            .cam_sync_line_err    (cam_sync_line_err),
            .out_fps_val          (out_fps_val),
            .pair_fps_val         (pair_fps_val),
            .cam_fps_val          (cam_fps_val),
            .sccb_busy            (opt_sccb_busy),
            .sccb_done_pulse      (opt_sccb_done_pulse),
            .sccb_l_ok            (opt_sccb_l_ok),
            .sccb_r_ok            (opt_sccb_r_ok),
            .sccb_last_word       (opt_sccb_last_word),
            .opt_sccb_raw_req     (opt_sccb_raw_req),
            .opt_sccb_target      (opt_sccb_target),
            .opt_sccb_word        (opt_sccb_word),
            .opt_wb_req           (opt_wb_req),
            .opt_wb_r_gain        (opt_wb_r_gain),
            .opt_wb_b_gain        (opt_wb_b_gain),
            .calib_fifo_full      (opt_calib_fifo_full),
            .opt_calib_valid      (opt_calib_valid),
            .opt_calib_addr       (opt_calib_addr),
            .opt_calib_data       (opt_calib_data),
            .opt_clr_err_pulse    (opt_clr_err_pulse),
            .opt_hdmi_reinit_pulse(opt_hdmi_reinit_pulse),
            .vout_mbox_data       (opt_vout_mbox_data),
            .vout_mbox_toggle     (opt_vout_mbox_toggle)
        );

        opt_vout_bridge u_opt_vout (
            .clk_vout             (clk_vout),
            .rst_vout_n           (rst_vout_n),
            .blend_vsync          (blend_vsync),
            .vout_mbox_data       (opt_vout_mbox_data),
            .vout_mbox_toggle     (opt_vout_mbox_toggle),
            .auto_status          (auto_status),
            .view_mode            (view_mode_vout),
            .blend_mode           (blend_mode_vout),
            .en_color             (en_color_comp_vout),
            .en_dp                (en_dp_seam_vout),
            .en_osd               (en_osd_vout),
            .stat_luma_diff       (stat_luma_diff),
            .auto_dx              (auto_dx),
            .auto_dy              (auto_dy),
            .auto_tilt            (auto_tilt),
            .auto_shear           (auto_shear),
            .wb_r_gain            (wb_r_gain),
            .wb_b_gain            (wb_b_gain),
            .veg_phase            (veg_phase),
            .veg_paused           (veg_paused),
            .veg_period           (veg_period),
            .veg_red_cnt          (veg_red_cnt),
            .veg_yel_cnt          (veg_yel_cnt),
            .veg_gry_cnt          (veg_gry_cnt),
            .h_l_00 (h_l_00), .h_l_01 (h_l_01), .h_l_02 (h_l_02),
            .h_l_10 (h_l_10), .h_l_11 (h_l_11), .h_l_12 (h_l_12),
            .h_l_20 (h_l_20), .h_l_21 (h_l_21), .h_l_22 (h_l_22),
            .h_r_00 (h_r_00), .h_r_01 (h_r_01), .h_r_02 (h_r_02),
            .h_r_10 (h_r_10), .h_r_11 (h_r_11), .h_r_12 (h_r_12),
            .h_r_20 (h_r_20), .h_r_21 (h_r_21), .h_r_22 (h_r_22),
            .ov_x_start           (ov_x_start),
            .ov_x_end             (ov_x_end),
            .opt_auto_start       (opt_auto_start),
            .opt_auto_cancel      (opt_auto_cancel),
            .opt_preset_toggle    (opt_preset_toggle),
            .opt_veg_base_confirm (opt_veg_base_confirm),
            .opt_hmi_ovr_en       (opt_hmi_ovr_en),
            .opt_hmi_view         (opt_hmi_view),
            .opt_hmi_blend        (opt_hmi_blend),
            .opt_hmi_color        (opt_hmi_color),
            .opt_hmi_dp           (opt_hmi_dp),
            .opt_hmi_osd_val      (opt_hmi_osd_val),
            .opt_wb_sync_pulse    (opt_wb_sync_pulse),
            .opt_wb_r_val         (opt_wb_r_val),
            .opt_wb_b_val         (opt_wb_b_val),
            .opt_color_ovr_mask   (opt_color_ovr_mask),
            .opt_color_ovr_gain   (opt_color_ovr_gain),
            .opt_veg_ovr_en       (opt_veg_ovr_en),
            .opt_veg_exg_thr      (opt_veg_exg_thr),
            .opt_veg_y_min        (opt_veg_y_min),
            .opt_veg_y_max        (opt_veg_y_max),
            .opt_osd_seq          (opt_osd_seq),
            .opt_osd_state        (opt_osd_state),
            .opt_telem_frame      (opt_telem_frame)
        );
    end else begin : gen_opt_stub
        assign opt_sccb_raw_req      = 1'b0;
        assign opt_sccb_target       = 2'b00;
        assign opt_sccb_word         = 24'd0;
        assign opt_wb_req            = 1'b0;
        assign opt_wb_r_gain         = 12'd0;
        assign opt_wb_b_gain         = 11'd0;
        assign opt_calib_valid       = 1'b0;
        assign opt_calib_addr        = 8'd0;
        assign opt_calib_data        = 28'd0;
        assign opt_clr_err_pulse     = 1'b0;
        assign opt_hdmi_reinit_pulse = 1'b0;
        assign opt_hmi_ovr_en        = 1'b0;
        assign opt_hmi_view          = 2'd0;
        assign opt_hmi_blend         = 2'd0;
        assign opt_hmi_color         = 1'b0;
        assign opt_hmi_dp            = 1'b0;
        assign opt_hmi_osd_val       = 1'b0;
        assign opt_auto_start        = 1'b0;
        assign opt_auto_cancel       = 1'b0;
        assign opt_preset_toggle     = 1'b0;
        assign opt_veg_base_confirm  = 1'b0;
        assign opt_wb_sync_pulse     = 1'b0;
        assign opt_wb_r_val          = 12'd0;
        assign opt_wb_b_val          = 11'd0;
        assign opt_color_ovr_mask    = 6'd0;
        assign opt_color_ovr_gain    = 72'd0;
        assign opt_veg_ovr_en        = 1'b0;
        assign opt_veg_exg_thr       = 8'd0;
        assign opt_veg_y_min         = 8'd0;
        assign opt_veg_y_max         = 8'd0;
        assign opt_osd_seq           = 6'd0;
        assign opt_osd_state         = 2'd0;
        assign opt_telem_frame       = 64'd0;
    end endgenerate

endmodule
