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
    wire dp=(mode1==`BLEND_DP_NARROW || mode1==`BLEND_TWO_BAND) && ready1;
    wire [12:0] alpha=mode1==`BLEND_HARD ? (posn<center ? 13'd0 : 13'd4096) :
                      dp ? narrow : wide;
    wire sharp_sel_nxt = posn >= (ready1 ? seam_x_cur : center[10:0]);
    reg [8:0] weight;
    reg [23:0] left,right,left_m1,left_m2,right_m1,right_m2;
    reg lv,rv,lv_m1,lv_m2,rv_m1,rv_m2;
    reg two_band,sharp_sel;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {left,right,left_m1,left_m2,right_m1,right_m2}<=0;
            {lv,rv,lv_m1,lv_m2,rv_m1,rv_m2,weight,two_band,sharp_sel}<=0;
        end else begin
            left<=l_rgb; right<=r_rgb; lv<=lv1; rv<=rv1; weight<=alpha[12:4];
            left_m1<=left; left_m2<=left_m1; lv_m1<=lv; lv_m2<=lv_m1;
            right_m1<=right; right_m2<=right_m1; rv_m1<=rv; rv_m2<=rv_m1;
            two_band<=(mode1==`BLEND_TWO_BAND);
            sharp_sel<=sharp_sel_nxt;
        end
    end
    // Zero-extra-latency symmetric 5-tap [1,2,2,2,1]/8 horizontal low-pass
    // filter using existing pipeline taps (eq=x+2, l_rgb=x+1, left=x, m1=x-1, m2=x-2).
    wire [23:0] lp1 = lv1 ? l_rgb : left;
    wire [23:0] lp2 = (lv1 && eq_valid_l) ? eq_l_rgb : lp1;
    wire [23:0] lm1 = lv_m1 ? left_m1 : left;
    wire [23:0] lm2 = (lv_m1 && lv_m2) ? left_m2 : lm1;
    wire [23:0] rp1 = rv1 ? r_rgb : right;
    wire [23:0] rp2 = (rv1 && eq_valid_r) ? eq_r_rgb : rp1;
    wire [23:0] rm1 = rv_m1 ? right_m1 : right;
    wire [23:0] rm2 = (rv_m1 && rv_m2) ? right_m2 : rm1;
    function [7:0] low5;
        input [7:0] p_m2,p_m1,p_0,p_p1,p_p2;
        reg [10:0] sum;
        begin
            sum={3'b0,p_m2}+{2'b0,p_m1,1'b0}+{2'b0,p_0,1'b0}+{2'b0,p_p1,1'b0}+{3'b0,p_p2}+11'd4;
            low5=sum[10:3];
        end
    endfunction
    function [7:0] recon_u8;
        input [7:0] low_mix,orig,low_orig,left_c,right_c;
        reg signed [9:0] high_band,total,lo_lim,hi_lim;
        reg [7:0] lo_u8,hi_u8;
        begin
            high_band=$signed({2'b0,orig})-$signed({2'b0,low_orig});
            total=$signed({2'b0,low_mix})+high_band;
            lo_u8=left_c<=right_c ? left_c : right_c;
            hi_u8=left_c>=right_c ? left_c : right_c;
            lo_lim=$signed({2'b0,lo_u8});
            hi_lim=$signed({2'b0,hi_u8});
            recon_u8=total<lo_lim ? lo_u8 : total>hi_lim ? hi_u8 : total[7:0];
        end
    endfunction
    wire [23:0] low_l = {low5(lm2[23:16],lm1[23:16],left[23:16],lp1[23:16],lp2[23:16]),
                         low5(lm2[15:8],lm1[15:8],left[15:8],lp1[15:8],lp2[15:8]),
                         low5(lm2[7:0],lm1[7:0],left[7:0],lp1[7:0],lp2[7:0])};
    wire [23:0] low_r = {low5(rm2[23:16],rm1[23:16],right[23:16],rp1[23:16],rp2[23:16]),
                         low5(rm2[15:8],rm1[15:8],right[15:8],rp1[15:8],rp2[15:8]),
                         low5(rm2[7:0],rm1[7:0],right[7:0],rp1[7:0],rp2[7:0])};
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
    wire [23:0] mix_a = two_band ? low_l : left;
    wire [23:0] mix_b = two_band ? low_r : right;
    wire [23:0] base_mix = {mix(mix_a[23:16],mix_b[23:16],weight),
                            mix(mix_a[15:8],mix_b[15:8],weight),mix(mix_a[7:0],mix_b[7:0],weight)};
    wire [23:0] high_orig = sharp_sel ? right : left;
    wire [23:0] high_low  = sharp_sel ? low_r : low_l;
    wire [23:0] tb_mix = {recon_u8(base_mix[23:16],high_orig[23:16],high_low[23:16],left[23:16],right[23:16]),
                          recon_u8(base_mix[15:8],high_orig[15:8],high_low[15:8],left[15:8],right[15:8]),
                          recon_u8(base_mix[7:0],high_orig[7:0],high_low[7:0],left[7:0],right[7:0])};
    wire [23:0] mixed = two_band ? tb_mix : base_mix;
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
