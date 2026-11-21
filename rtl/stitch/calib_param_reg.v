//==============================================================================
// Module     : calib_param_reg
// Owner      : Member B (Calibration, Warping & Strip Cache)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clocks     : clk_ctrl (50MHz, UART接收) -> clk_vout (49.20MHz, VSYNC 影子锁存)
// Description: 离线标定参数 ROM (上电即用默认值) + UART 热更新接收 + 影子双缓冲。
// TODO [Member B]:
//   1. 维护两套 signed Q12.16 单应逆矩阵默认值 (左目恒等, 右目平移 PANO_W - CAM_W)
//   2. 在 clk_ctrl 域实现 115200bps 8-byte UART 帧接收 ([AA][55][ID][D3..D0][XOR_CRC])
//   3. 收到 0xFF 提交命令后翻转 toggle 信号跨时钟域至 clk_vout 域
//   4. 仅在 scan_frame_sof 脉冲沿一次性将后台参数锁存到工作寄存器组 h_l_* / h_r_*
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module calib_param_reg #(
    parameter [9:0]   CAM_W     = `DEF_CAM_W,
    parameter [10:0]  PANO_W    = `DEF_PANO_W,
    parameter integer CLK_FREQ  = 50_000_000,
    parameter integer BAUD_RATE = 115200
) (
    input  wire        clk_ctrl,
    input  wire        rst_ctrl_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    input  wire        uart_rx,
    input  wire        scan_frame_sof,

    // 左目单应逆矩阵 H_L^-1 (signed 28-bit Q12.16, clk_vout 域)
    output wire signed [`H_COEFF_W-1:0] h_l_00,
    output wire signed [`H_COEFF_W-1:0] h_l_01,
    output wire signed [`H_COEFF_W-1:0] h_l_02,
    output wire signed [`H_COEFF_W-1:0] h_l_10,
    output wire signed [`H_COEFF_W-1:0] h_l_11,
    output wire signed [`H_COEFF_W-1:0] h_l_12,
    output wire signed [`H_COEFF_W-1:0] h_l_20,
    output wire signed [`H_COEFF_W-1:0] h_l_21,
    output wire signed [`H_COEFF_W-1:0] h_l_22,

    // 右目单应逆矩阵 H_R^-1 (signed 28-bit Q12.16, clk_vout 域)
    output wire signed [`H_COEFF_W-1:0] h_r_00,
    output wire signed [`H_COEFF_W-1:0] h_r_01,
    output wire signed [`H_COEFF_W-1:0] h_r_02,
    output wire signed [`H_COEFF_W-1:0] h_r_10,
    output wire signed [`H_COEFF_W-1:0] h_r_11,
    output wire signed [`H_COEFF_W-1:0] h_r_12,
    output wire signed [`H_COEFF_W-1:0] h_r_20,
    output wire signed [`H_COEFF_W-1:0] h_r_21,
    output wire signed [`H_COEFF_W-1:0] h_r_22,

    // 重叠区标称左右边界 (全景 X 坐标, clk_vout 域)
    output wire [10:0] ov_x_start,
    output wire [10:0] ov_x_end,
    output wire        param_updated_led
);

    // TODO: 实现默认参数 ROM + UART 8-byte 解析 + VSYNC 影子切换
    localparam signed [`H_COEFF_W-1:0] Q12_16_ONE  = 28'sd65536;
    localparam signed [`H_COEFF_W-1:0] Q12_16_ZERO = 28'sd0;
    localparam integer RIGHT_SHIFT_INT = (PANO_W > CAM_W) ? (PANO_W - CAM_W) : 0;
    localparam signed [`H_COEFF_W-1:0] DEF_HR_02   = -(RIGHT_SHIFT_INT <<< `H_FRAC_BITS);

    assign h_l_00 = Q12_16_ONE;  assign h_l_01 = Q12_16_ZERO; assign h_l_02 = Q12_16_ZERO;
    assign h_l_10 = Q12_16_ZERO; assign h_l_11 = Q12_16_ONE;  assign h_l_12 = Q12_16_ZERO;
    assign h_l_20 = Q12_16_ZERO; assign h_l_21 = Q12_16_ZERO; assign h_l_22 = Q12_16_ONE;

    assign h_r_00 = Q12_16_ONE;  assign h_r_01 = Q12_16_ZERO; assign h_r_02 = DEF_HR_02;
    assign h_r_10 = Q12_16_ZERO; assign h_r_11 = Q12_16_ONE;  assign h_r_12 = Q12_16_ZERO;
    assign h_r_20 = Q12_16_ZERO; assign h_r_21 = Q12_16_ZERO; assign h_r_22 = Q12_16_ONE;

    assign ov_x_start        = RIGHT_SHIFT_INT[10:0];
    assign ov_x_end          = {1'b0, CAM_W} - 11'd1;
    assign param_updated_led = 1'b0;

endmodule
