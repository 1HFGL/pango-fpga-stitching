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
    dvp_rx_channel #(4,3,8) left(pc,rst,init_done,vs[0],href[0],dl,valid[0],pl,xl,yl,sof[0],eof[0],drop[0]);
    dvp_rx_channel #(4,3,8) right(pc,rst,init_done,vs[1],href[1],dr,valid[1],pr,xr,yr,sof[1],eof[1],drop[1]);
    cam_sync_mon #(512) monitor(cc,rst,clear,vs[0],href[0],vs[1],href[1],drop[0],drop[1],
                              ok,lines,fps,latch_err[0],latch_err[1]);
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
        $display("tb_dvp_sync_mon PASS skipped=8 each_pixels=35 tested_offsets=0,1,2 both_leads=1 drop_latch_clear=2 zero_line_skew_cycles=5 glitches=0 timeout_recovered=1");
        $finish;
    end
endmodule
