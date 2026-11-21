//==============================================================================
// Module     : board_hmi_ctrl
// Owner      : Member C (Blending, OSD & Display Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clocks     : clk_ctrl (50MHz, 按键消抖与状态管理) -> clk_vout (2-FF 同步输出控制模式)
// Description: 板载按键消抖、拨码模式选择、LED 状态指示与数码管 FPS/行偏显示驱动。
// TODO [Member C]:
//   1. 在 clk_ctrl 域完成 20ms 按键消抖:
//      - key_n[0]: 切换 view_mode (全景 / 左原 / 右原 / 调试)
//      - key_n[1]: 切换 blend_mode (硬拼 / 全羽化 / DP窄带)
//      - key_n[2]: 产生 clr_err_pulse_ctrl 清除丢帧告警锁存
//   2. 拨码开关控制:
//      - sw[0]: 亮色自动补偿开关 en_color_comp
//      - sw[1]: DP 缝合线使能开关 en_dp_seam
//      - sw[2]: 场景标尺 OSD 开关 en_osd
//      - sw[3]: 千兆以太网 UDP 图像上传使能 en_eth_tx
//   3. 将全部 *_vout 输出经 2-FF 跨时钟域同步进入 clk_vout 域
//   4. 驱动 8 颗 LED (led[7] 指示 eth_link_up) 与 6 位数码管扫描显示 (FPS 与同步行差)
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module board_hmi_ctrl #(
    parameter integer CLK_FREQ = 50_000_000
) (
    input  wire       clk_ctrl,
    input  wire       rst_ctrl_n,
    input  wire       clk_vout,
    input  wire       rst_vout_n,

    input  wire [3:0] key_n,
    input  wire [3:0] sw,

    // 系统诊断与以太网状态输入
    input  wire       pll_locked,
    input  wire       ddr_init_done,
    input  wire       cam_init_done,
    input  wire       cam_sync_ok,
    input  wire       cam_drop_err_l,
    input  wire       cam_drop_err_r,
    input  wire       param_updated_led,
    input  wire       eth_link_up,
    input  wire [7:0] cam_fps_val,
    input  wire [7:0] cam_sync_line_err,

    output wire [1:0] view_mode_vout,
    output wire [1:0] blend_mode_vout,
    output wire       en_color_comp_vout,
    output wire       en_dp_seam_vout,
    output wire       en_osd_vout,
    output wire       en_eth_tx_vout,
    output wire       clr_err_pulse_ctrl,

    output wire [7:0] led,
    output wire [5:0] seg_sel,
    output wire [7:0] seg_data
);

    // TODO: 实现按键消抖、2-FF 模式跨时钟域同步与数码管动态扫描
    assign view_mode_vout     = `VIEW_PANO;
    assign blend_mode_vout    = `BLEND_DP_NARROW;
    assign en_color_comp_vout = sw[0];
    assign en_dp_seam_vout    = sw[1];
    assign en_osd_vout        = sw[2];
    assign en_eth_tx_vout     = sw[3];
    assign clr_err_pulse_ctrl = ~key_n[2];

    assign led      = {eth_link_up, param_updated_led, cam_drop_err_r, cam_drop_err_l,
                       cam_sync_ok, cam_init_done, ddr_init_done, pll_locked};
    assign seg_sel  = 6'b111_111;
    assign seg_data = 8'hFF;

endmodule
