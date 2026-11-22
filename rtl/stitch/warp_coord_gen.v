// warp_coord_gen | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module warp_coord_gen #(
    parameter [10:0] PANO_W = `DEF_PANO_W,
    parameter [9:0] CAM_W = `DEF_CAM_W,
    parameter [9:0] CAM_H = `DEF_CAM_H
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire [1:0]  view_mode,

    // 来自成员 C vout_timing_gen 的扫描基准
    input  wire        scan_vsync,
    input  wire        scan_hsync,
    input  wire        scan_de,
    input  wire [11:0] scan_x,
    input  wire [11:0] scan_y,
    input  wire        scan_in_pano,
    input  wire [10:0] scan_pano_x,
    input  wire [9:0]  scan_pano_y,

    // 来自 calib_param_reg 的单应逆矩阵 (signed Q12.16)
    input  wire signed [`H_COEFF_W-1:0] h_l_00, h_l_01, h_l_02,
    input  wire signed [`H_COEFF_W-1:0] h_l_10, h_l_11, h_l_12,
    input  wire signed [`H_COEFF_W-1:0] h_l_20, h_l_21, h_l_22,
    input  wire signed [`H_COEFF_W-1:0] h_r_00, h_r_01, h_r_02,
    input  wire signed [`H_COEFF_W-1:0] h_r_10, h_r_11, h_r_12,
    input  wire signed [`H_COEFF_W-1:0] h_r_20, h_r_21, h_r_22,

    // 输出到左右 strip_cache_4b 的源坐标 (signed Q12.4) 与有效掩码
    output wire signed [`COORD_W-1:0] coord_u_l,
    output wire signed [`COORD_W-1:0] coord_v_l,
    output wire                       coord_valid_l,
    output wire signed [`COORD_W-1:0] coord_u_r,
    output wire signed [`COORD_W-1:0] coord_v_r,
    output wire                       coord_valid_r,

    // 随路同步传递的扫描时序 (与 coord_* 同拍对齐)
    output wire        coord_vsync,
    output wire        coord_hsync,
    output wire        coord_de,
    output wire [11:0] coord_x,
    output wire [11:0] coord_y,
    output wire        coord_in_pano,
    output wire [10:0] coord_pano_x,
    output wire [9:0]  coord_pano_y
);

    wire [1:0] frame_view;
    stitch_frame_setting #(2,0,0) frame_settings(clk_vout,rst_vout_n,scan_vsync,view_mode,frame_view);

    // Each eye has its own projective denominator. One reciprocal of their
    // normalized product serves both, including when the two bottom rows differ.
    wire [17:0] mant_l;
    wire [17:0] inv_l;
    wire signed [15:0] u_l, v_l;
    wire valid_l;
    stitch_project_eye #(CAM_W,CAM_H) eye_l (
        clk_vout,rst_vout_n,scan_in_pano,scan_pano_x,scan_pano_y,
        h_l_00,h_l_01,h_l_02,
        h_l_10,h_l_11,h_l_12,
        h_l_20,h_l_21,h_l_22,
        mant_l,inv_l,u_l,v_l,valid_l);
    wire [17:0] mant_r;
    wire [17:0] inv_r;
    wire signed [15:0] u_r, v_r;
    wire valid_r;
    stitch_project_eye #(CAM_W,CAM_H) eye_r (
        clk_vout,rst_vout_n,scan_in_pano,scan_pano_x,scan_pano_y,
        h_r_00,h_r_01,h_r_02,
        h_r_10,h_r_11,h_r_12,
        h_r_20,h_r_21,h_r_22,
        mant_r,inv_r,u_r,v_r,valid_r);
    stitch_recip_pair reciprocal(clk_vout,mant_l,mant_r,inv_l,inv_r);
    localparam CENTER = (PANO_W-CAM_W)/2;
    wire native_l = frame_view == `VIEW_LEFT, native_r = frame_view == `VIEW_RIGHT;
    wire inside_raw = scan_in_pano && scan_pano_x >= CENTER &&
                      scan_pano_x < CENTER+CAM_W && scan_pano_y < CAM_H;
    wire [15:0] raw_u = (scan_pano_x-CENTER) << 4, raw_v = {2'b0,scan_pano_y,4'b0};
    wire use_l,use_r,raw_valid;
    wire [15:0] ru,rv;
    stitch_delay #(84,13) control(clk_vout,rst_vout_n,
        {native_l,native_r,inside_raw,raw_u,raw_v,scan_vsync, scan_hsync, scan_de, scan_x, scan_y, scan_in_pano, scan_pano_x, scan_pano_y},
        {use_l,use_r,raw_valid,ru,rv,coord_vsync, coord_hsync, coord_de, coord_x, coord_y, coord_in_pano, coord_pano_x, coord_pano_y});
    assign coord_valid_l = coord_in_pano && (use_l || use_r ? use_l && raw_valid : valid_l);
    assign coord_valid_r = coord_in_pano && (use_l || use_r ? use_r && raw_valid : valid_r);
    assign coord_u_l = !coord_valid_l ? 16'sd0 : use_l ? ru : u_l;
    assign coord_v_l = !coord_valid_l ? 16'sd0 : use_l ? rv : v_l;
    assign coord_u_r = !coord_valid_r ? 16'sd0 : use_r ? ru : u_r;
    assign coord_v_r = !coord_valid_r ? 16'sd0 : use_r ? rv : v_r;
endmodule

// Q1.17 normalization keeps each reciprocal multiply within one 18x18 APM.
// Inverting the product serves two independent homographies every pixel clock.
module stitch_recip_pair(input wire clk,input wire [17:0] ml,mr,output reg [17:0] il,ir);
    reg [35:0] pair_product;
    wire [17:0] normalized=pair_product[35] ? pair_product[35:18] : pair_product[34:17];
    reg [17:0] a,seed,seed_d,correction,inverse;
    reg [2:0] extra_shift;
    reg [17:0] left [0:3],right [0:3];
    wire [17:0] seeds [0:255];
    genvar k;
    generate for(k=0;k<256;k=k+1) begin : reciprocal_rom
        localparam [17:0] ENTRY=(67108864+((513+2*k)>>1))/(513+2*k);
        assign seeds[k]=ENTRY;
    end endgenerate
    wire [35:0] ax=a*seed,refined=seed_d*correction;
    wire [35:0] left_inv=inverse*right[3],right_inv=inverse*left[3];
    integer i;
    always @(posedge clk) begin
        pair_product<=ml*mr; left[0]<=ml; right[0]<=mr;
        for(i=1;i<4;i=i+1) begin left[i]<=left[i-1]; right[i]<=right[i-1]; end
        a<=normalized; seed<=seeds[normalized[16:9]];
        extra_shift<={extra_shift[1:0],pair_product[35]};
        correction<=19'd262144-((ax+36'd65536)>>17); seed_d<=seed;
        inverse<=(refined+36'd65536)>>17;
        il<=extra_shift[2] ? (left_inv+36'd131072)>>18 : (left_inv+36'd65536)>>17;
        ir<=extra_shift[2] ? (right_inv+36'd131072)>>18 : (right_inv+36'd65536)>>17;
    end
endmodule

module stitch_project_eye #(parameter CAM_W=640,CAM_H=480)(
    input wire clk,rst_n,active,input wire [10:0] x,input wire [9:0] y,
    input wire signed [27:0] h00,h01,h02,h10,h11,h12,h20,h21,h22,
    output reg [17:0] mantissa,input wire [17:0] inv_mantissa,
    output reg signed [15:0] u,v,output reg valid
);
    // SOF-latched coefficients and raster order allow both axes to use
    // finite differences. A new frame always starts with y=0, even in preview.
    reg signed [39:0] nx,ny,d,base_x,base_y,base_d;
    wire signed [39:0] first_x=y==0 ? $signed(h02) : base_x+$signed(h01);
    wire signed [39:0] first_y=y==0 ? $signed(h12) : base_y+$signed(h11);
    wire signed [39:0] first_d=y==0 ? $signed(h22) : base_d+$signed(h21);
    always @(posedge clk) if(active) begin
        if(x==0) begin
            base_x<=first_x; base_y<=first_y; base_d<=first_d;
            nx<=first_x; ny<=first_y; d<=first_d;
        end else begin nx<=nx+h00; ny<=ny+h10; d<=d+h20; end
    end
    reg [39:0] ax,ay,ad;
    reg right_sign;
    always @(posedge clk) begin
        ax<=nx[39] ? -nx : nx; ay<=ny[39] ? -ny : ny; ad<=d[39] ? -d : d;
        right_sign<=d!=0 && (nx==0 || nx[39]==d[39]) && (ny==0 || ny[39]==d[39]);
    end
    function [5:0] priority_bit;
        input [39:0] word;
        integer bit_no;
        begin
            priority_bit=0;
            for(bit_no=0;bit_no<40;bit_no=bit_no+1)
                if(word[bit_no]) priority_bit=bit_no;
        end
    endfunction
    reg [5:0] exponent;
    reg [39:0] ax3,ay3,d3;
    reg good3;
    always @(posedge clk) begin
        exponent<=priority_bit(ad); ax3<=ax; ay3<=ay; d3<=ad;
        good3<=right_sign && (ax>>10)<ad && (ay>>10)<ad;
    end
    wire [39:0] normalized=d3<<(39-exponent);
    reg [17:0] scaled_x,scaled_y;
    reg [39:0] ax4,ay4,d4;
    reg good4;
    always @(posedge clk) begin
        mantissa<=d3==0 ? 18'h20000 : normalized[39:22];
        scaled_x<={ax3,7'd0}>>exponent; scaled_y<={ay3,7'd0}>>exponent;
        ax4<=ax3; ay4<=ay3; d4<=d3; good4<=good3;
    end
    wire [17:0] sx,sy;
    stitch_delay #(36,5) numerators(clk,rst_n,{scaled_x,scaled_y},{sx,sy});
    wire [35:0] prod_x=sx*inv_mantissa,prod_y=sy*inv_mantissa;
    reg [14:0] qx,qy;
    always @(posedge clk) begin qx<=prod_x>>20; qy<=prod_y>>20; end
    wire [39:0] ax10,ay10,d10;
    wire good10;
    stitch_delay #(121,6) exact_values(clk,rst_n,{good4,ax4,ay4,d4},{good10,ax10,ay10,d10});
    reg [54:0] px,py;
    reg [43:0] tx,ty;
    reg [39:0] d11,d12;
    reg [14:0] x11,y11,x12,y12;
    reg good11,good12;
    reg signed [55:0] rx,ry;
    always @(posedge clk) begin
        px<=qx*d10; py<=qy*d10; tx<={ax10,4'd0}; ty<={ay10,4'd0};
        d11<=d10; x11<=qx; y11<=qy; good11<=good10;
        rx<=$signed({12'd0,tx})-$signed({1'b0,px});
        ry<=$signed({12'd0,ty})-$signed({1'b0,py});
        d12<=d11; x12<=x11; y12<=y11; good12<=good11;
    end
    function [14:0] corrected;
        input [14:0] q;
        input signed [55:0] residual;
        input [39:0] den;
        reg signed [55:0] unit_d;
        begin
            unit_d=$signed({16'd0,den});
            if(residual < -unit_d) corrected=q-2'd2;
            else if(residual<0) corrected=q-1'b1;
            else if(residual>=(unit_d<<<1)) corrected=q+2'd2;
            else if(residual>=unit_d) corrected=q+1'b1;
            else corrected=q;
        end
    endfunction
    wire [14:0] fx=corrected(x12,rx,d12),fy=corrected(y12,ry,d12);
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin u<=0; v<=0; valid<=0; end
        else begin
            u<={1'b0,fx}; v<={1'b0,fy};
            valid<=good12 && fx<(CAM_W-1)*16 && fy<(CAM_H-1)*16;
        end
    end
endmodule
