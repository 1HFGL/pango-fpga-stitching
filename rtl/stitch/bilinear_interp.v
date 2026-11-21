// bilinear_interp | PGL50H stereo stitching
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

    function [23:0] expand565;
        input [15:0] p;
        begin
            expand565 = {p[15:11],p[15:13],p[10:5],p[10:9],p[4:0],p[4:2]};
        end
    endfunction
    wire [23:0] a = expand565(nbr_p00), b = expand565(nbr_p10);
    wire [23:0] c = expand565(nbr_p01), d = expand565(nbr_p11);
    reg [3:0] fy;
    wire valid_s2;
    wire [48:0] side_s2;
    stitch_delay #(50,2) control(clk_vout,rst_vout_n,
        {nbr_valid,nbr_vsync, nbr_hsync, nbr_de, nbr_x, nbr_y, nbr_in_pano, nbr_pano_x, nbr_pano_y},
        {valid_s2,side_s2});
    stitch_delay #(50,1) output_control(clk_vout,rst_vout_n,
        {valid_s2,side_s2},{out_valid,out_vsync, out_hsync, out_de, out_x, out_y, out_in_pano, out_pano_x, out_pano_y});
    always @(posedge clk_vout) fy <= nbr_v_frac;
    function [11:0] horizontal;
        input [7:0] first,second;
        input [3:0] fraction;
        reg signed [8:0] difference;
        reg signed [13:0] product;
        begin
            difference=$signed({1'b0,second})-$signed({1'b0,first});
            product=difference*$signed({1'b0,fraction});
            horizontal={first,4'b0}+product;
        end
    endfunction
    genvar k;
    generate for (k=0;k<3;k=k+1) begin : channel
        reg [11:0] upper, lower;
        reg [15:0] rounded;
        reg [7:0] value;
        wire signed [12:0] difference=$signed({1'b0,lower})-$signed({1'b0,upper});
        wire signed [17:0] adjustment=difference*$signed({1'b0,fy});
        always @(posedge clk_vout) begin
            upper <= horizontal(a[k*8+:8],b[k*8+:8],nbr_u_frac);
            lower <= horizontal(c[k*8+:8],d[k*8+:8],nbr_u_frac);
            rounded <= {upper,4'b0} + adjustment + 16'd128;
        end
        always @(posedge clk_vout or negedge rst_vout_n)
            if (!rst_vout_n) value <= 0;
            else value <= valid_s2 ? rounded[15:8] : 8'd0;
        assign out_rgb888[k*8+:8] = value;
    end endgenerate
endmodule
