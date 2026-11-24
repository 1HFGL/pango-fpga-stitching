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
    check_vblank_skew blank_cases(blank_done);
    dvp_rx_channel #(4,3,8) left(pc,rst,init_done,vs[0],href[0],dl,valid[0],pl,xl,yl,sof[0],eof[0],drop[0],);
    dvp_rx_channel #(4,3,8) right(pc,rst,init_done,vs[1],href[1],dr,valid[1],pr,xr,yr,sof[1],eof[1],drop[1],);
    cam_sync_mon #(512) monitor(cc,rst,clear,vs[0],href[0],vs[1],href[1],drop[0],drop[1],
                              ok,lines,fps,latch_err[0],latch_err[1],init_done);
    integer n=0,lcount=0,rcount=0,ls=0,rs=0,le=0,re=0;
    integer x,y,k;
    reg [15:0] a,b;
    reg check_pixels=1;
    always @(negedge pc) if(rst && check_pixels) begin
        if(valid[0]) begin
            if(n<8 || pl!=={4'ha,n[3:0],yl[3:0],xl[3:0]} || xl>=4 || yl>=3) begin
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
    initial begin
        repeat(5) tick; rst=1; init_done=1; repeat(5) tick;
        for(n=0;n<11;n=n+1) begin
            event_vs(3);
            for(y=0;y<3;y=y+1) begin
                for(x=0;x<4;x=x+1) begin
                    a={4'ha,n[3:0],y[3:0],x[3:0]}; b={4'h5,n[3:0],y[3:0],x[3:0]};
                    href={(n!=9 || y!=2 || x!=3),(n!=10 || y!=2 || x!=3)};
                    dl=a[15:8]; dr=b[15:8]; tick; dl=a[7:0]; dr=b[7:0]; tick;
                end
                href=0; repeat(4) tick;
            end
        end
        event_vs(3); repeat(22) tick;
        if(lcount!=35 || rcount!=35 || ls!=4 || rs!=4 || le!=2 || re!=2 ||
           latch_err!==3 || fps==0 || (^fps)===1'bx) begin
            $display("tb_dvp_sync_mon FAIL counts %d %d sof %d %d eof %d %d drop=%b fps=%d",lcount,rcount,ls,rs,le,re,latch_err,fps); $finish;
        end
        clear=1; repeat(3) tick; clear=0; repeat(4) tick;
        if(latch_err!==0) begin $display("tb_dvp_sync_mon FAIL clear"); $finish; end
        check_pixels=0;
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
        event_vs(1); event_vs(1); event_vs(2);
        if(ok!==0) begin $display("tb_dvp_sync_mon FAIL unequal frame counts"); $finish; end
        wait(blank_done);
        $display("tb_dvp_sync_mon PASS skipped=8 each_pixels=35 tested_offsets=0,1,2 both_leads=1 drop_latch_clear=2 zero_line_skew_cycles=5 glitches=0 timeout_recovered=1 VBLANK_500x480=8");
        $finish;
    end
endmodule

module check_vblank_skew(output reg done);
    localparam LINE_NS=33333;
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
            for(row=0;row<480;row=row+1) begin
                href[eye]=1; #26667; href[eye]=0; #(LINE_NS-26667);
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
