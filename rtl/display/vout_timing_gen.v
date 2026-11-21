// vout_timing_gen | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module vout_timing_gen #(
    parameter [11:0] H_SYNC  = `DEF_H_SYNC,
    parameter [11:0] H_BP    = `DEF_H_BP,
    parameter [11:0] H_ACT   = `DEF_H_ACT,
    parameter [11:0] H_FP    = `DEF_H_FP,
    parameter [11:0] V_SYNC  = `DEF_V_SYNC,
    parameter [11:0] V_BP    = `DEF_V_BP,
    parameter [11:0] V_ACT   = `DEF_V_ACT,
    parameter [11:0] V_FP    = `DEF_V_FP,
    parameter [10:0] PANO_W  = `DEF_PANO_W,
    parameter [9:0]  PANO_H  = `DEF_PANO_H,
    parameter [11:0] PANO_X0 = `DEF_PANO_X0,
    parameter [11:0] PANO_Y0 = `DEF_PANO_Y0
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    output wire        scan_frame_sof,
    output wire        scan_vsync,
    output wire        scan_hsync,
    output wire        scan_de,
    output wire [11:0] scan_x,
    output wire [11:0] scan_y,
    output wire        scan_in_pano,
    output wire [10:0] scan_pano_x,
    output wire [9:0]  scan_pano_y
);

    localparam H_BEGIN = H_SYNC + H_BP, V_BEGIN = V_SYNC + V_BP;
    localparam H_TOTAL = H_BEGIN + H_ACT + H_FP, V_TOTAL = V_BEGIN + V_ACT + V_FP;
    reg [11:0] hpos, vpos;

    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            hpos <= 0;
            vpos <= 0;
        end else if (hpos == H_TOTAL-1) begin
            hpos <= 0;
            vpos <= (vpos == V_TOTAL-1) ? 12'd0 : vpos + 1'b1;
        end else hpos <= hpos + 1'b1;
    end
    assign scan_frame_sof = rst_vout_n && hpos == 0 && vpos == 0;
    assign scan_hsync = hpos < H_SYNC;
    assign scan_vsync = vpos < V_SYNC;
    assign scan_de = hpos >= H_BEGIN && hpos < H_BEGIN+H_ACT &&
                     vpos >= V_BEGIN && vpos < V_BEGIN+V_ACT;
    assign scan_x = scan_de ? hpos-H_BEGIN : 12'd0;
    assign scan_y = scan_de ? vpos-V_BEGIN : 12'd0;
    assign scan_in_pano = scan_de && scan_x >= PANO_X0 && scan_x < PANO_X0+PANO_W &&
                          scan_y >= PANO_Y0 && scan_y < PANO_Y0+PANO_H;
    assign scan_pano_x = scan_in_pano ? scan_x-PANO_X0 : 11'd0;
    assign scan_pano_y = scan_in_pano ? scan_y-PANO_Y0 : 10'd0;
endmodule
