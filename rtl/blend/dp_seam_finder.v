//==============================================================================
// Module     : dp_seam_finder
// Owner      : Member C (Blending, OSD & Display Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Bonus Tag  : 提高任务 3 — 动态规划 (DP) 最优缝合线搜索消鬼影
// Description: 针对 PGL50H 134 块 BRAM 限制，在 2x2 降采样重叠区网格上跑流式 DP
//              (仅占约 6 块 18Kb BRAM)，VBLANK 从底向上回溯整帧缝合线表 seam_x[y]。
// TODO [Member C]:
//   1. 在 eq_in_ov 区域计算像素能量 E = |Y_L-Y_R| + |dY_L-dY_R|，做 2x2 降采样累加
//   2. 前向 DP 状态转移: M(x,y) = E + min(M(x-1,y-1), M(x,y-1), M(x+1,y-1))，仅存 1 行代价
//      与 2-bit 三向回溯指针 (约 128 x 240 x 2bit ~ 60Kb <= 4~6 块 BRAM)
//   3. VBLANK 期间用 PANO_H/2 拍回溯生成 seam_lut[y] 并与上一帧做滞回平滑
//   4. 实时响应 seam_rd_y 输出当前行缝合线全景 X 坐标 seam_x_cur
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module dp_seam_finder #(
    parameter [9:0]   PANO_H      = `DEF_PANO_H,
    parameter integer OV_MAX_W    = `OV_MAX_W,
    parameter integer DP_DS_SHIFT = `DP_DS_SHIFT
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_dp_seam,

    input  wire [10:0] ov_x_start,
    input  wire [10:0] ov_x_end,

    input  wire        eq_vsync,
    input  wire        eq_de,
    input  wire        eq_in_ov,
    input  wire [10:0] eq_pano_x,
    input  wire [9:0]  eq_pano_y,
    input  wire [23:0] eq_l_rgb,
    input  wire [23:0] eq_r_rgb,

    input  wire [9:0]  seam_rd_y,
    output wire [10:0] seam_x_cur,
    output wire        seam_ready
);

    // TODO: 实现 2x2 降采样能量统计、流式 DP 前向转移与 VBLANK 回溯 LUT
    assign seam_x_cur = (ov_x_start + ov_x_end) >> 1;
    assign seam_ready = rst_vout_n & en_dp_seam;

endmodule
