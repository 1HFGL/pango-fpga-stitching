//==============================================================================
// Module     : hdmi_tx_packer
// Owner      : Member C (Blending, OSD & Display Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Description: 4 视图多路选择器 (全景/左原图/右原图/调试视图) 与盘古50 HDMI TX 接口输出。
// TODO [Member C]:
//   1. 根据 view_mode 选择输出像素:
//      - VIEW_PANO  : osd_rgb
//      - VIEW_LEFT  : osd_l_rgb (经过 warp_coord_gen 原图旁路，展示原生 640x480 左图)
//      - VIEW_RIGHT : osd_r_rgb (经过 warp_coord_gen 原图旁路，展示原生 640x480 右图)
//      - VIEW_DEBUG : 全景叠加强制红色缝合线 + 掩码轮廓
//      (注: 顶栏与底栏已由 osd_overlay 同步叠入 osd_rgb/osd_l_rgb/osd_r_rgb，此处直接按 view_mode 切路即可)
//   2. 打一拍寄存器输出至外部 HDMI TX 芯片 (MS7210/Sil9134)，用 ODDR 扇出 hdmi_pclk
//   3. [极性契约] 适配 CLB7INH 7寸 1024x600@60.1Hz 实屏验证极性:
//      hdmi_hsync = 低有效 (~osd_hsync)，hdmi_vsync = 高有效 (osd_vsync)
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module hdmi_tx_packer (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire [1:0]  view_mode,

    input  wire        osd_vsync,
    input  wire        osd_hsync,
    input  wire        osd_de,
    input  wire [23:0] osd_rgb,
    input  wire [23:0] osd_l_rgb,
    input  wire [23:0] osd_r_rgb,
    input  wire        osd_valid_mask,
    input  wire        osd_on_seam,

    output wire        hdmi_pclk,
    output wire        hdmi_vsync,
    output wire        hdmi_hsync,
    output wire        hdmi_de,
    output wire [23:0] hdmi_rgb
);

    // TODO: 实现视图切换 MUX、输出寄存器打拍与 CLB7INH HS低/VS高极性适配
    assign hdmi_pclk  = clk_vout;
    assign hdmi_vsync = osd_vsync;
    assign hdmi_hsync = osd_hsync;
    assign hdmi_de    = osd_de;
    assign hdmi_rgb   = (view_mode == `VIEW_LEFT)  ? osd_l_rgb :
                        (view_mode == `VIEW_RIGHT) ? osd_r_rgb : osd_rgb;

endmodule
