//==============================================================================
// Module     : alpha_blender
// Owner      : Member C (Blending, OSD & Display Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Description: 多模式图像融合器 (支持 模式0-硬拼 / 模式1-全重叠Alpha羽化 / 模式2-DP窄带羽化)。
// TODO [Member C]:
//   1. 输出 seam_rd_y = eq_pano_y 读取 dp_seam_finder 的当前行缝合线位置 seam_x_cur
//   2. 根据 blend_mode 计算 Q0.8 权重 alpha (0..256):
//      - BLEND_HARD      : x < mid 取左 (256), 否则取右 (0)
//      - BLEND_ALPHA     : 随 (eq_pano_x - ov_x_start)/(ov_x_end - ov_x_start) 线性渐变
//      - BLEND_DP_NARROW : 当 seam_ready == 1 时以 seam_x_cur 为中心 +-16px 窄带渐变；
//                          当 seam_ready == 0 (如上电首帧尚未回溯完成) 自动安全退回 BLEND_ALPHA 或中线
//   3. 仅一方有效直接取有效方; 双方均无效 (!eq_valid_l & !eq_valid_r) 填 `BG_FILL_RGB
//   4. 同步输出单目预览通道 blend_l_rgb / blend_r_rgb、有效掩码 blend_valid_mask 与缝合线标记 blend_on_seam
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module alpha_blender (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire [1:0]  blend_mode,

    input  wire [10:0] ov_x_start,
    input  wire [10:0] ov_x_end,
    input  wire [10:0] seam_x_cur,
    input  wire        seam_ready,

    input  wire        eq_vsync,
    input  wire        eq_hsync,
    input  wire        eq_de,
    input  wire [11:0] eq_x,
    input  wire [11:0] eq_y,
    input  wire        eq_in_pano,
    input  wire [10:0] eq_pano_x,
    input  wire [9:0]  eq_pano_y,
    input  wire [23:0] eq_l_rgb,
    input  wire [23:0] eq_r_rgb,
    input  wire        eq_valid_l,
    input  wire        eq_valid_r,
    input  wire        eq_in_ov,

    output wire [9:0]  seam_rd_y,
    output wire        blend_vsync,
    output wire        blend_hsync,
    output wire        blend_de,
    output wire [11:0] blend_x,
    output wire [11:0] blend_y,
    output wire        blend_in_pano,
    output wire [10:0] blend_pano_x,
    output wire [9:0]  blend_pano_y,
    output wire [23:0] blend_rgb,
    output wire [23:0] blend_l_rgb,
    output wire [23:0] blend_r_rgb,
    output wire        blend_valid_mask,
    output wire        blend_on_seam
);

    // TODO: 实现三模式权重计算、RGB888 Alpha 融合与无效黑边填充
    assign seam_rd_y        = eq_pano_y;
    assign blend_vsync      = eq_vsync;
    assign blend_hsync      = eq_hsync;
    assign blend_de         = eq_de;
    assign blend_x          = eq_x;
    assign blend_y          = eq_y;
    assign blend_in_pano    = eq_in_pano;
    assign blend_pano_x     = eq_pano_x;
    assign blend_pano_y     = eq_pano_y;
    assign blend_rgb        = eq_valid_l ? eq_l_rgb : (eq_valid_r ? eq_r_rgb : `BG_FILL_RGB);
    assign blend_l_rgb      = eq_l_rgb;
    assign blend_r_rgb      = eq_r_rgb;
    assign blend_valid_mask = eq_valid_l | eq_valid_r;
    assign blend_on_seam    = eq_in_ov & seam_ready & (eq_pano_x == seam_x_cur);

endmodule
