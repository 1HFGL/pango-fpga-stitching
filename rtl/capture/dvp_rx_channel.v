//==============================================================================
// Module     : dvp_rx_channel
// Owner      : Member A (Capture & Memory Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : cam_pclk (左目 cam_l_pclk / 右目 cam_r_pclk)
// Description: 单路 OV5640 DVP 8-bit -> 16-bit RGB565 采集模块 (左右各例化 1 个)。
// TODO [Member A]:
//   1. 将 cam_init_done 经 2-FF 同步至 cam_pclk 域
//   2. 上电跳过前 SKIP_FRAMES 帧不稳定画面
//   3. 2 拍 8-bit DVP 拼装为 16-bit RGB565，输出坐标 (rx_pix_col, rx_pix_row)
//   4. 逐帧校验有效像素总数 (CAM_W * CAM_H)，不符则产生 rx_drop_err 脉冲
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module dvp_rx_channel #(
    parameter [9:0] CAM_W       = `DEF_CAM_W,
    parameter [9:0] CAM_H       = `DEF_CAM_H,
    parameter [3:0] SKIP_FRAMES = 4'd8
) (
    input  wire        cam_pclk,
    input  wire        rst_cam_n,
    input  wire        cam_init_done,

    input  wire        cam_vsync,
    input  wire        cam_href,
    input  wire [7:0]  cam_data,

    output wire        rx_pix_valid,
    output wire [15:0] rx_pix_rgb565,
    output wire [9:0]  rx_pix_col,
    output wire [9:0]  rx_pix_row,
    output wire        rx_frame_sof,
    output wire        rx_frame_eof,
    output wire        rx_drop_err
);

    // TODO: 实现 DVP 8->16bit RGB565 拼包、首帧过滤与像素数完整性校验
    assign rx_pix_valid  = 1'b0;
    assign rx_pix_rgb565 = 16'd0;
    assign rx_pix_col    = 10'd0;
    assign rx_pix_row    = 10'd0;
    assign rx_frame_sof  = 1'b0;
    assign rx_frame_eof  = 1'b0;
    assign rx_drop_err   = 1'b0;

endmodule
