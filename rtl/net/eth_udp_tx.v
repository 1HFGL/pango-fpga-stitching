//==============================================================================
// Module     : eth_udp_tx
// Owner      : Member A (Capture & Memory Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz 旁路采帧) -> RGMII 125MHz 发送域 (内部 AFIFO 隔离)
// Description: 旁路只读千兆以太网 UDP 图像上传模块 (满足赛题"显示与上传"及上位机)。
// TODO [Member A]:
//   1. 严格旁路只读 osd_de / osd_rgb，绝不对主显示流水线产生背压 (AFIFO 满则整帧丢弃)
//   2. 可按需抽取全景窗口 (1024x480) 或 2x 降采样帧以 15~30fps 稳定发往 PC 上位机
//   3. 每行按 UDP/IPv4/MAC 帧封包: [帧号(2B)][行号(2B)][RGB888/RGB565 载荷] + FCS CRC32
//   4. 驱动盘古50 板载 RGMII PHY (RTL8211F 等)，输出 eth_link_up 给 OSD 状态栏
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module eth_udp_tx (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_eth_tx,

    input  wire        osd_vsync,
    input  wire        osd_hsync,
    input  wire        osd_de,
    input  wire [23:0] osd_rgb,

    output wire        eth_rst_n,
    output wire        eth_txc,
    output wire        eth_tx_ctl,
    output wire [3:0]  eth_txd,
    output wire        eth_link_up
);

    // TODO: 实现旁路抓取 AFIFO、UDP/IP/MAC 组帧与 RGMII ODDR 发送
    assign eth_rst_n   = rst_vout_n;
    assign eth_txc     = 1'b0;
    assign eth_tx_ctl  = 1'b0;
    assign eth_txd     = 4'd0;
    assign eth_link_up = rst_vout_n & en_eth_tx & (osd_vsync | ~osd_vsync) &
                         (osd_hsync | ~osd_hsync) & (osd_de | ~osd_de) & (&osd_rgb | ~&osd_rgb);

endmodule
