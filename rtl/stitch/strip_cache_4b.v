//==============================================================================
// Module     : strip_cache_4b
// Owner      : Member B (Calibration, Warping & Strip Cache)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_vout (49.20MHz, 60.1Hz)
// Description: 单目 32 行 4-Bank 奇偶切分 BRAM 滑动行缓存 (左右目各例化 1 个)。
// TODO [Member B]:
//   1. 实现顺序行预取调度器: scan_frame_sof 后开始超前预取，保证目标源行始终在窗内
//   2. 按 {row[0], col[0]} 切分 4 个独立双口 BRAM (PGL50H 单路约占 20 块 18Kb BRAM)
//   3. 单周期无冲突读取 4-Bank，第二拍按 (v[0], u[0]) 交叉映射为标准 P00/P10/P01/P11
//   4. 随路同步打拍传递 nbr_vsync/hsync/de/x/y/in_pano/pano_x/pano_y (保持 2 拍对齐)
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module strip_cache_4b #(
    parameter [9:0]   CAM_W          = `DEF_CAM_W,
    parameter [9:0]   CAM_H          = `DEF_CAM_H,
    parameter integer WIN_ROWS       = `STRIP_WIN_ROWS,
    parameter integer PREFETCH_AHEAD = 12
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        scan_frame_sof,

    // [冻结边界 1] 与成员 A ddr3_frame_hub 的顺序行预取接口
    output wire        pf_req,
    output wire [9:0]  pf_row_idx,
    input  wire        pf_ack,
    input  wire        pf_pix_valid,
    input  wire [15:0] pf_pix_rgb565,
    input  wire [9:0]  pf_pix_col,
    input  wire [9:0]  pf_pix_row,
    input  wire        pf_row_done,

    // 来自 warp_coord_gen 的读坐标 (Q12.4) 与随路时序
    input  wire signed [`COORD_W-1:0] coord_u,
    input  wire signed [`COORD_W-1:0] coord_v,
    input  wire                       coord_valid,
    input  wire                       coord_vsync,
    input  wire                       coord_hsync,
    input  wire                       coord_de,
    input  wire [11:0]                coord_x,
    input  wire [11:0]                coord_y,
    input  wire                       coord_in_pano,
    input  wire [10:0]                coord_pano_x,
    input  wire [9:0]                 coord_pano_y,

    // 输出至 bilinear_interp 的 2x2 邻域像素 (RGB565) 与小数权重
    output wire [15:0] nbr_p00,
    output wire [15:0] nbr_p10,
    output wire [15:0] nbr_p01,
    output wire [15:0] nbr_p11,
    output wire [3:0]  nbr_u_frac,
    output wire [3:0]  nbr_v_frac,
    output wire        nbr_valid,

    // 随路同步时序 (与 nbr_* 同拍对齐)
    output wire        nbr_vsync,
    output wire        nbr_hsync,
    output wire        nbr_de,
    output wire [11:0] nbr_x,
    output wire [11:0] nbr_y,
    output wire        nbr_in_pano,
    output wire [10:0] nbr_pano_x,
    output wire [9:0]  nbr_pano_y
);

    // TODO: 实现顺序行预取请求调度、4-Bank 双口 BRAM 写入与单周期 2x2 邻域读取
    assign pf_req      = 1'b0;
    assign pf_row_idx  = 10'd0;

    assign nbr_p00     = 16'd0;
    assign nbr_p10     = 16'd0;
    assign nbr_p01     = 16'd0;
    assign nbr_p11     = 16'd0;
    assign nbr_u_frac  = 4'd0;
    assign nbr_v_frac  = 4'd0;
    assign nbr_valid   = 1'b0;

    assign nbr_vsync   = coord_vsync;
    assign nbr_hsync   = coord_hsync;
    assign nbr_de      = coord_de;
    assign nbr_x       = coord_x;
    assign nbr_y       = coord_y;
    assign nbr_in_pano = coord_in_pano;
    assign nbr_pano_x  = coord_pano_x;
    assign nbr_pano_y  = coord_pano_y;

endmodule
