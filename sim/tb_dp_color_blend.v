`timescale 1ns/1ps
module tb_dp_color_blend;
    localparam W=320,H=16,A=32,B=287;
    reg clk=0,rst=0,vs=0,de=0,dp_enable=0,comp=1;
    always #10 clk=~clk;
    reg [10:0] x=0;
    reg [9:0] y=0;
    reg [23:0] left=0,right=0;
    reg [10:0] end_x=B;
    wire ov=de && x>=A && x<=end_x;
    wire ev,eh,ed,ep,el,er,eo;
    wire [11:0] ex,ey;
    wire [10:0] px;
    wire [9:0] py;
    wire [23:0] l,r;
    wire [7:0] diff;
    wire [9:0] sy;
    wire [10:0] sx;
    wire ready;
    reg wb_trig=0,wb_rst=0;
    wire wb_tog;
    wire [11:0] wb_r;
    wire [10:0] wb_b;
    color_equalizer equalizer(clk,rst,comp,vs,1'b0,de,{1'b0,x},{2'b0,y},de,x,y,
        left,right,de && x<=end_x,de && x>=A,ov,ev,eh,ed,ex,ey,ep,px,py,l,r,el,er,eo,diff,
        wb_trig,wb_rst,wb_tog,wb_r,wb_b,1'b0,12'd0,11'd0,6'd0,72'd0);
    dp_seam_finder #(H) finder(clk,rst,dp_enable,11'd32,end_x,ev,ed,eo,px,py,l,r,sy,sx,ready);
    wire bd,bmask,on_seam;
    wire [10:0] bx;
    wire [9:0] by;
    wire [23:0] blend,baseline,twoband,bl,br;
    alpha_blender dp_mix(clk,rst,2'd2,11'd32,end_x,sx,ready,ev,eh,ed,ex,ey,ep,px,py,l,r,el,er,eo,
        sy,,,bd,,,,bx,by,blend,bl,br,bmask,on_seam,);
    alpha_blender wide_mix(clk,rst,2'd1,11'd32,end_x,sx,ready,ev,eh,ed,ex,ey,ep,px,py,l,r,el,er,eo,
        ,,,,,,,,,baseline,,,,,);
    alpha_blender tb_mix(clk,rst,2'd3,11'd32,end_x,sx,ready,ev,eh,ed,ex,ey,ep,px,py,l,r,el,er,eo,
        ,,,,,,,,,twoband,,,,,);
    integer polarity=0,phase=0,measure=0,frames,i,j,k,offset;
    integer max_jump,max_diff,max_raw,dp_ghost,wide_ghost,tb_ghost,contaminated,rows_tested,mask_samples;
    integer seam_min,seam_max,fallback_count,dp_runs,wide_runs,object_width,step_y;
    integer prev_gray,gray,tb_gray,d1,d2,d3,d4,d5,d6;
    reg prev_obj,obj;
    function integer lum;
        input [23:0] c;
        begin lum=(c[23:16]+2*c[15:8]+c[7:0])/4; end
    endfunction
    function integer absval; input integer v; begin absval=v<0 ? -v : v; end endfunction
    task tick; begin @(negedge clk); #1; end endtask
    task blank;
        begin de=0; x=0; y=0; repeat(460) tick; vs=1; repeat(4) tick; vs=0; repeat(300) tick; end
    endtask
    task valley_frame;
        input integer location;
        integer column,row_number;
        begin
            for(row_number=0;row_number<H;row_number=row_number+1) begin
                for(column=0;column<W;column=column+1) begin
                    x=column; y=row_number; de=1; left=24'h404040;
                    right=absval(column-location-row_number)<=22 ? left : 24'hc0c0c0; tick;
                end
                de=0; repeat(20) tick;
            end
            blank;
        end
    endtask
    integer last_path[0:H-1];
    integer slew_failures=0,peak_step=0;
    task read_path;
        input integer direction;
        integer row_number,movement;
        begin
            for(row_number=0;row_number<H;row_number=row_number+1) begin
                y=row_number; repeat(3) tick;
                movement=$signed({1'b0,sx})-last_path[row_number];
                if(ready!==1 || (^sx)===1'bx || sx<A+16 || sx>B-16) slew_failures=slew_failures+1;
                if(direction!=99) begin
                    if(absval(movement)>peak_step) peak_step=absval(movement);
                    if(movement!==direction) slew_failures=slew_failures+1;
                end
                last_path[row_number]=sx;
            end
        end
    endtask
    integer gain_failures=0;
    task hand_cases;
        integer sample,channel_id,frame_id;
        begin
            rst=0; dp_enable=0; comp=1; de=0; repeat(4) tick; rst=1; blank;
            for(frame_id=0;frame_id<2;frame_id=frame_id+1) begin
                for(sample=0;sample<160;sample=sample+1) begin
                    x=A+sample; y=0; de=1; left=24'h202020;
                    right=sample<(frame_id==0 ? 1 : 48) ? 24'h707070 : 24'he0e0e0; tick;
                end
                blank;
                for(channel_id=0;channel_id<6;channel_id=channel_id+1)
                    if(equalizer.gain[channel_id] !== (frame_id==0 ? 512 : channel_id<3 ? 520 : 504)) gain_failures=gain_failures+1;
                if(diff!==(frame_id==0 ? 191 : 158)) gain_failures=gain_failures+1;
            end
            comp=0; dp_enable=1; blank;
            valley_frame(A+44); read_path(99);
            repeat(4) begin valley_frame(B-56); read_path(2); end
            blank; read_path(0);
            valley_frame(A+44); read_path(-2);
            end_x=A+31; valley_frame(A+16);
            if(ready!==0) begin $display("tb_dp_color_blend FAIL narrow feather overhang"); $finish; end
            end_x=A+32; valley_frame(A+16);
            if(ready!==1 || sx!==A+16) begin $display("tb_dp_color_blend FAIL stale history on resize"); $finish; end
            $display("HAND peak_seam_step=%0d gain_failures=%0d path_failures=%0d",peak_step,gain_failures,slew_failures);
            if(gain_failures!=0 || slew_failures!=0) begin $display("tb_dp_color_blend FAIL hand cases"); $finish; end
        end
    endtask
    task stimulus;
        input integer column,row_number,travel;
        reg ml,mr;
        integer loc;
        reg [23:0] dark_l,bright_r,dark_r,bright_l;
        begin
            loc=145+row_number/4+travel;
            ml=phase!=0 && column>=loc && column<loc+24;
            mr=phase!=0 && column>=loc+12 && column<loc+36;
            dark_l=ml ? 24'h382e24 : 24'h282018;
            bright_r=mr ? 24'he0a16c : 24'ha07048;
            dark_r=mr ? 24'h382e24 : 24'h282018;
            bright_l=ml ? 24'he0a16c : 24'ha07048;
            left=polarity==0 ? dark_l : bright_l;
            right=polarity==0 ? bright_r : dark_r;
            x=column; y=row_number; de=1;
        end
    endtask
    integer tb_overshoot=0,tb_mid_hits=0,tb_diff_dp=0;
    reg [11:0] prev_wb_r=12'h528;
    reg [10:0] prev_wb_b=11'h485;
    reg prev_wb_tog=0;
    integer wb_same_edge_err=0;
    function [7:0] min8; input [7:0] a,b; begin min8=a<b ? a : b; end endfunction
    function [7:0] max8; input [7:0] a,b; begin max8=a>b ? a : b; end endfunction
    always @(posedge clk) if(rst) begin
        // P0-1 CDC invariant: wb_r/wb_b must NEVER change on the same clk edge as wb_tog.
        if((wb_tog!==prev_wb_tog) && (wb_r!==prev_wb_r || wb_b!==prev_wb_b))
            wb_same_edge_err=wb_same_edge_err+1;
        prev_wb_r<=wb_r; prev_wb_b<=wb_b; prev_wb_tog<=wb_tog;
    end
    always @(negedge clk) if(rst && bd) begin
        if ((^ {blend,baseline,twoband,bl,br,bmask})===1'bx || !bmask) begin
            $display("tb_dp_color_blend FAIL invalid active output x=%d",bx); $finish;
        end
        // P2-1 anti-ringing invariant: twoband must always lie within [min(bl,br), max(bl,br)] per channel.
        if (bx>=A && bx<=end_x) begin
            if (twoband[23:16]<min8(bl[23:16],br[23:16]) || twoband[23:16]>max8(bl[23:16],br[23:16]) ||
                twoband[15:8]<min8(bl[15:8],br[15:8]) || twoband[15:8]>max8(bl[15:8],br[15:8]) ||
                twoband[7:0]<min8(bl[7:0],br[7:0]) || twoband[7:0]>max8(bl[7:0],br[7:0]))
                tb_overshoot=tb_overshoot+1;
        end
        if(!dp_enable || !ready) begin
            if(blend!==baseline) begin $display("tb_dp_color_blend FAIL pre-ready fallback"); $finish; end
            fallback_count=fallback_count+1;
        end
        if(measure!=0) begin
            gray=lum(blend);
            if(measure==1) begin
                if (bx!=0 && absval(gray-prev_gray)>max_jump) max_jump=absval(gray-prev_gray);
                if(bx>=A && bx<=B && absval(lum(bl)-lum(br))>max_diff) max_diff=absval(lum(bl)-lum(br));
            end else begin
                if (on_seam) begin
                    rows_tested=rows_tested+1;
                    if(absval(gray-prev_gray)>max_jump) max_jump=absval(gray-prev_gray);
                    if(bx<seam_min) seam_min=bx; if(bx>seam_max) seam_max=bx;
                end
                if (bx>=A && bx<=B && absval(lum(bl)-lum(br))>12) begin
                    contaminated=contaminated+1;
                    tb_gray=lum(twoband);
                    d1=absval(gray-lum(bl)); d2=absval(gray-lum(br));
                    d3=absval(lum(baseline)-lum(bl)); d4=absval(lum(baseline)-lum(br));
                    d5=absval(tb_gray-lum(bl)); d6=absval(tb_gray-lum(br));
                    if(d1>2 && d2>2) dp_ghost=dp_ghost+1;
                    if(d3>2 && d4>2) wide_ghost=wide_ghost+1;
                    if(d5>4 && d6>4) tb_ghost=tb_ghost+1;
                end
                if(bx==0) begin prev_obj=0; dp_runs=0; object_width=0; end
                obj=gray>87;
                if(obj && !prev_obj) dp_runs=dp_runs+1;
                if(obj) object_width=object_width+1;
                prev_obj=obj;
                if(bx==W-1 && (dp_runs!=1 || object_width!=24)) begin
                    $display("tb_dp_color_blend FAIL ghost silhouette y=%d runs=%d width=%d",by,dp_runs,object_width); $finish;
                end
                mask_samples=mask_samples+1;
            end
            prev_gray=gray;
        end
    end
    reg check_wide=0;
    integer wide_pixels=0,weight_checks=0,holds=0,last_alpha=-1,last_q8=-1,ideal,channel;
    always @(negedge clk) if(check_wide) begin
        if(dp_mix.ov1) begin
            ideal=(dp_mix.posn-A)*4096/260;
            if(ready!==0 || dp_mix.alpha!==ideal || (weight_checks!=0 &&
               (dp_mix.alpha<=last_alpha || (dp_mix.alpha>>4)<last_q8))) begin
                $display("tb_dp_color_blend FAIL wide monotonic x=%0d ideal=%0d actual=%0d",dp_mix.posn,ideal,dp_mix.alpha); $finish;
            end
            if((dp_mix.alpha>>4)==last_q8) holds=holds+1;
            last_alpha=dp_mix.alpha; last_q8=dp_mix.alpha>>4; weight_checks=weight_checks+1;
        end
        if(bd) begin
            channel=(255*((bx-A)*256/260)+128)>>8;
            if(blend!=={channel[7:0],channel[7:0],channel[7:0]}) begin
                $display("tb_dp_color_blend FAIL wide image x=%d expected=%d rgb=%h",bx,channel,blend); $finish;
            end
            wide_pixels=wide_pixels+1;
        end
    end
    initial begin
        max_raw=absval(lum(24'ha07048)-lum(24'h282018));
        fallback_count=0; max_jump=0; max_diff=0; dp_ghost=0; wide_ghost=0; tb_ghost=0; contaminated=0;
        rows_tested=0; mask_samples=0; seam_min=2047; seam_max=0;
        repeat(5) tick; rst=1;
        for(polarity=0;polarity<2;polarity=polarity+1) begin
            phase=0; measure=0; dp_enable=0; blank;
            for(frames=0;frames<176;frames=frames+1) begin
                for(i=0;i<48;i=i+1) begin stimulus(A+i,0,0); tick; end
                blank;
            end
            if(diff>5 || (^diff)===1'bx) begin $display("tb_dp_color_blend FAIL residual=%d",diff); $finish; end
            measure=1;
            for(i=0;i<W;i=i+1) begin stimulus(i,0,0); tick; end
            de=0; repeat(8) tick; measure=0;
            if(max_jump>5 || max_diff>5) begin $display("tb_dp_color_blend FAIL gray jump=%d residual=%d",max_jump,max_diff); $finish; end
            phase=1; dp_enable=1; blank;
            for(frames=0;frames<3;frames=frames+1) begin
                measure=frames==0 ? 0 : 2;
                if(measure==2 && !ready) begin $display("tb_dp_color_blend FAIL seam not ready"); $finish; end
                for(j=0;j<H;j=j+1) begin
                    for(i=0;i<W;i=i+1) begin stimulus(i,j,frames); tick; end
                    de=0; repeat(20) tick;
                end
                de=0; repeat(8) tick; measure=0; blank;
            end
        end
        hand_cases;
        comp=0; dp_enable=1; end_x=A+260; blank;
        check_wide=1;
        for(i=A;i<=end_x;i=i+1) begin x=i; y=0; left=0; right=24'hffffff; de=1; tick; end
        de=0; repeat(12) tick; check_wide=0;
        if(wide_pixels!=261 || weight_checks!=261 || holds!=4 || last_q8!=256) begin
            $display("tb_dp_color_blend FAIL wide coverage pixels=%d weights=%d holds=%d",wide_pixels,weight_checks,holds); $finish;
        end
        // Verify P2-1 Two-Band mid-feather (0 < weight < 256) zero-halo step-edge clamping and texture sharpness.
        end_x=B; comp=0; dp_enable=1; blank;
        for(j=0;j<H;j=j+1) begin
            for(i=0;i<W;i=i+1) begin
                x=i; y=j; de=1;
                left=(i>=162) ? 24'hdcdcdc : 24'h141414;
                right=(i>=160) ? 24'hdcdcdc : 24'h141414;
                tick;
                if(bd && bx>=148 && bx<=172 && tb_mix.weight>0 && tb_mix.weight<256) begin
                    tb_mid_hits=tb_mid_hits+1;
                    if(twoband!==blend) tb_diff_dp=tb_diff_dp+1;
                end
            end
            de=0; repeat(20) tick;
        end
        de=0; repeat(12) tick;
        if(tb_overshoot!=0 || tb_mid_hits==0 || tb_diff_dp==0) begin
            $display("tb_dp_color_blend FAIL Two-Band mid-feather overshoot=%0d hits=%0d diff=%0d",tb_overshoot,tb_mid_hits,tb_diff_dp); $finish;
        end
        // Verify P2-2 1-frame delayed post-commit AWB + P0-1 1-cycle staggered CDC + gamma=2.0 single-press convergence, cone guard & preset reset.
        // Note: comp=0 verifies One-Push AWB works even when KEY4 COLOR equalization is OFF!
        end_x=B; comp=0; wb_rst=0; blank;
        // Stale PENDING frame (warm yellow): must be skipped when wb_trig fires before its VSYNC!
        for(j=0;j<H;j=j+1) for(i=0;i<W;i=i+1) begin
            de=1; x=i; y=j; left=24'hc09040; right=24'hc09040; tick;
        end
        wb_trig=1; tick; wb_trig=0;
        blank; repeat(180) tick;
        if(wb_tog!==1'b0 || wb_r!==12'h528 || wb_b!==11'h485) begin
            $display("tb_dp_color_blend FAIL stale PENDING frame not skipped tog=%b wb=%h/%h",wb_tog,wb_r,wb_b); $finish;
        end
        // Post-commit live frame (moderate cool blue paper: R=116, G=128, B=150 -> passes 2:1 cone; gentle single-pass G/C update).
        for(j=0;j<H;j=j+1) for(i=0;i<W;i=i+1) begin
            de=1; x=i; y=j; left=24'h748096; right=24'h748096; tick;
        end
        blank; repeat(180) tick;
        if(wb_tog!==1'b1 || wb_r!==12'h5b0 || wb_b!==11'h3db) begin
            $display("tb_dp_color_blend FAIL gentle AWB servo tog=%b wb=%h/%h",wb_tog,wb_r,wb_b); $finish;
        end
        // Saturated red wall (R=200, G=110, B=60 -> R/B > 2.0): must be rejected by illuminant-cone guard.
        wb_trig=1; tick; wb_trig=0;
        blank;
        for(j=0;j<H;j=j+1) for(i=0;i<W;i=i+1) begin
            de=1; x=i; y=j; left=24'hc86e3c; right=24'hc86e3c; tick;
        end
        blank; repeat(180) tick;
        if(wb_tog!==1'b1 || wb_r!==12'h5b0 || wb_b!==11'h3db) begin
            $display("tb_dp_color_blend FAIL colored scene poisoned AWB tog=%b wb=%h/%h",wb_tog,wb_r,wb_b); $finish;
        end
        // Independent WB reset via KEY7 preset switch (wb_rst toggle): restores factory 0x528/0x485 with 1-cycle CDC stagger.
        wb_rst=1; repeat(6) tick;
        if(wb_tog!==1'b0 || wb_r!==12'h528 || wb_b!==11'h485 || wb_same_edge_err!=0) begin
            $display("tb_dp_color_blend FAIL WB reset/stagger tog=%b wb=%h/%h err=%0d",wb_tog,wb_r,wb_b,wb_same_edge_err); $finish;
        end
        if(max_jump>5 || dp_ghost!=0 || tb_ghost!=0 || wide_ghost<100 || contaminated==0 || rows_tested!=4*H ||
           mask_samples!=4*W*H || fallback_count<1000) $display("tb_dp_color_blend FAIL counts ghost=%0d wide=%0d tb_ghost=%0d rows=%0d contaminated=%0d",dp_ghost,wide_ghost,tb_ghost,rows_tested,contaminated);
        else $display("tb_dp_color_blend PASS signs=2 raw_luma_delta=%0d residual=%0d max_gray_jump=%0d DP_ghost=%0d alpha_ghost=%0d twoband_ghost=%0d tb_mid=%0d tb_overshoot=0 disparity_samples=%0d rows=%0d seam_range=%0d..%0d fallback=%0d wide_span=260 exact_pixels=261 q8_holds=4 wb_cdc_stagger=1 wb_cone_guard=1 wb_reset=1",max_raw,max_diff,max_jump,dp_ghost,wide_ghost,tb_ghost,tb_mid_hits,contaminated,rows_tested,seam_min,seam_max,fallback_count);
        $finish;
    end
endmodule
