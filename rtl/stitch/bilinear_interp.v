//==============================================================================
// Module     : bilinear_interp
// Owner      : Member B (Calibration, Warping & Strip Cache)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Description: 全定点 3 级流水 2x2 双线性插值 (RGB565 -> RGB888, 左右各例化 1 个)。
// TODO [Member B]:
//   1. RGB565 -> RGB888 高位复制扩展 (5'h1F -> 8'hFF, 6'h3F -> 8'hFF)
//   2. 3 级流水: Stage1 水平加权 (16-u_f, u_f) -> Stage2 垂直加权 (+128 四舍五入) -> Stage3 饱和截断
//   3. nbr_valid == 0 时强制清零像素并同步打拍输出 out_vsync..out_pano_y
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module bilinear_interp (
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    input  wire [15:0] nbr_p00,
    input  wire [15:0] nbr_p10,
    input  wire [15:0] nbr_p01,
    input  wire [15:0] nbr_p11,
    input  wire [3:0]  nbr_u_frac,
    input  wire [3:0]  nbr_v_frac,
    input  wire        nbr_valid,

    input  wire        nbr_vsync,
    input  wire        nbr_hsync,
    input  wire        nbr_de,
    input  wire [11:0] nbr_x,
    input  wire [11:0] nbr_y,
    input  wire        nbr_in_pano,
    input  wire [10:0] nbr_pano_x,
    input  wire [9:0]  nbr_pano_y,

    output wire [23:0] out_rgb888,
    output wire        out_valid,
    output wire        out_vsync,
    output wire        out_hsync,
    output wire        out_de,
    output wire [11:0] out_x,
    output wire [11:0] out_y,
    output wire        out_in_pano,
    output wire [10:0] out_pano_x,
    output wire [9:0]  out_pano_y
);

    // TODO: 实现 RGB565->RGB888 扩展与 3 级全定点双线性插值流水线
    assign out_rgb888  = 24'd0;
    assign out_valid   = 1'b0;
    assign out_vsync   = nbr_vsync;
    assign out_hsync   = nbr_hsync;
    assign out_de      = nbr_de;
    assign out_x       = nbr_x;
    assign out_y       = nbr_y;
    assign out_in_pano = nbr_in_pano;
    assign out_pano_x  = nbr_pano_x;
    assign out_pano_y  = nbr_pano_y;

endmodule
