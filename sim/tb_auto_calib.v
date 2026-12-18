// On-chip calibration closed loop. The test fixture represents a pair of
// cameras and an independent Q12.4 bilinear sampler. It never returns a score
// or a displacement to the search engine.
`timescale 1ns/1ps
module tb_auto_calib;
    reg clk=0, rst_n=0, start=0, stop_key=0, sof=0, preset_toggle=0, uart=1;
    reg raw_valid=0, sample_valid=0, omit_right=0, periodic_scene=0, omit_anchor=0, omit_above=0;
    reg collision_offer=0;
    reg [9:0] raw_x=0,raw_y=0;
    reg [15:0] raw_l=0, raw_r=0;
    reg [10:0] sample_x=0;
    reg [9:0] sample_y=0;
    reg [23:0] sample_l=0,sample_r=0;
    wire busy,trial,commit,preempt,safe,wb_trig,final_view;
    wire [1:0] status;
    wire signed [12:0] dx_q4;
    wire signed [10:0] dy_q4;
    wire signed [15:0] tilt_q16, shear_q16;
    wire [559:0] words, live;
    wire [10:0] ov_l,ov_r;
    always #5 clk=~clk;
    auto_calib_engine dut(.clk(clk),.rst_n(rst_n),.sof(sof),.start(start),.cancel(stop_key|preempt),
        .geometry_ok(safe),.raw_l_valid(raw_valid),.raw_l_x(raw_x),.raw_l_y(raw_y),.raw_l_rgb(raw_l),
        .raw_r_valid(raw_valid && !(omit_right && raw_y==17 && raw_x==111)),.raw_r_x(raw_x),.raw_r_y(raw_y),.raw_r_rgb(raw_r),
        .pix_valid(sample_valid),.pix_x(sample_x),.pix_y(sample_y),.pix_l_rgb(sample_l),.pix_r_rgb(sample_r),
        .busy(busy),.trial(trial),.commit(commit),.raw_capture(),.wb_trigger(wb_trig),
        .status(status),.dx_q4(dx_q4),.dy_q4(dy_q4),.tilt_q16(tilt_q16),.shear_q16(shear_q16),.final_view(final_view));
    auto_calib_geometry geometry(.dx_q4(dx_q4),.dy_q4(dy_q4),.tilt_q16(tilt_q16),.shear_q16(shear_q16),.final_view(final_view),.safe(safe),.words(words));
    calib_param_reg #(.CLK_FREQ(1152000),.FLAT_PRESET(1)) bank(.clk_ctrl(clk),.rst_ctrl_n(rst_n),
        .clk_vout(clk),.rst_vout_n(rst_n),.uart_rx(uart),.scan_frame_sof(sof),.preset_toggle(preset_toggle),
        .auto_commit(collision_offer || (commit && safe && !stop_key && !preempt)),.auto_words(words),.auto_preempt(preempt),
        .h_l_00(live[0+:28]),.h_l_01(live[28+:28]),.h_l_02(live[56+:28]),
        .h_l_10(live[84+:28]),.h_l_11(live[112+:28]),.h_l_12(live[140+:28]),
        .h_l_20(live[168+:28]),.h_l_21(live[196+:28]),.h_l_22(live[224+:28]),
        .h_r_00(live[252+:28]),.h_r_01(live[280+:28]),.h_r_02(live[308+:28]),
        .h_r_10(live[336+:28]),.h_r_11(live[364+:28]),.h_r_12(live[392+:28]),
        .h_r_20(live[420+:28]),.h_r_21(live[448+:28]),.h_r_22(live[476+:28]),
        .ov_x_start(ov_l),.ov_x_end(ov_r),.geometry_changed(),.param_updated_led(),
        .opt_cmd_valid(1'b0),.opt_cmd_addr(8'd0),.opt_cmd_data(28'd0),.opt_fifo_full());
    assign live[504+:28]={17'd0,ov_l};
    assign live[532+:28]={17'd0,ov_r};
    `include "sim/board_uart_tasks.vh"

    reg signed [12:0] gx;
    reg signed [10:0] gy;
    reg signed [15:0] gt;
    wire gs;
    wire [559:0] gw;
    auto_calib_geometry limits(.dx_q4(gx),.dy_q4(gy),.tilt_q16(gt),.shear_q16(16'sd0),.final_view(1'b1),.safe(gs),.words(gw));
    initial begin
        gx=528; gy=40; gt=640; #1;
        if(gs!==1 || $signed(gw[56+:28])!=-6160384 || $signed(gw[308+:28])!=-14811136 ||
           gw[140+:28]!=1310720 || gw[336+:28]!=640 || gw[392+:28]!=327680) fail("40-cm matrix mismatch");
        gy=96; gt=1638; #1;
        if(gs!==0) fail("unsafe upper-row delivery excursion accepted");
    end

    integer commits=0;
    always @(posedge clk)
        if(rst_n && sof && commit && safe && !stop_key && !preempt) commits<=commits+1;
    task fail;
        input [8*84-1:0] reason;
        begin
            $display("tb_auto_calib FAIL %0s status=%0d trial=%b dx4=%0d dy4=%0d tilt=%0d commits=%0d",reason,status,trial,dx_q4,dy_q4,tilt_q16,commits);
            $finish;
        end
    endtask
    function integer magnitude;
        input integer n;
        begin magnitude=n<0 ? -n : n; end
    endfunction
    // Nonperiodic smooth texture. Coordinates are expressed in 1/256 pixels.
    reg [7:0] lattice[0:128*68-1];
    function [7:0] texture;
        input integer x256,y256;
        integer u,v,fx,fy,base,a,b;
        begin
            u=x256+4096; v=y256+4096;
            fx=(u>>3)&255; fy=(v>>3)&255; base=(v>>11)*128+(u>>11);
            a=lattice[base]*(256-fx)+lattice[base+1]*fx;
            b=lattice[base+128]*(256-fx)+lattice[base+129]*fx;
            texture=(a*(256-fy)+b*fy+32768)>>16;
        end
    endfunction
    reg [7:0] left_image[0:307199],right_image[0:307199];
    function [15:0] rgb565;
        input [7:0] value;
        begin rgb565={value[7:3],value[7:2],value[7:3]}; end
    endfunction
    function integer sample_image;
        input integer eye,u16,v16;
        integer fx,fy,idx,a,b,c,d;
        begin
            fx=u16&15; fy=v16&15; idx=(v16>>4)*640+(u16>>4);
            if(eye==0) begin a=left_image[idx]; b=left_image[idx+1]; c=left_image[idx+640]; d=left_image[idx+641]; end
            else begin a=right_image[idx]; b=right_image[idx+1]; c=right_image[idx+640]; d=right_image[idx+641]; end
            sample_image=((a*(16-fx)+b*fx)*(16-fy)+(c*(16-fx)+d*fx)*fy+128)>>8;
        end
    endfunction
    task frame_edge;
        begin
            @(negedge clk); sof=1; @(negedge clk); sof=0;
        end
    endtask
    task begin_run;
        begin
            @(negedge clk); start=1; @(negedge clk); start=0;
            frame_edge;
            if(busy!==1) fail("start did not arm acquisition");
        end
    endtask
    task feed_raw;
        input dark;
        integer y,x,idx;
        begin
            for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
                @(negedge clk);
                idx=y*640+x; raw_valid=1; raw_x=x; raw_y=y;
                if(periodic_scene) begin
                    raw_l=rgb565(8'd32+{x[5:0],1'b0});
                    raw_r=rgb565(8'd44+{x[5:0],1'b0});
                end else begin
                    raw_l=dark ? 16'd0 : rgb565(left_image[idx]); raw_r=dark ? 16'd0 : rgb565(right_image[idx]);
                end
            end
            @(negedge clk); raw_valid=0;
        end
    endtask
    // Independent integer implementation of the streamer's delivered-through
    // and eviction frontiers. For affine rows, source extrema occur at the
    // first/last column with a valid horizontal bilinear footprint.
    integer max_span=0;
    task check_windows;
        integer eye,ix,iy,low_x,high_x,u,scale,offset,tilt,yscale,yoffset;
        integer lo,hi,swapped,next_row,limit,horizon,protect_limit,previous,advance;
        begin
            if(safe) for(eye=0;eye<=1;eye=eye+1) begin
                scale=$signed(words[28*(9*eye)+:28]); offset=$signed(words[28*(9*eye+2)+:28]);
                tilt=$signed(words[28*(9*eye+3)+:28]); yscale=$signed(words[28*(9*eye+4)+:28]);
                yoffset=$signed(words[28*(9*eye+5)+:28]);
                low_x=1024; high_x=-1;
                for(ix=0;ix<1024;ix=ix+1) begin
                    u=(ix*scale+offset)>>>12;
                    if(u>=0 && u<639*16) begin if(ix<low_x) low_x=ix; high_x=ix; end
                end
                if(low_x>high_x || low_x>words[504+:28] || high_x<words[532+:28]) fail("seam crosses eye coverage");
                next_row=32; previous=0; horizon=31;
                for(iy=0;iy<480;iy=iy+1) begin
                    lo=(tilt*low_x+yscale*iy+yoffset)>>>16;
                    hi=(tilt*high_x+yscale*iy+yoffset)>>>16;
                    if(lo>hi) begin swapped=lo; lo=hi; hi=swapped; end
                    if(lo<0 || hi+1>479) fail("generated geometry loses top or bottom image rows");
                    if(hi-lo+2>32) fail("bilinear footprint exceeds 32-row cache");
                    if(hi-lo+2>max_span) max_span=hi-lo+2;
                    if(hi+12>horizon) horizon=hi+12;
                    protect_limit=iy==0 ? 32 : previous+31;
                    limit=horizon+1;
                    if(limit>protect_limit) limit=protect_limit;
                    if(limit>480) limit=480;
                    advance=(next_row<limit);
                    if(hi+1>=next_row || lo<next_row+advance-32) fail("candidate uses an undelivered or evicted DDR row");
                    next_row=next_row+advance; previous=lo;
                end
            end
        end
    endtask

    integer total_diff,n_sample;
    integer wb_pulses=0, gy_nonzero=0;
    always @(negedge clk) begin
        if(wb_trig) wb_pulses=wb_pulses+1;
        if(dut.metric.a_valid && (dut.metric.gl_y!=0 || dut.metric.gr_y!=0)) gy_nonzero=gy_nonzero+1;
    end
    // The signed matrices drive bilinear sampling of the two camera images.
    // Feed both row y-4 (x[2:0]=4..7 for 4-px box gy) and row y (x[2:0]=0..7 for 4-px box gx+gy).
    task feed_score;
        input dark;
        integer a0,a2,a3,a4,a5,b0,b2,b3,b4,b5,x,y,row_y,col,step,ul,vl,ur,vr,pl,pr;
        reg [559:0] m;
        begin
            m=trial ? words : live;
            a0=$signed(m[0+:28]); a2=$signed(m[56+:28]); a3=$signed(m[84+:28]);
            a4=$signed(m[112+:28]); a5=$signed(m[140+:28]);
            b0=$signed(m[252+:28]); b2=$signed(m[308+:28]); b3=$signed(m[336+:28]);
            b4=$signed(m[364+:28]); b5=$signed(m[392+:28]);
            total_diff=0; n_sample=0;
            for(y=48;y<=431;y=y+8) begin
                row_y=y-4;
                for(col=384;col<=639;col=col+8) for(step=3;step<7;step=step+1) begin
                    x=col+step;
                    ul=(a0*x+$signed(m[28+:28])*row_y+a2)>>>12; vl=(a3*x+a4*row_y+a5)>>>12;
                    ur=(b0*x+$signed(m[280+:28])*row_y+b2)>>>12; vr=(b3*x+b4*row_y+b5)>>>12;
                    @(negedge clk);
                    sample_valid=!(omit_above && x==390 && row_y==44) && ul>=0 && ur>=0 && vl>=0 && vr>=0 && ul<639*16 && ur<639*16 && vl<479*16 && vr<479*16;
                    sample_x=x; sample_y=row_y;
                    if(sample_valid) begin
                        pl=dark ? 0 : sample_image(0,ul,vl); pr=dark ? 0 : sample_image(1,ur,vr);
                        sample_l={3{pl[7:0]}}; sample_r={3{pr[7:0]}};
                    end
                end
                for(col=384;col<=639;col=col+8) for(step=0;step<7;step=step+1) begin
                    x=col+step;
                    ul=(a0*x+$signed(m[28+:28])*y+a2)>>>12; vl=(a3*x+a4*y+a5)>>>12;
                    ur=(b0*x+$signed(m[280+:28])*y+b2)>>>12; vr=(b3*x+b4*y+b5)>>>12;
                    @(negedge clk);
                    sample_valid=!(omit_anchor && x==390 && y==48) && ul>=0 && ur>=0 && vl>=0 && vr>=0 && ul<639*16 && ur<639*16 && vl<479*16 && vr<479*16;
                    sample_x=x; sample_y=y;
                    if(sample_valid) begin
                        pl=dark ? 0 : sample_image(0,ul,vl); pr=dark ? 0 : sample_image(1,ur,vr);
                        sample_l={3{pl[7:0]}}; sample_r={3{pr[7:0]}};
                        total_diff=total_diff+magnitude(pl-pr); n_sample=n_sample+1;
                    end
                end
            end
            @(negedge clk); sample_valid=0;
            repeat(10) @(negedge clk);
        end
    endtask
    // Starting geometry deliberately disagrees with the rig and has an
    // independently programmed seam interval, so a no-op cannot pass.
    function [27:0] initial_word;
        input integer k;
        begin
            case(k)
                0,4,8,9,13,17: initial_word=28'd65536;
                11: initial_word=-28'sd3670016;
                18: initial_word=420;
                19: initial_word=600;
                default: initial_word=0;
            endcase
        end
    endfunction
    function [27:0] preset_one;
        input integer k;
        begin
            case(k)
                0,4,9,13: preset_one=28'ha8c0;
                5: preset_one=28'h0180000;
                8,17: preset_one=28'h10000;
                11: preset_one=28'hfdc0000;
                14: preset_one=28'h0100000;
                18: preset_one=384;
                19: preset_one=639;
                default: preset_one=0;
            endcase
        end
    endfunction
    function [7:0] uart_address;
        input integer k;
        begin uart_address=(k<9) ? k : ((k<18) ? k+7 : k+14); end
    endfunction
    reg [31:0] seed;
    integer k,x,y,first_diff,final_diff,frames,edge_error;
    reg [559:0] original,accepted,prior;
    initial begin
        seed=32'h78ad1c23;
        for(k=0;k<128*68;k=k+1) begin
            seed=seed^ (seed<<13); seed=seed^(seed>>17); seed=seed^(seed<<5);
            lattice[k]=32+(seed[7:0]>>1)+(seed[9:8]<<3);
        end
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            left_image[y*640+x]=texture(x*256,y*256);
            // dx=132, dy=10 at panorama center; inverse right row slope
            // 640/65536, source-pixels/canvas-pixel. Right camera is brighter.
            right_image[y*640+x]=texture((x+132)*256,(y+10)*256-((x-254)*8)/3)+12;
        end
        repeat(5) @(negedge clk); rst_n=1;
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        original=live;
        for(k=0;k<20;k=k+1) if(original[28*k+:28]!==initial_word(k)) fail("wrong starting matrix");
        begin_run;
        fork feed_raw(0); feed_score(0); join
        first_diff=total_diff/n_sample;
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin
            repeat(820000) @(negedge clk);
            feed_score(0); frame_edge; frames=frames+1;
        end
        if(!trial) fail("coarse search did not hand off a candidate");
        $display("AUTO coarse dx4=%0d dy4=%0d",dx_q4,dy_q4);
        frames=0;
        while(busy && frames<48) begin
            if(live!==original) fail("trial overwrote live parameters before commit");
            check_windows;
            repeat(3) @(negedge clk);
            feed_score(0); frame_edge; frames=frames+1;
        end
        if(busy || status!==2 || commits!=1 || live===original || wb_pulses!=1 || gy_nonzero<1000) fail("no atomic successful commit");
        accepted=live;
        if(ov_r<ov_l || ov_r-ov_l+1>256 || ov_l==420 || ov_r==600) fail("seam interval not recomputed");
        if(magnitude(dx_q4-528)>4 || magnitude(dy_q4-40)>4) fail("central alignment exceeds one pixel");
        // Evaluate residual vertical error over the physical intersection.
        for(x=300;x<=720;x=x+20) begin
            edge_error=($signed(dy_q4)-40)*16384-($signed(tilt_q16)-640)*(x-512);
            if(magnitude(edge_error)>65536) fail("tilt leaves over one pixel of vertical row error");
        end
        feed_score(0); final_diff=total_diff/n_sample;
        if(final_diff*3>=first_diff*2) fail("mean absolute brightness difference did not decrease by one third");
        $display("AUTO committed frames=%0d dx4=%0d dy4=%0d tilt_q16=%0d seam=%0d..%0d DIFF=%0d->%0d gy_samples=%0d",frames,dx_q4,dy_q4,tilt_q16,ov_l,ov_r,first_diff,final_diff,gy_nonzero);
        // Re-running calibration when already aligned should keep live untouched and report CAL OK (status=2).
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=1 || live!==accepted || wb_pulses!=2) fail("already-aligned keep-OK check");
        $display("AUTO already-aligned keep-OK verified (commits=1 status=2 wb_pulses=2)");
        // Strong exposure/gain mismatch (right = 1.45*left + 20) + fresh misaligned start: Census + 2D gradient still converges.
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            k=(texture((x+132)*256,(y+10)*256-((x-254)*8)/3)*29)/20+20;
            right_image[y*640+x]=k>250 ? 8'd250 : k[7:0];
        end
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(!trial) fail("Census coarse search failed under 1.45x exposure mismatch");
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=2 || magnitude(dx_q4-528)>4 || magnitude(dy_q4-40)>4)
            fail("Census + 2D gradient failed under 1.45x gain mismatch");
        $display("AUTO Census+2D converged under 1.45x exposure mismatch dx4=%0d dy4=%0d tilt=%0d",dx_q4,dy_q4,tilt_q16);
        // Close-range bounded 12x8 chessboard (32-px squares, left margin at x_R=24) at dx=224 (dx4=896), dy=8 (dy4=32).
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            if(x>=248 && x<632 && y>=112 && y<368)
                left_image[y*640+x] = (((x-248)/32 + (y-112)/32) & 1) ? 8'd220 : 8'd24;
            else
                left_image[y*640+x] = 8'd220;
            if(x>=24 && x<408 && y>=104 && y<360)
                right_image[y*640+x] = (((x-24)/32 + (y-104)/32) & 1) ? 8'd212 : 8'd30;
            else
                right_image[y*640+x] = 8'd212;
        end
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(!trial) fail("close-range bounded chessboard coarse search rejected");
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=3 || magnitude(dx_q4-896)>4 || magnitude(dy_q4-32)>4)
            fail("close-range bounded chessboard slipped or failed");
        $display("AUTO close-range 12x8 chessboard exact lock dx4=%0d dy4=%0d (zero period slip)",dx_q4,dy_q4);
        // Far-range bounded 12x8 chessboard (20-px squares = 40-px period) at small disparity dx=72 (dx4=288), dy=-8 (dy4=-32).
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            if(x>=240 && x<480 && y>=160 && y<320)
                left_image[y*640+x] = (((x-240)/20 + (y-160)/20) & 1) ? 8'd220 : 8'd24;
            else
                left_image[y*640+x] = 8'd220;
            if(x>=168 && x<408 && y>=168 && y<328)
                right_image[y*640+x] = (((x-168)/20 + (y-168)/20) & 1) ? 8'd212 : 8'd30;
            else
                right_image[y*640+x] = 8'd212;
        end
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(!trial) fail("far-range bounded chessboard coarse search rejected");
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=4 || magnitude(dx_q4-288)>4 || magnitude(dy_q4+32)>4)
            fail("far-range bounded chessboard slipped or failed");
        $display("AUTO far-range 12x8 chessboard exact lock dx4=%0d dy4=%0d (zero period slip)",dx_q4,dy_q4);
        // Mid-range tilted 12x8 chessboard with half-tile phase dx=204 (204%8==4, dx4=816),
        // bottom thumbnail bar (y=440..464, outside old y<432 crop!) and 10-px pitch shear.
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            if(x>=100 && y>=20 && y<420)
                left_image[y*640+x] = (((x-100)/50 + (y-20)/50) & 1) ? 8'd220 : 8'd24;
            else if(y>=440 && y<464 && ((x>=240 && x<320) || (x>=370 && x<410) || (x>=460 && x<580)))
                left_image[y*640+x] = (x>=370 && x<410) ? 8'd120 : 8'd55;
            else
                left_image[y*640+x] = 8'd220;
            k = x + 204 + ((y - 240) * 5) / 240;
            if(k>=100 && k<700 && y>=28 && y<428)
                right_image[y*640+x] = (((k-100)/50 + (y-28)/50) & 1) ? 8'd212 : 8'd30;
            else if(y>=448 && y<472 && ((k>=240 && k<320) || (k>=370 && k<410) || (k>=460 && k<580)))
                right_image[y*640+x] = (k>=370 && k<410) ? 8'd115 : 8'd52;
            else
                right_image[y*640+x] = 8'd212;
        end
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(!trial) fail("mid-range tilted chessboard coarse search rejected");
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=5 || magnitude(dx_q4-816)>16 || magnitude(dy_q4+32)>8)
            fail("mid-range tilted chessboard slipped or failed");
        $display("AUTO mid-range tilted half-tile chessboard locked dx4=%0d dy4=%0d (no period slip, tilt accepted)",dx_q4,dy_q4);
        // Very-near marked 12x8 chessboard at dx=360 (dx4=1440 > old 1280 cap!), dy=0.
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            left_image[y*640+x] = 8'd220;
            if(x>=120 && y>=0 && y<480) begin
                if(((x-120)/64)==5 && (y/64)==3) left_image[y*640+x] = 8'd24;
                else if(((x-120)/64)==6 && (y/64)==3) left_image[y*640+x] = 8'd24;
                else if(((x-120)/64)==5 && (y/64)==4) left_image[y*640+x] = 8'd220;
                else if(((x-120)/64)==7 && (y/64)==4) left_image[y*640+x] = 8'd120;
                else left_image[y*640+x] = (((x-120)/64 + y/64) & 1) ? 8'd220 : 8'd24;
            end
            k = x + 360;
            right_image[y*640+x] = 8'd212;
            if(k>=120 && k<888 && y>=0 && y<480) begin
                if(((k-120)/64)==5 && (y/64)==3) right_image[y*640+x] = 8'd30;
                else if(((k-120)/64)==6 && (y/64)==3) right_image[y*640+x] = 8'd30;
                else if(((k-120)/64)==5 && (y/64)==4) right_image[y*640+x] = 8'd212;
                else if(((k-120)/64)==7 && (y/64)==4) right_image[y*640+x] = 8'd118;
                else right_image[y*640+x] = (((k-120)/64 + y/64) & 1) ? 8'd212 : 8'd30;
            end
        end
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk); frame_edge;
        begin_run;
        fork feed_raw(0); feed_score(0); join
        frame_edge; frames=0;
        while(!trial && busy && frames<10) begin repeat(820000) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(!trial) fail("very-near dx=360 marked chessboard coarse search rejected");
        frames=0;
        while(busy && frames<48) begin repeat(3) @(negedge clk); feed_score(0); frame_edge; frames=frames+1; end
        if(busy || status!==2 || commits!=6 || magnitude(dx_q4-1440)>4 || magnitude(dy_q4)>4)
            fail("very-near dx=360 marked chessboard slipped or failed");
        $display("AUTO very-near dx=360 marked chessboard exact lock dx4=%0d dy4=%0d",dx_q4,dy_q4);
        // Restore standard rig image and accepted matrix for negative-path refusal tests.
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            left_image[y*640+x]=texture(x*256,y*256);
            right_image[y*640+x]=texture((x+132)*256,(y+10)*256-((x-254)*8)/3)+12;
        end
        accepted=live;
        begin_run;
        fork feed_raw(1); feed_score(1); join
        frame_edge; frames=0;
        while(busy && frames<10) begin repeat(820000) @(negedge clk); frame_edge; frames=frames+1; end
        if(status!==3 || live!==accepted || commits!=6 || wb_pulses!=7) fail("black frame was accepted or changed live");
        $display("AUTO rejected dark scene; retained all 20 words; maximum bilinear footprint=%0d rows",max_span);
        begin_run; omit_right=1;
        feed_raw(0); omit_right=0; frame_edge;
        if(busy || status!==3 || live!==accepted || commits!=6) fail("missing right raw pixel was accepted");
        $display("AUTO rejected missing right pixel (111,17)");
        begin_run; periodic_scene=1; feed_raw(0); periodic_scene=0; frame_edge;
        repeat(4200000) @(negedge clk); frame_edge;
        if(busy || status!==3 || live!==accepted || commits!=6) fail("ambiguous periodic stripes committed");
        $display("AUTO rejected periodic 64-pixel stripes");
        begin_run; feed_raw(0); frame_edge;
        repeat(4200000) @(negedge clk); frame_edge;
        omit_anchor=1; feed_score(0); omit_anchor=0; frame_edge;
        if(busy || status!==3 || live!==accepted || commits!=6) fail("one missing baseline anchor was accepted");
        $display("AUTO rejected 1535/1536 baseline anchors");
        // P2-2: missing one above-row pixel (has_y==0) must also trip bad_order and reject calibration.
        begin_run; feed_raw(0); frame_edge;
        repeat(4200000) @(negedge clk); frame_edge;
        omit_above=1; feed_score(0); omit_above=0; frame_edge;
        if(busy || status!==3 || live!==accepted || commits!=6) fail("missing vertical-gradient above-row sample was accepted");
        $display("AUTO rejected missing gy above-row sample");
        begin_run; stop_key=1; @(negedge clk); stop_key=0; frame_edge;
        if(busy || live!==accepted || commits!=6) fail("cancel corrupted calibration");
        begin_run;
        for(k=0;k<20;k=k+1) command(uart_address(k),initial_word(k),0);
        command(255,0,0); repeat(16) @(negedge clk);
        if(live!==accepted) fail("UART changed live before SOF");
        collision_offer=1; frame_edge; collision_offer=0;
        if(busy || live!==original || commits!=6) fail("UART preemption mixed the two banks");
        begin_run; prior=live; preset_toggle=~preset_toggle; repeat(8) @(negedge clk);
        if(live!==prior) fail("preset wrote before SOF");
        collision_offer=1; frame_edge; collision_offer=0;
        for(k=0;k<20;k=k+1) if(live[28*k+:28]!==preset_one(k)) fail("preset/auto SOF collision mixed banks");
        if(busy || live===prior || commits!=6) fail("preset did not preempt auto search");
        $display("tb_auto_calib PASS 160x60, four phases, gain-mismatch, near/mid-tilt/far/360px, keep-OK, dark/periodic refusal, cancel, UART and KEY7");
        $finish;
    end
    initial begin #900000000; fail("watchdog timeout"); end
endmodule
