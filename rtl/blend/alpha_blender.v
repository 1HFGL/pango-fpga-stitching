// alpha_blender | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module alpha_blender (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire [1:0]  blend_mode,

    input  wire [10:0] ov_x_start,
    input  wire [10:0] ov_x_end,
    input  wire [10:0] seam_x_cur,
    input  wire        seam_ready,

    input  wire        eq_vsync,
    input  wire        eq_hsync,
    input  wire        eq_de,
    input  wire [11:0] eq_x,
    input  wire [11:0] eq_y,
    input  wire        eq_in_pano,
    input  wire [10:0] eq_pano_x,
    input  wire [9:0]  eq_pano_y,
    input  wire [23:0] eq_l_rgb,
    input  wire [23:0] eq_r_rgb,
    input  wire        eq_valid_l,
    input  wire        eq_valid_r,
    input  wire        eq_in_ov,

    output wire [9:0]  seam_rd_y,
    output wire        blend_vsync,
    output wire        blend_hsync,
    output wire        blend_de,
    output wire [11:0] blend_x,
    output wire [11:0] blend_y,
    output wire        blend_in_pano,
    output wire [10:0] blend_pano_x,
    output wire [9:0]  blend_pano_y,
    output reg  [23:0] blend_rgb,
    output reg  [23:0] blend_l_rgb,
    output reg  [23:0] blend_r_rgb,
    output wire        blend_valid_mask,
    output wire        blend_on_seam,
    output wire        blend_dp_used
);

    wire [1:0] frame_blend;
    stitch_frame_setting #(2,19,2) frame_settings(clk_vout,rst_vout_n,eq_vsync,blend_mode,frame_blend);

    assign seam_rd_y=eq_pano_y;
    wire [11:0] span=ov_x_end>ov_x_start ? ov_x_end-ov_x_start : 1;
    reg [11:0] divisor,remainder;
    reg [24:0] quotient,slope;
    reg [4:0] steps;
    wire [12:0] trial={remainder,quotient[24]};
    wire fits=trial>=divisor;
    wire [24:0] next_quotient={quotient[23:0],fits};
    // Calibration changes on SOF. Compute a full-width reciprocal in 25
    // blanking clocks, before any overlap pixels. No per-pixel divider or ROM wrap.
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin divisor<=0; remainder<=0; quotient<=0; slope<=0; steps<=0; end
        else if(divisor!=span) begin
            divisor<=span; remainder<=0; quotient<=25'h1000000; steps<=25;
        end else if(steps!=0) begin
            remainder<=fits ? trial-divisor : trial; quotient<=next_quotient; steps<=steps-1'b1;
            if(steps==1) slope<=next_quotient;
        end
    end
    // Match the seam RAM's synchronous read. The product and the Q12
    // remainder correction use separate pipeline stages.
    wire [10:0] offset=eq_pano_x-ov_x_start;
    reg [35:0] scaled_product;
    always @(posedge clk_vout) scaled_product<=offset*slope;
    wire [10:0] posn,first_x,last_x;
    wire [23:0] l_rgb,r_rgb;
    wire lv1,rv1,ov1,ready1;
    wire [1:0] mode1;
    stitch_delay #(87,1) pixel(clk_vout,rst_vout_n,
        {eq_pano_x,ov_x_start,ov_x_end,eq_l_rgb,eq_r_rgb,eq_valid_l,eq_valid_r,eq_in_ov,seam_ready,frame_blend},
        {posn,first_x,last_x,l_rgb,r_rgb,lv1,rv1,ov1,ready1,mode1});
    wire [11:0] center=({1'b0,first_x}+last_x)>>1;
    wire [11:0] distance_x=posn-first_x;
    wire [11:0] length_x=last_x-first_x;
    wire [12:0] estimate=scaled_product>>12;
    wire [24:0] next_threshold=(estimate+13'd1)*length_x;
    wire [23:0] target={distance_x,12'd0};
    wire [12:0] wide=posn<=first_x ? 13'd0 : posn>=last_x ? 13'd4096 :
                     estimate+(next_threshold<=target);
    wire [12:0] shifted={2'd0,posn}+13'd16;
    wire [12:0] narrow=shifted<=seam_x_cur ? 13'd0 :
                       shifted>=seam_x_cur+13'd32 ? 13'd4096 : (shifted-seam_x_cur)<<7;
    wire dp=mode1==`BLEND_DP_NARROW && ready1;
    wire [12:0] alpha=mode1==`BLEND_HARD ? (posn<center ? 13'd0 : 13'd4096) :
                      dp ? narrow : wide;
    reg [8:0] weight;
    reg [23:0] left,right;
    reg lv,rv;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin {left,right,lv,rv,weight}<=0; end
        else begin
            left<=l_rgb; right<=r_rgb; lv<=lv1; rv<=rv1; weight<=alpha[12:4];
        end
    end
    function [7:0] mix;
        input [7:0] a,b;
        input [8:0] w;
        reg signed [8:0] delta;
        reg signed [18:0] product,total;
        begin
            delta=$signed({1'b0,b})-$signed({1'b0,a});
            product=delta*$signed({1'b0,w});
            total=$signed({1'b0,a,8'd0})+product+19'sd128;
            mix=total[15:8];
        end
    endfunction
    wire [23:0] mixed = {mix(left[23:16],right[23:16],weight),
                         mix(left[15:8],right[15:8],weight),mix(left[7:0],right[7:0],weight)};
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin {blend_rgb,blend_l_rgb,blend_r_rgb}<=0; end
        else begin
            blend_l_rgb <= lv ? left : `BG_FILL_RGB;
            blend_r_rgb <= rv ? right : `BG_FILL_RGB;
            blend_rgb <= lv && rv ? mixed : lv ? left : rv ? right : `BG_FILL_RGB;
        end
    end
    wire [48:0] side_q;
    stitch_delay #(49,1) side_input(clk_vout,rst_vout_n,
        {eq_vsync,eq_hsync,eq_de,eq_x,eq_y,eq_in_pano,eq_pano_x,eq_pano_y},side_q);
    stitch_delay #(52,2) control(clk_vout,rst_vout_n,
        {dp && ov1 && lv1 && rv1,lv1|rv1,ov1 && posn==(dp ? {1'b0,seam_x_cur} : center),side_q},
        {blend_dp_used,blend_valid_mask,blend_on_seam,blend_vsync,blend_hsync,blend_de,blend_x,blend_y,blend_in_pano,blend_pano_x,blend_pano_y});
endmodule
