`timescale 1ns/1ps
module tb_dvp_sync_mon;
    reg pc=0,cc=0,rst=0,init_done=0,clear=0;
    always #10.4 pc=~pc;
    always #10 cc=~cc;
    reg [1:0] vs=0,href=0;
    reg [7:0] dl=0,dr=0;
    wire [1:0] valid,sof,eof,drop,latch_err;
    wire [15:0] pl,pr;
    wire [9:0] xl,xr,yl,yr;
    wire ok;
    wire [7:0] lines,fps;
    wire blank_done;
    wire directed_done;
    check_vblank_skew blank_cases(blank_done);
    check_monitor_recovery directed_cases(directed_done);
    dvp_rx_channel #(4,3,8) left(pc,rst,init_done,vs[0],href[0],dl,valid[0],pl,xl,yl,sof[0],eof[0],drop[0],);
    dvp_rx_channel #(4,3,8) right(pc,rst,init_done,vs[1],href[1],dr,valid[1],pr,xr,yr,sof[1],eof[1],drop[1],);
    cam_sync_mon #(512) monitor(cc,rst,clear,vs[0],href[0],vs[1],href[1],drop[0],drop[1],
                              ok,lines,fps,latch_err[0],latch_err[1],init_done);
    integer n=0,lcount=0,rcount=0,ls=0,rs=0,le=0,re=0;
    integer x,y,k;
    reg [15:0] a,b;
    function [39:0] camera_patch;
        input [2:0] patch_id;
        begin case(patch_id)
            0: camera_patch={16'hf800,24'hff0000};
            1: camera_patch={16'h07e0,24'h00ff00};
            2: camera_patch={16'h001f,24'h0000ff};
            3: camera_patch={16'hfc14,24'hff82a5};
            4: camera_patch={16'h8410,24'h848284};
            5: camera_patch={16'hffff,24'hffffff};
            6: camera_patch={16'h0020,24'h000400};
            default: camera_patch={16'h0801,24'h080008};
        endcase end
    endfunction
    integer patch_count=0;
    wire [39:0] patch_at_rx=camera_patch({yl[0],xl[1:0]}), patch_at_rgb=camera_patch(patch_count[2:0]);
    wire [23:0] rgb888;
    wire rgb_valid;
    bilinear_interp expand_patch(.clk_vout(pc),.rst_vout_n(rst),.nbr_p00(pl),.nbr_p10(16'd0),
        .nbr_p01(16'd0),.nbr_p11(16'd0),.nbr_u_frac(4'd0),.nbr_v_frac(4'd0),.nbr_valid(valid[0]),
        .nbr_vsync(1'b0),.nbr_hsync(1'b0),.nbr_de(1'b0),.nbr_x(12'd0),.nbr_y(12'd0),.nbr_in_pano(1'b0),
        .nbr_pano_x(11'd0),.nbr_pano_y(10'd0),.out_rgb888(rgb888),.out_valid(rgb_valid),.out_vsync(),.out_hsync(),
        .out_de(),.out_x(),.out_y(),.out_in_pano(),.out_pano_x(),.out_pano_y());
    reg check_pixels=1;
    reg pin_vs=0,pin_start=0;
    always @(posedge pc) begin
        #1;
        if(rst && check_pixels && n>=8 && n<=10 && {sof[0],left.frame_vsync}!=={pin_start,pin_vs}) begin
            $display("tb_dvp_sync_mon FAIL registered SOF/VSYNC latency"); $finish;
        end
        pin_start=vs[0] && !pin_vs; pin_vs=vs[0];
    end
    always @(negedge pc) if(rst && check_pixels) begin
        if(rgb_valid && patch_count<12) begin
            if(rgb888!==patch_at_rgb[23:0]) begin
                $display("tb_dvp_sync_mon FAIL color patch=%h rgb=%h expected=%h",patch_at_rgb[39:24],rgb888,patch_at_rgb[23:0]); $finish;
            end
            patch_count=patch_count+1;
        end
        if(valid[0]) begin
            if(n<8 || pl!==(n==8 ? patch_at_rx[39:24] : {4'ha,n[3:0],yl[3:0],xl[3:0]}) || xl>=4 || yl>=3) begin
                $display("tb_dvp_sync_mon FAIL left byte pairing/skip n=%d rgb=%h",n,pl); $finish;
            end
            lcount=lcount+1;
        end
        if(valid[1]) begin
            if(n<8 || pr!=={4'h5,n[3:0],yr[3:0],xr[3:0]} || xr>=4 || yr>=3) begin
                $display("tb_dvp_sync_mon FAIL right byte pairing/skip"); $finish;
            end
            rcount=rcount+1;
        end
        ls=ls+sof[0]; rs=rs+sof[1]; le=le+eof[0]; re=re+eof[1];
    end
    task tick; begin @(negedge pc); #1; end endtask
    task event_vs;
        input [1:0] which;
        begin vs=which; repeat(3) tick; vs=0; repeat(4) tick; end
    endtask
    task offset_check;
        input integer amount; input leader;
        integer i;
        begin
            if(amount==0) event_vs(3);
            else begin
                event_vs(leader ? 2 : 1);
                for(i=0;i<amount;i=i+1) begin
                    href=leader ? 2 : 1; repeat(4) tick; href=0; repeat(4) tick;
                end
                event_vs(leader ? 1 : 2);
            end
            repeat(5) tick;
            if(lines!==amount[7:0] || ok!==(amount<=1)) begin
                $display("tb_dvp_sync_mon FAIL offset=%d measured=%d ok=%b",amount,lines,ok); $finish;
            end
        end
    endtask
    reg watch_skew=0;
    integer skew_samples=0;
    always @(negedge cc) if(watch_skew) begin
        if(ok!==1'b1) begin $display("tb_dvp_sync_mon FAIL sync glitch at zero-line skew"); $finish; end
        skew_samples=skew_samples+1;
    end
    initial if ($test$plusargs("A_DIRECTED")) begin
        wait(directed_done);
        $display("tb_dvp_sync_mon PASS directed");
        $finish;
    end
    initial if (!$test$plusargs("A_DIRECTED")) begin
        repeat(5) tick; rst=1; init_done=1; repeat(5) tick;
        for(n=0;n<11;n=n+1) begin
            event_vs(3);
            for(y=0;y<3;y=y+1) begin
                for(x=0;x<4;x=x+1) begin
                    a={4'ha,n[3:0],y[3:0],x[3:0]}; b={4'h5,n[3:0],y[3:0],x[3:0]};
                    if(n==8) a=camera_patch({y[0],x[1:0]})>>24;
                    href={(n!=9 || y!=2 || x!=3),(n!=10 || y!=2 || x!=3)};
                    dl=a[15:8]; dr=b[15:8]; tick; dl=a[7:0]; dr=b[7:0]; tick;
                end
                href=0; repeat(4) tick;
            end
        end
        event_vs(3); repeat(22) tick;
        if(patch_count!=12 || lcount!=35 || rcount!=35 || ls!=4 || rs!=4 || le!=2 || re!=2 ||
           latch_err!==3 || fps==0 || (^fps)===1'bx) begin
            $display("tb_dvp_sync_mon FAIL counts %d %d sof %d %d eof %d %d drop=%b fps=%d",lcount,rcount,ls,rs,le,re,latch_err,fps); $finish;
        end
        clear=1; repeat(3) tick; clear=0; repeat(4) tick;
        if(latch_err!==0) begin $display("tb_dvp_sync_mon FAIL clear"); $finish; end
        check_pixels=0;
        // Train the line timer again after clear, before asking the monitor
        // to classify the following non-coincident VSYNC edges.
        href=3; repeat(4) @(negedge cc); href=0; repeat(12) @(negedge cc);
        href=3; repeat(4) @(negedge cc); href=0; repeat(6) @(negedge cc);
        offset_check(0,0); offset_check(1,0); offset_check(2,0);
        offset_check(1,1); offset_check(2,1); offset_check(0,0);
        @(negedge cc); watch_skew=1; vs=1; repeat(3) @(negedge cc); vs=0;
        repeat(2) @(negedge cc); vs=2; repeat(3) @(negedge cc); vs=0;
        repeat(4) @(negedge cc); #1; watch_skew=0;
        if(skew_samples<11 || lines!==0) begin $display("tb_dvp_sync_mon FAIL skew coverage"); $finish; end
        event_vs(1); repeat(35) @(negedge cc);
        if(ok!==0 || lines!==0) begin $display("tb_dvp_sync_mon FAIL missing peer timeout"); $finish; end
        event_vs(2); event_vs(3);
        if(ok!==1) begin $display("tb_dvp_sync_mon FAIL recovery after timeout"); $finish; end
        // Neither eye produces another boundary. Wait long enough to include a
        // complete empty FPS window, even when the last frame arrived mid-window.
        repeat(1024) @(negedge cc);
        if(fps!==0 || ok!==0) begin
            $display("tb_dvp_sync_mon FAIL stopped cameras fps=%0d sync_ok=%b",fps,ok); $finish;
        end
        event_vs(3);
        if(ok!==1) begin $display("tb_dvp_sync_mon FAIL recovery after both cameras stopped"); $finish; end
        event_vs(1); event_vs(1); event_vs(2);
        if(ok!==0) begin $display("tb_dvp_sync_mon FAIL unequal frame counts"); $finish; end
        wait(blank_done && directed_done);
        $display("tb_dvp_sync_mon PASS RGB565_patches=12 skipped=8 each_pixels=35 tested_offsets=0,1,2 both_leads=1 drop_latch_clear=2 zero_line_skew_cycles=5 glitches=0 timeout_recovered=1 stopped_pair_recovered=1 VBLANK_500x480=8");
        $finish;
    end
endmodule

module check_monitor_recovery(output reg done);
    localparam WINDOW=4096, LINE=12, PEER_TIMEOUT=WINDOW/30;
    reg clk=0,rst=0,init_done=0,clear=0;
    reg [1:0] vs=0,href=0;
    wire ok;
    wire [1:0] drop;
    cam_sync_mon #(WINDOW) dut(.clk_ctrl(clk),.rst_ctrl_n(rst),.clr_err_pulse(clear),
        .cam_l_vsync(vs[0]),.cam_r_vsync(vs[1]),.cam_l_href(href[0]),.cam_r_href(href[1]),
        .rx_drop_err_l(1'b0),.rx_drop_err_r(1'b0),.cam_sync_ok(ok),.cam_sync_line_err(),
        .cam_init_done(init_done),.cam_fps_val(),.cam_drop_err_l(drop[0]),.cam_drop_err_r(drop[1]));
    always #10 clk=~clk;
    integer group_no,idx,selected;
    reg guard_high=0,guard_unlocked=0;
    reg [1:0] boundary_edges,boundary_wait;
    always @(negedge clk) begin
        if (guard_high && ok!==1'b1) begin
            $display("tb_dvp_sync_mon FAIL A%0d.%0d healthy pair glitch cycles=%0d",group_no,idx,dut.cycles); $finish;
        end
        if (guard_unlocked && (ok!==1'b0 || dut.align_pair!==1'b1)) begin
            $display("tb_dvp_sync_mon FAIL A%0d.%0d acquired in uncalibrated VBP",group_no,idx); $finish;
        end
    end
    always @(posedge clk) if (dut.cycles==WINDOW-1) begin
        boundary_edges={dut.rv,dut.lv};
        boundary_wait=dut.waiting;
    end
    task ticks(input integer count);
        repeat(count) @(negedge clk);
    endtask
    task pulse(input [1:0] eyes);
        begin vs=eyes; ticks(1); vs=0; end
    endtask
    task restart;
        begin
            guard_high=0; guard_unlocked=0; init_done=0; rst=0; clear=0; vs=0; href=0;
            ticks(4); rst=1; ticks(4); init_done=1; ticks(4);
        end
    endtask
    task train;
        begin
            href=3; ticks(2); href=0; ticks(LINE-2); href=3; ticks(2); href=0; ticks(4);
            if(dut.period_valid!==1'b1) begin $display("tb_dvp_sync_mon FAIL A line period not learned"); $finish; end
        end
    endtask
    task split_pair(input [1:0] first_eye,input integer skew);
        begin pulse(first_eye); ticks(skew-1); pulse(2'b11 ^ first_eye); ticks(3); end
    endtask
    task at_cycle(input integer sample_cycle,input [1:0] eyes);
        // Pins enter meta and sync before the consuming edge detector.
        begin
            while(dut.cycles!=(sample_cycle+WINDOW-2)%WINDOW) ticks(1);
            pulse(eyes);
        end
    endtask
    task expect_state(input expected_ok,input [1:0] expected_drop);
        if(ok!==expected_ok || drop!==expected_drop) begin
            $display("tb_dvp_sync_mon FAIL A%0d.%0d ok=%b expected=%b drop[RL]=%b expected=%b",
                group_no,idx,ok,expected_ok,drop,expected_drop); $finish;
        end
    endtask
    integer lag;
    reg [1:0] first,missing;
    initial begin
        done=0;
        if(!$value$plusargs("A_CASE=%d",selected)) selected=0;
        group_no=1;
        if(selected==0 || selected==1) for(idx=0;idx<32;idx=idx+1) begin
            restart;
            if(idx>=16) begin
                train; pulse(3); ticks(3); expect_state(1,0);
                clear=1; ticks(1); clear=0; ticks(3);
            end
            // One isolated left HREF cannot establish a period.
            href=1; ticks(2); href=0; ticks(4);
            if(dut.period_valid!==1'b0) begin $display("tb_dvp_sync_mon FAIL A1 stale line calibration"); $finish; end
            guard_unlocked=1;
            first=idx%2==0 ? 1 : 2;
            lag=3+(idx%16)/2;
            split_pair(first,lag*LINE);
            expect_state(0,0); guard_unlocked=0;
            train; split_pair(first,LINE); expect_state(1,0);
            $display("A1 blind then trained after_clear=%0d leader=%b blank_lines=%0d recovered=%b",idx>=16,first,lag,ok);
        end
        group_no=2;
        if(selected==0 || selected==2) for(idx=0;idx<4;idx=idx+1) begin
            restart; train; pulse(3); ticks(3); expect_state(1,0);
            missing=idx%2==0 ? 1 : 2;
            ticks(17); pulse(2'b11 ^ missing);
            if(idx<2) begin
                // Only one side continues, including repeated unilateral boundaries.
                repeat(5) begin ticks(62); pulse(2'b11 ^ missing); end
                ticks(PEER_TIMEOUT+4); expect_state(0,missing);
                repeat(16) begin ticks(250); pulse(2'b11 ^ missing); end
                ticks(PEER_TIMEOUT+4); expect_state(0,missing);
            end else begin
                // One side emits a final extra VSYNC before both go silent.
                ticks(PEER_TIMEOUT+4); expect_state(0,missing);
                ticks(WINDOW); expect_state(0,3); missing=3;
            end
            split_pair(1,LINE); expect_state(1,missing);
            pulse(3); ticks(3); expect_state(1,missing);
            init_done=0; ticks(3); expect_state(0,missing); init_done=1; ticks(4);
            pulse(3); ticks(3); expect_state(1,missing);
            clear=1; ticks(1); clear=0; ticks(3); expect_state(0,0);
            $display("A2 stream stop staggered=%0d extra_or_live_eye=%b recovered=1 sticky_until_clear=%b",idx>=2,idx%2==0?2'b10:2'b01,missing);
        end
        group_no=3;
        if(selected==0 || selected==3) for(idx=0;idx<7;idx=idx+1) begin
            restart; train;
            // Last good pair is exactly at the end of the previous window.
            at_cycle(WINDOW-1,3); ticks(3); expect_state(1,0); guard_high=1;
            first=idx%2==1 ? 2 : 1;
            if(idx==0) at_cycle(WINDOW-1,3);
            else if(idx<=2) begin at_cycle(WINDOW-1,first); ticks(4); pulse(2'b11 ^ first); end
            else if(idx<=4) begin at_cycle(WINDOW-3,first); ticks(4); pulse(2'b11 ^ first); end
            else begin at_cycle(WINDOW-6,first); ticks(4); pulse(2'b11 ^ first); end
            ticks(5);
            if(idx==0 && {boundary_edges,boundary_wait}!==4'b1100 ||
               idx>=1 && idx<=2 && (boundary_edges!==first || boundary_wait!==0) ||
               idx>=3 && idx<=4 && (boundary_edges!==0 || boundary_wait!=={first[0],first[1]}) ||
               idx>=5 && (boundary_edges!==(2'b11 ^ first) || boundary_wait!=={first[0],first[1]})) begin
                $display("tb_dvp_sync_mon FAIL A3.%0d stimulus missed boundary edges=%b waiting=%b",idx,boundary_edges,boundary_wait); $finish;
            end
            guard_high=0; expect_state(1,0);
            $display("A3 window boundary case=%0d edges[RL]=%b waiting[LR]=%b glitches=0",idx,boundary_edges,boundary_wait);
        end
        group_no=4;
        if(selected==0 || selected==4) for(idx=0;idx<3;idx=idx+1) begin
            restart; train; pulse(3); ticks(3); expect_state(1,0);
            at_cycle(idx==0?3:idx==1?WINDOW/2:WINDOW-3,3);
            ticks(3); expect_state(1,0);
            // One ticker after the synchronized pair has already elapsed.
            ticks(WINDOW-1); expect_state(0,3);
            pulse(3); ticks(3); expect_state(1,3);
            $display("A4 both quiet phase_case=%0d lost_by_ticks=%0d recovered=1",idx,WINDOW);
        end
        done=1;
    end
endmodule

module check_vblank_skew(output reg done);
`ifdef FAST_SIM
    localparam LINE_NS=1000, ACTIVE_NS=800, FRAME_ROWS=16;
`else
    localparam LINE_NS=33333, ACTIVE_NS=26667, FRAME_ROWS=480;
`endif
    reg clk=0,rst=0;
    reg [1:0] vs=0,href=0;
    wire ok;
    wire [7:0] lines;
    always #10 clk=~clk;
    cam_sync_mon monitor(.clk_ctrl(clk),.rst_ctrl_n(rst),.clr_err_pulse(1'b0),
        .cam_l_vsync(vs[0]),.cam_r_vsync(vs[1]),.cam_l_href(href[0]),.cam_r_href(href[1]),
        .rx_drop_err_l(1'b0),.rx_drop_err_r(1'b0),.cam_sync_ok(ok),.cam_sync_line_err(lines),
        .cam_init_done(1'b1),.cam_fps_val(),.cam_drop_err_l(),.cam_drop_err_r());
    time left_vs,right_vs,elapsed;
    integer href_edges=0;
    always @(posedge vs[0]) left_vs=$time;
    always @(posedge vs[1]) right_vs=$time;
    always @(posedge href[0] or posedge href[1]) href_edges=href_edges+1;
    task automatic eye_frame;
        input integer eye,delay_lines;
        integer row;
        begin
            #(delay_lines*LINE_NS);
            vs[eye]=1; #(2*LINE_NS); vs[eye]=0; #(8*LINE_NS);
            for(row=0;row<FRAME_ROWS;row=row+1) begin
                href[eye]=1; #(ACTIVE_NS); href[eye]=0; #(LINE_NS-ACTIVE_NS);
            end
            #(10*LINE_NS);
        end
    endtask
    task check_pair;
        input integer leader,lag;
        integer previous_edges;
        begin
            previous_edges=href_edges;
            fork
                eye_frame(0,leader==0 ? 0 : lag);
                eye_frame(1,leader==0 ? lag : 0);
                begin
                    #(lag*LINE_NS+200);
                    elapsed=left_vs>right_vs ? left_vs-right_vs : right_vs-left_vs;
                    if(elapsed!=lag*LINE_NS || href_edges!=previous_edges ||
                       lines!==lag[7:0] || ok!==(lag<=1)) begin
                        $display("tb_dvp_sync_mon FAIL VBLANK leader=%0d elapsed_ns=%0d expected=%0d lines=%0d ok=%b",leader,elapsed,lag,lines,ok); $finish;
                    end
                    $display("VBLANK leader=%0d lag=%0d elapsed_ns=%0d measured=%0d sync_ok=%b",leader,lag,elapsed,lines,ok);
                end
            join
        end
    endtask
    integer eye;
    initial begin
        done=0; #100 rst=1; #102;
        for(eye=0;eye<2;eye=eye+1) begin
            check_pair(eye,0); check_pair(eye,1); check_pair(eye,2); check_pair(eye,5);
        end
        done=1;
    end
endmodule
