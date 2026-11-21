// hdmi_tx_packer | PGL50H stereo stitching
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
    output reg         hdmi_vsync,
    output reg         hdmi_hsync,
    output reg         hdmi_de,
    output reg  [23:0] hdmi_rgb
);

    wire [1:0] frame_view;
    stitch_frame_setting #(2,23,0) frame_settings(clk_vout,rst_vout_n,osd_vsync,view_mode,frame_view);

    reg prior_valid;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin {hdmi_rgb,hdmi_de,hdmi_vsync,prior_valid}<=0; hdmi_hsync<=1; end
        else begin
            hdmi_de<=osd_de; hdmi_vsync<=osd_vsync; hdmi_hsync<=!osd_hsync;
            prior_valid<=osd_de && osd_valid_mask;
            if (!osd_de) hdmi_rgb<=0;
            else case(frame_view)
                `VIEW_LEFT: hdmi_rgb<=osd_l_rgb;
                `VIEW_RIGHT: hdmi_rgb<=osd_r_rgb;
                `VIEW_DEBUG: hdmi_rgb<=osd_on_seam ? 24'hff3030 :
                             (prior_valid!=osd_valid_mask) ? 24'h00ffc0 : osd_rgb;
                default: hdmi_rgb<=osd_rgb;
            endcase
        end
    end
    stitch_oddr pixel_clock(clk_vout,!rst_vout_n,1'b1,1'b0,hdmi_pclk);
endmodule
