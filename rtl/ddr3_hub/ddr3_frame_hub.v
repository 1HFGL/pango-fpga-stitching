//==============================================================================
// Module     : ddr3_frame_hub
// Owner      : Member A (Capture & Memory Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clocks     : cam_l_pclk, cam_r_pclk, clk_ddr_ui (100MHz), clk_vout (49.20MHz, 60.1Hz)
// Description: 4-Port AXI 读写仲裁 + 双目绑定三缓冲原子切页 + 读写 AFIFO 封装。
//              向成员 B 暴露单一 clk_vout 域的顺序行预取接口 pf_l_* / pf_r_*。
// TODO [Member A]:
//   1. 例化左右写端异步 FIFO (16b->64b, cam_*_pclk -> clk_ddr_ui)
//   2. 例化盘古50 HMSS DDR3 IP 及 4-Port AXI4 仲裁器 (写优先, Burst Len = 64)
//   3. 实现双目绑定三缓冲: W_L / W_R 同写一 Bank，均 EOF 后原子更新 latest_bank，
//      收到 scan_frame_sof 后原子切换读端 rd_bank (防撕裂)
//   4. 例化左右读端异步 FIFO (64b->16b, clk_ddr_ui -> clk_vout)，响应 pf_l_*/pf_r_*
//      顺序整行吐出 RGB565 像素流 (详见 docs/IMPLEMENTATION_GUIDE.md)
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module ddr3_frame_hub #(
    parameter [9:0] CAM_W = `DEF_CAM_W,
    parameter [9:0] CAM_H = `DEF_CAM_H
) (
    input  wire        clk_ddr_ui,
    input  wire        rst_ddr_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        cam_l_pclk,
    input  wire        rst_caml_n,
    input  wire        cam_r_pclk,
    input  wire        rst_camr_n,

    // 左目采集输入 (cam_l_pclk 域)
    input  wire        rx_l_pix_valid,
    input  wire [15:0] rx_l_pix_rgb565,
    input  wire [9:0]  rx_l_pix_col,
    input  wire [9:0]  rx_l_pix_row,
    input  wire        rx_l_frame_sof,
    input  wire        rx_l_frame_eof,

    // 右目采集输入 (cam_r_pclk 域)
    input  wire        rx_r_pix_valid,
    input  wire [15:0] rx_r_pix_rgb565,
    input  wire [9:0]  rx_r_pix_col,
    input  wire [9:0]  rx_r_pix_row,
    input  wire        rx_r_frame_sof,
    input  wire        rx_r_frame_eof,

    // 来自成员 C 的场起始脉冲 (clk_vout 域, 原子切页)
    input  wire        scan_frame_sof,

    // [冻结边界 1] 成员 B 左目顺序行预取接口 (clk_vout 域)
    input  wire        pf_l_req,
    input  wire [9:0]  pf_l_row_idx,
    output wire        pf_l_ack,
    output wire        pf_l_pix_valid,
    output wire [15:0] pf_l_pix_rgb565,
    output wire [9:0]  pf_l_pix_col,
    output wire [9:0]  pf_l_pix_row,
    output wire        pf_l_row_done,

    // [冻结边界 1] 成员 B 右目顺序行预取接口 (clk_vout 域)
    input  wire        pf_r_req,
    input  wire [9:0]  pf_r_row_idx,
    output wire        pf_r_ack,
    output wire        pf_r_pix_valid,
    output wire [15:0] pf_r_pix_rgb565,
    output wire [9:0]  pf_r_pix_col,
    output wire [9:0]  pf_r_pix_row,
    output wire        pf_r_row_done,

    output wire        ddr_init_done
);

    // TODO: 接入 HMSS DDR3 IP、三缓冲控制与读写 AFIFO (物理 DDR3 引脚端口按 IP 扩展)
    assign pf_l_ack        = 1'b0;
    assign pf_l_pix_valid  = 1'b0;
    assign pf_l_pix_rgb565 = 16'd0;
    assign pf_l_pix_col    = 10'd0;
    assign pf_l_pix_row    = 10'd0;
    assign pf_l_row_done   = 1'b0;

    assign pf_r_ack        = 1'b0;
    assign pf_r_pix_valid  = 1'b0;
    assign pf_r_pix_rgb565 = 16'd0;
    assign pf_r_pix_col    = 10'd0;
    assign pf_r_pix_row    = 10'd0;
    assign pf_r_row_done   = 1'b0;

    assign ddr_init_done   = rst_ddr_n;

endmodule
