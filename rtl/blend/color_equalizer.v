// color_equalizer | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module color_equalizer #(
    parameter integer OPT_CTRL_EN = 0
) (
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
    output reg  [7:0]  stat_luma_diff,
    input  wire        wb_cal_trigger,
    input  wire        wb_reset_toggle,
    output reg         wb_req_toggle,
    output reg  [11:0] wb_r_gain,
    output reg  [10:0] wb_b_gain,

    // Lab-only optical WB shadow sync & per-channel gain override (clk_vout, gated by OPT_CTRL_EN)
    input  wire        opt_wb_sync_pulse,
    input  wire [11:0] opt_wb_r_val,
    input  wire [10:0] opt_wb_b_val,
    input  wire [5:0]  opt_color_ovr_mask,
    input  wire [71:0] opt_color_ovr_gain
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
        // pair_rgb packs {R_R, R_G, R_B, L_R, L_G, L_B}; optical ch 0/1/2 = R/G/B per eye.
        localparam integer OPT_IDX = (c < 3) ? (2 - c) : (8 - c);
        wire ch_ovr = (OPT_CTRL_EN != 0) && opt_color_ovr_mask[OPT_IDX];
        wire [11:0] ch_gain = ch_ovr ? opt_color_ovr_gain[OPT_IDX*12 +: 12] : gain[c];
        assign balanced[c*8+:8]=(ch_ovr || frame_comp) ? apply_gain(pair_rgb[c*8+:8],ch_gain) : pair_rgb[c*8+:8];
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
    reg [3:0] job;
    reg [5:0] steps;
    reg busy;
    reg [1:0] wb_delay;
    reg wb_run, wb_arm, wb_rst_d;
    reg [11:0] wb_r_next;
    reg [35:0] quotient;
    reg [27:0] denominator,remainder;
    wire [28:0] trial={remainder,quotient[35]};
    wire fits=trial>=denominator;
    wire [35:0] next_quotient={quotient[34:0],fits};
    wire [11:0] target=next_quotient<`GAIN_MIN ? `GAIN_MIN :
                       next_quotient>`GAIN_MAX ? `GAIN_MAX : next_quotient[11:0];
    localparam [11:0] WB_R_MIN  = 12'h460;
    localparam [11:0] WB_R_MAX  = 12'h820;
    localparam [10:0] WB_B_MIN  = 11'h300;
    localparam [10:0] WB_B_MAX  = 11'h5E0;
    localparam [11:0] WB_R_INIT = 12'h528;
    localparam [10:0] WB_B_INIT = 11'h485;
    wire [11:0] wb_lo = (job == 4'd7) ? WB_R_MIN : {1'b0, WB_B_MIN};
    wire [11:0] wb_hi = (job == 4'd7) ? WB_R_MAX : {1'b0, WB_B_MAX};
    wire [11:0] wb_clamped = next_quotient < {24'd0, wb_lo} ? wb_lo :
                             next_quotient > {24'd0, wb_hi} ? wb_hi :
                             next_quotient[11:0];
    function [11:0] smooth;
        input [11:0] current,wanted;
        reg [11:0] distance,step;
        begin
            distance=wanted>=current ? wanted-current : current-wanted;
            step=distance>128 ? 12'd8 : (distance+13'd15)>>4;
            smooth=wanted>=current ? current+step : current-step;
        end
    endfunction
    wire [27:0] sum_b = {1'b0,frame_sums[0]} + {1'b0,frame_sums[3]};
    wire [27:0] sum_g = {1'b0,frame_sums[1]} + {1'b0,frame_sums[4]};
    wire [27:0] sum_r = {1'b0,frame_sums[2]} + {1'b0,frame_sums[5]};
    // Illuminant-cone neutrality guard: require all three channels >= 8192 and within 2:1 of each other
    // so strongly monochromatic colored walls/tables never poison sensor WB.
    wire wb_cone_ok = ({1'b0,sum_g} <= {sum_r,1'b0}) && ({1'b0,sum_r} <= {sum_g,1'b0}) &&
                      ({1'b0,sum_g} <= {sum_b,1'b0}) && ({1'b0,sum_b} <= {sum_g,1'b0}) &&
                      ({1'b0,sum_r} <= {sum_b,1'b0}) && ({1'b0,sum_b} <= {sum_r,1'b0});
    wire wb_sums_ok = (sum_r >= 28'd8192) && (sum_g >= 28'd8192) && (sum_b >= 28'd8192) && wb_cone_ok;
    // Single-pass Gray-World update leverages OV5640's ~2.2 gamma for natural ~0.45x
    // monotone convergence without overshoot while sharing one 12x24 multiplier.
    wire [11:0] wb_mul_gain = (job == 4'd7) ? wb_r_gain : {1'b0, wb_b_gain};
    wire [35:0] wb_num = wb_mul_gain * sum_g[27:4];
    wire wb_reset_evt = (wb_rst_d != wb_reset_toggle);
    wire opt_wb_sync  = (OPT_CTRL_EN != 0) && opt_wb_sync_pulse;
    wire wb_arm_block = (OPT_CTRL_EN != 0) && (wb_reset_evt || opt_wb_sync);
    reg [27:0] pair_sum;
    always @* begin
        case(job)
            4'd0,4'd3: pair_sum=sum_b;
            4'd1,4'd4: pair_sum=sum_g;
            default: pair_sum=sum_r;
        endcase
    end
    integer i;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {vs_d,job,steps,busy,quotient,denominator,remainder}<=0;
            {samples,frame_samples,diff_sum,frame_diff,stat_luma_diff}<=0;
            {inliers,train_frame,wb_delay,wb_run,wb_arm,wb_rst_d,wb_req_toggle}<=0;
            wb_r_gain<=WB_R_INIT; wb_b_gain<=WB_B_INIT; wb_r_next<=WB_R_INIT;
            for(i=0;i<6;i=i+1) begin
                sums[i]<=0; frame_sums[i]<=0; gain[i]<=`GAIN_UNITY; pending[i]<=`GAIN_UNITY;
            end
        end else begin
            vs_d<=sample_vs;
            wb_rst_d<=wb_reset_toggle;
            // Stagger wb_req_toggle by 1 clk_vout cycle after wb_r_gain/wb_b_gain settle.
            // In lab mode, suppress toggle if wb_reset_evt or opt_wb_sync updates gains on the same edge.
            if (wb_arm && !wb_arm_block) begin
                wb_req_toggle<=!wb_req_toggle;
            end
            if (wb_arm || wb_arm_block) begin
                wb_arm<=1'b0;
            end
            if (wb_reset_evt) begin
                wb_delay<=2'd0;
                wb_run<=1'b0;
                // In lab mode, unconditionally re-flush all 7 factory WB registers so recovery
                // works even after a partial NACK'd 0x41 manual WB transaction left sensor state dirty.
                if ((OPT_CTRL_EN != 0) || wb_r_gain != WB_R_INIT || wb_b_gain != WB_B_INIT) begin
                    wb_r_gain<=WB_R_INIT;
                    wb_b_gain<=WB_B_INIT;
                    wb_arm<=1'b1;
                end
            end else if (opt_wb_sync) begin
                wb_delay<=2'd0;
                wb_run<=1'b0;
                wb_r_gain<=opt_wb_r_val;
                wb_b_gain<=opt_wb_b_val;
            end else if (wb_cal_trigger) begin
                // Delay AWB measurement by 1 full frame so the just-finishing PENDING
                // trial frame is skipped and only the post-commit live overlap is used.
                wb_delay<=2'd2;
            end
            if (sample_vs && !vs_d) begin
                for(i=0;i<6;i=i+1) begin frame_sums[i]<=sums[i]; sums[i]<=0; end
                frame_diff<=diff_sum; frame_samples<=samples; samples<=0; diff_sum<=0;
                train_frame<=inliers[5]; inliers<=0;
                if (!wb_reset_evt && !opt_wb_sync) begin
                    wb_run<=(wb_delay == 2'd1) && inliers[5];
                    wb_delay<=wb_cal_trigger ? 2'd2 :
                              (wb_delay != 2'd0 ? wb_delay - 2'd1 : 2'd0);
                end
                busy<=samples!=0; steps<=0; job<=inliers[5] ? 4'd0 : 4'd6;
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
                    if (job==4'd6) begin
                        quotient<={9'd0,frame_diff}; denominator<={8'd0,frame_samples};
                    end else if (job==4'd7) begin
                        quotient<=wb_num; denominator<={4'd0,sum_r[27:4]};
                    end else if (job==4'd8) begin
                        quotient<=wb_num; denominator<={4'd0,sum_b[27:4]};
                    end else begin
                        quotient<={pair_sum,8'd0}; denominator<={1'b0,frame_sums[job[2:0]]};
                    end
                    remainder<=0; steps<=36;
                end else if (busy) begin
                    remainder<=fits ? trial-denominator : trial;
                    quotient<=next_quotient; steps<=steps-1'b1;
                    if (steps==1) begin
                        if (job==4'd6) begin
                            stat_luma_diff<=next_quotient[7:0];
                            if(train_frame) for(i=0;i<6;i=i+1) gain[i]<=pending[i];
                            if (wb_run && wb_sums_ok && !wb_reset_evt && !opt_wb_sync) job<=4'd7;
                            else begin busy<=0; wb_run<=0; end
                        end else if (job==4'd7) begin
                            if (wb_run && !wb_reset_evt && !opt_wb_sync) begin
                                wb_r_next<=wb_clamped;
                                job<=4'd8;
                            end else begin
                                busy<=0; wb_run<=0;
                            end
                        end else if (job==4'd8) begin
                            if (wb_run && !wb_reset_evt && !opt_wb_sync && (wb_r_next != wb_r_gain || wb_clamped[10:0] != wb_b_gain)) begin
                                wb_r_gain<=wb_r_next;
                                wb_b_gain<=wb_clamped[10:0];
                                wb_arm<=1'b1;
                            end
                            wb_run<=0;
                            busy<=0;
                        end else begin
                            pending[job[2:0]]<=smooth(gain[job[2:0]],target);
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
