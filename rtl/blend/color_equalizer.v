// color_equalizer | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module color_equalizer (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_color_comp,

    input  wire        warp_vsync,
    input  wire        warp_hsync,
    input  wire        warp_de,
    input  wire [11:0] warp_x,
    input  wire [11:0] warp_y,
    input  wire        warp_in_pano,
    input  wire [10:0] warp_pano_x,
    input  wire [9:0]  warp_pano_y,
    input  wire [23:0] warp_l_rgb,
    input  wire [23:0] warp_r_rgb,
    input  wire        warp_valid_l,
    input  wire        warp_valid_r,
    input  wire        warp_in_ov,

    output wire        eq_vsync,
    output wire        eq_hsync,
    output wire        eq_de,
    output wire [11:0] eq_x,
    output wire [11:0] eq_y,
    output wire        eq_in_pano,
    output wire [10:0] eq_pano_x,
    output wire [9:0]  eq_pano_y,
    output wire [23:0] eq_l_rgb,
    output wire [23:0] eq_r_rgb,
    output wire        eq_valid_l,
    output wire        eq_valid_r,
    output wire        eq_in_ov,
    output reg  [7:0]  stat_luma_diff
);

    wire frame_comp;
    stitch_frame_setting #(1,18,0) frame_settings(clk_vout,rst_vout_n,warp_vsync,en_color_comp,frame_comp);

    function [7:0] luma;
        input [23:0] rgb;
        begin luma=({2'b0,rgb[23:16]}+({2'b0,rgb[15:8]}<<1)+rgb[7:0])>>2; end
    endfunction
    function in_range;
        input [23:0] rgb;
        begin in_range=rgb[23:16]>=10 && rgb[23:16]<=245 && rgb[15:8]>=10 &&
                       rgb[15:8]<=245 && rgb[7:0]>=10 && rgb[7:0]<=245; end
    endfunction
    function [7:0] apply_gain;
        input [7:0] value;
        input [11:0] gain;
        reg [19:0] product;
        begin
            product=value*gain+20'd256;
            apply_gain=|product[19:17] ? 8'hff : product[16:9];
        end
    endfunction
    reg [11:0] gain [0:5], pending [0:5];
    reg [26:0] sums [0:5], frame_sums [0:5];
    reg [26:0] diff_sum,frame_diff;
    reg [19:0] samples,frame_samples;
    wire [47:0] pair_rgb={warp_r_rgb,warp_l_rgb};
    wire [47:0] balanced;
    genvar c;
    generate for(c=0;c<6;c=c+1) begin : channel
        assign balanced[c*8+:8]=frame_comp ? apply_gain(pair_rgb[c*8+:8],gain[c]) : pair_rgb[c*8+:8];
    end endgenerate
    reg [47:0] sample_pair;
    reg [7:0] raw_left,raw_right,adjusted_left,adjusted_right;
    reg sample_valid,sample_vs;
    always @(posedge clk_vout) begin
        sample_pair<=pair_rgb;
        raw_left<=luma(warp_l_rgb); raw_right<=luma(warp_r_rgb);
        adjusted_left<=luma(balanced[23:0]); adjusted_right<=luma(balanced[47:24]);
    end
    always @(posedge clk_vout or negedge rst_vout_n)
        if(!rst_vout_n) begin sample_valid<=0; sample_vs<=0; end
        else begin
            sample_valid<=warp_de && warp_in_ov && in_range(warp_l_rgb) && in_range(warp_r_rgb);
            sample_vs<=warp_vsync;
        end
    wire [7:0] raw_gap=raw_left>=raw_right ? raw_left-raw_right : raw_right-raw_left;
    reg [5:0] inliers;
    reg train_frame;
    reg vs_d;
    reg [2:0] job;
    reg [5:0] steps;
    reg busy;
    reg [35:0] quotient;
    reg [27:0] denominator,remainder;
    wire [28:0] trial={remainder,quotient[35]};
    wire fits=trial>=denominator;
    wire [35:0] next_quotient={quotient[34:0],fits};
    wire [11:0] target=next_quotient<`GAIN_MIN ? `GAIN_MIN :
                       next_quotient>`GAIN_MAX ? `GAIN_MAX : next_quotient[11:0];
    function [11:0] smooth;
        input [11:0] current,wanted;
        reg [11:0] distance,step;
        begin
            distance=wanted>=current ? wanted-current : current-wanted;
            step=distance>128 ? 12'd8 : (distance+13'd15)>>4;
            smooth=wanted>=current ? current+step : current-step;
        end
    endfunction
    reg [27:0] pair_sum;
    always @* begin
        case(job)
            0,3: pair_sum={1'b0,frame_sums[0]}+frame_sums[3];
            1,4: pair_sum={1'b0,frame_sums[1]}+frame_sums[4];
            default: pair_sum={1'b0,frame_sums[2]}+frame_sums[5];
        endcase
    end
    integer i;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {vs_d,job,steps,busy,quotient,denominator,remainder}<=0;
            {samples,frame_samples,diff_sum,frame_diff,stat_luma_diff}<=0;
            {inliers,train_frame}<=0;
            for(i=0;i<6;i=i+1) begin
                sums[i]<=0; frame_sums[i]<=0; gain[i]<=`GAIN_UNITY; pending[i]<=`GAIN_UNITY;
            end
        end else begin
            vs_d<=sample_vs;
            if (sample_vs && !vs_d) begin
                for(i=0;i<6;i=i+1) begin frame_sums[i]<=sums[i]; sums[i]<=0; end
                frame_diff<=diff_sum; frame_samples<=samples; samples<=0; diff_sum<=0;
                train_frame<=inliers[5]; inliers<=0;
                busy<=samples!=0; steps<=0; job<=inliers[5] ? 0 : 6;
            end else begin
                if (sample_valid) begin
                    if(raw_gap<=8'd96) begin
                        if(!inliers[5]) inliers<=inliers+1'b1;
                        for(i=0;i<6;i=i+1) sums[i]<=sums[i]+sample_pair[i*8+:8];
                    end
                    samples<=samples+1'b1;
                    diff_sum<=diff_sum+(adjusted_left>=adjusted_right ? adjusted_left-adjusted_right : adjusted_right-adjusted_left);
                end
                if (busy && steps==0) begin
                    quotient<=job==6 ? frame_diff : {pair_sum,8'd0};
                    if (job==6) denominator<=frame_samples;
                    else denominator<=frame_sums[job];
                    remainder<=0; steps<=36;
                end else if (busy) begin
                    remainder<=fits ? trial-denominator : trial;
                    quotient<=next_quotient; steps<=steps-1'b1;
                    if (steps==1) begin
                        if (job==6) begin
                            stat_luma_diff<=next_quotient[7:0];
                            if(train_frame) for(i=0;i<6;i=i+1) gain[i]<=pending[i];
                            busy<=0;
                        end else begin
                            pending[job]<=smooth(gain[job],target);
                            job<=job+1'b1;
                        end
                    end
                end
            end
        end
    end
    stitch_delay #(100,1) output_stage(clk_vout,rst_vout_n,
        {balanced,warp_valid_l,warp_valid_r,warp_in_ov,warp_vsync, warp_hsync, warp_de, warp_x, warp_y, warp_in_pano, warp_pano_x, warp_pano_y},
        {eq_r_rgb,eq_l_rgb,eq_valid_l,eq_valid_r,eq_in_ov,eq_vsync, eq_hsync, eq_de, eq_x, eq_y, eq_in_pano, eq_pano_x, eq_pano_y});
endmodule
