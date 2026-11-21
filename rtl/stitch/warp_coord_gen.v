//==============================================================================
// Module     : warp_coord_gen
// Owner      : Member B (Calibration, Warping & Strip Cache)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Description: 在线反向映射坐标发生器，逐像素生成左右源坐标 (u, v) Q12.4 与掩码。
//              新增 view_mode 输入，支持切至 VIEW_LEFT/VIEW_RIGHT 时输出原生未畸变原图。
// TODO [Member B]:
//   1. 当 view_mode == VIEW_LEFT 或 VIEW_RIGHT 时，绕过单应逆矩阵 H^-1，改走恒等居中映射:
//      u = (scan_pano_x - (PANO_W - CAM_W)/2) << 4, v = scan_pano_y << 4 (对侧 valid 置 0)，
//      让答辩与演示视频的“左右原图对照”真正展示未畸变 640x480 原图！
//   2. 当 view_mode == VIEW_PANO / VIEW_DEBUG 时，行首装载 h_01*y + h_02，此后每拍加 h_00
//   3. 实现流水线透视倒数器 (LUT 初值 + 1 次牛顿迭代求 1/w_acc) 支持完整 3x3 单应矩阵
//   4. 检查双线性安全有效区间 [0, CAM_W-2] x [0, CAM_H-2]，随路同步打拍输出
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module warp_coord_gen #(
    parameter [9:0] CAM_W = `DEF_CAM_W,
    parameter [9:0] CAM_H = `DEF_CAM_H
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire [1:0]  view_mode,

    // 来自成员 C vout_timing_gen 的扫描基准
    input  wire        scan_vsync,
    input  wire        scan_hsync,
    input  wire        scan_de,
    input  wire [11:0] scan_x,
    input  wire [11:0] scan_y,
    input  wire        scan_in_pano,
    input  wire [10:0] scan_pano_x,
    input  wire [9:0]  scan_pano_y,

    // 来自 calib_param_reg 的单应逆矩阵 (signed Q12.16)
    input  wire signed [`H_COEFF_W-1:0] h_l_00, h_l_01, h_l_02,
    input  wire signed [`H_COEFF_W-1:0] h_l_10, h_l_11, h_l_12,
    input  wire signed [`H_COEFF_W-1:0] h_l_20, h_l_21, h_l_22,
    input  wire signed [`H_COEFF_W-1:0] h_r_00, h_r_01, h_r_02,
    input  wire signed [`H_COEFF_W-1:0] h_r_10, h_r_11, h_r_12,
    input  wire signed [`H_COEFF_W-1:0] h_r_20, h_r_21, h_r_22,

    // 输出到左右 strip_cache_4b 的源坐标 (signed Q12.4) 与有效掩码
    output wire signed [`COORD_W-1:0] coord_u_l,
    output wire signed [`COORD_W-1:0] coord_v_l,
    output wire                       coord_valid_l,
    output wire signed [`COORD_W-1:0] coord_u_r,
    output wire signed [`COORD_W-1:0] coord_v_r,
    output wire                       coord_valid_r,

    // 随路同步传递的扫描时序 (与 coord_* 同拍对齐)
    output wire        coord_vsync,
    output wire        coord_hsync,
    output wire        coord_de,
    output wire [11:0] coord_x,
    output wire [11:0] coord_y,
    output wire        coord_in_pano,
    output wire [10:0] coord_pano_x,
    output wire [9:0]  coord_pano_y
);

    // TODO: 实现原图恒等旁路、增量坐标累加、流水线 1/w 倒数、Q12.4 截断与随路打拍
    assign coord_u_l     = 16'sd0;
    assign coord_v_l     = 16'sd0;
    assign coord_valid_l = 1'b0;
    assign coord_u_r     = 16'sd0;
    assign coord_v_r     = 16'sd0;
    assign coord_valid_r = 1'b0;

    assign coord_vsync   = scan_vsync;
    assign coord_hsync   = scan_hsync;
    assign coord_de      = scan_de;
    assign coord_x       = scan_x;
    assign coord_y       = scan_y;
    assign coord_in_pano = scan_in_pano;
    assign coord_pano_x  = scan_pano_x;
    assign coord_pano_y  = scan_pano_y;

endmodule
