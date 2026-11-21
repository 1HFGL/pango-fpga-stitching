//==============================================================================
// Module     : osd_overlay
// Owner      : Member C (Blending, OSD & Display Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Bonus Tag  : 提高任务 5 — 场景化应用 (1024x600 车载盲区/安防全景终端 OSD)
// Description: 在 1024x600 三分区画面上渲染顶栏状态信息、底栏模式徽章与场景标尺。
// TODO [Member C]:
//   1. 顶栏 (y=0..47): 使用轻量 8x16 ASCII 字模绘制实时 FPS、同步行差、接缝亮差、ETH 状态
//   2. 全景区 (y=48..527): 当 en_osd=1 时叠加场景辅助参考线 (如车载宽幅盲区三段式距离标尺/
//      左右警戒框); 当 view_mode == VIEW_DEBUG 时，高亮有效掩码边界与红色缝合线 (blend_on_seam)
//   3. 底栏 (y=528..599): 绘制工作模式状态徽章条 (VIEW / BLEND / COLOR / DP / OSD / ETH)
//   4. 重要契约: 顶栏 (y=0..47) 与底栏 (y=528..599) 须同步叠加到 osd_rgb、osd_l_rgb、osd_r_rgb
//      三路通道上 (仅中间全景区 y=48..527 各自保持拼接图/左原图/右原图)，下游 hdmi_tx_packer
//      直接按 view_mode 切路即可保留顶/底栏可见。同步传递随路时序。
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module osd_overlay (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_osd,

    input  wire [1:0]  view_mode,
    input  wire [1:0]  blend_mode,
    input  wire        en_color_comp,
    input  wire        eth_link_up,

    input  wire [7:0]  cam_fps_val,
    input  wire [7:0]  cam_sync_line_err,
    input  wire        cam_sync_ok,
    input  wire [7:0]  stat_luma_diff,

    input  wire        blend_vsync,
    input  wire        blend_hsync,
    input  wire        blend_de,
    input  wire [11:0] blend_x,
    input  wire [11:0] blend_y,
    input  wire        blend_in_pano,
    input  wire [10:0] blend_pano_x,
    input  wire [9:0]  blend_pano_y,
    input  wire [23:0] blend_rgb,
    input  wire [23:0] blend_l_rgb,
    input  wire [23:0] blend_r_rgb,
    input  wire        blend_valid_mask,
    input  wire        blend_on_seam,

    output wire        osd_vsync,
    output wire        osd_hsync,
    output wire        osd_de,
    output wire [23:0] osd_rgb,
    output wire [23:0] osd_l_rgb,
    output wire [23:0] osd_r_rgb,
    output wire        osd_valid_mask,
    output wire        osd_on_seam
);

    // TODO: 实现顶栏状态字模、底栏模式徽章条、车载/安防场景标尺与 DEBUG 高亮
    assign osd_vsync      = blend_vsync;
    assign osd_hsync      = blend_hsync;
    assign osd_de         = blend_de;
    assign osd_rgb        = blend_rgb;
    assign osd_l_rgb      = blend_l_rgb;
    assign osd_r_rgb      = blend_r_rgb;
    assign osd_valid_mask = blend_valid_mask;
    assign osd_on_seam    = blend_on_seam;

endmodule
