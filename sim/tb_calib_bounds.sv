`timescale 1ns/1ps
module tb_calib_bounds;
    reg signed [12:0] dx;
    reg signed [10:0] dy;
    reg signed [15:0] tilt, shear;
    reg publish;
    wire [559:0] words;
    wire safe;
    auto_calib_geometry dut(.dx_q4(dx),.dy_q4(dy),.tilt_q16(tilt),
        .shear_q16(shear),.final_view(publish),.words(words),.safe(safe));
    integer t, k, n=0, u, v, x, y, e, expected, first, last, extent;
    task check;
        begin
            #1;
            extent=(dy<0?-dy:dy)*8192+(tilt<0?-tilt:tilt)*512;
            expected=(extent<=950272 && dx>=0 && dx<=1536 && dy>=-96 && dy<=96 &&
                      tilt>=-1638 && tilt<=1638 && shear>=-4800 && shear<=4800 &&
                      dx*8192+(shear<0?-shear:shear)*240<200*65536-4096);
            if (safe!==expected[0]) $fatal(1,"safe=%b dx4=%0d dy4=%0d tilt=%0d shear=%0d",safe,dx,dy,tilt,shear);
            if(safe) begin
                if(extent+32768 > 240*(65536-words[0+:28])) $fatal(1,"missing vertical guard");
                if((!publish || shear!=0) && words[0+:28]!=61440) $fatal(1,"probe scale changed");
                for(e=0;e<=1;e=e+1) begin
                    for(x=384;x<=639;x=x+255) for(y=0;y<=479;y=y+479) begin
                        u=$signed(words[252*e+:28])*x+$signed(words[252*e+28+:28])*y+$signed(words[252*e+56+:28]);
                        v=$signed(words[252*e+84+:28])*x+$signed(words[252*e+112+:28])*y+$signed(words[252*e+140+:28]);
                        if(u<0 || u>=639*65536 || v<0 || v>=479*65536) $fatal(1,"lost anchor rectangle");
                    end
                end
                if(publish && dy==0 && tilt==0 && shear==0) begin
                    first=words[140+:28];
                    last=first+479*words[112+:28];
                    if(first>=65536 || (last>>16)!=478) $fatal(1,"lost top/bottom taps");
                end
            end
            n=n+1;
        end
    endtask
    initial begin
        shear=0; tilt=0; dx=1536; publish=1;
        for(k=-96;k<=96;k=k+1) begin dy=k; check; end
        dy=0;
        for(t=-1639;t<=1639;t=t+1) begin tilt=t; check; end
        tilt=0;
        for(k=0;k<=1536;k=k+1) begin
            dx=k;
            for(t=-41;t<=41;t=t+1) begin shear=t*120; check; end
        end
        publish=0; dx=1536; shear=0; check;
        dx=1537; check; dx=-1; check;
        $display("tb_calib_bounds PASS checks=%0d",n);
        $finish;
    end
endmodule
