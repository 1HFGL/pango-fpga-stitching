`timescale 1ns/1ps
`include "stitch_params.vh"
// Replay only the 112x112 measurement windows. No OSD pixels are generated.
module tb_veg_replay;
    reg clk=0, rst_n=0, vs=0, fresh=0, de=0;
    reg [10:0] x=0;
    reg [9:0] y=0;
    reg [24:0] word_in=0;
    wire [125:0] cov0, cov1;
    wire [17:0] valid0, valid1;
    always #1 clk=~clk;
    `define PORTS .clk_vout(clk), .rst_vout_n(rst_n), .blend_vsync(vs), .scan_vsync(vs), \
        .blend_de(de), .blend_in_pano(de), .blend_valid_mask(word_in[24]), \
        .blend_pano_x(x), .blend_pano_y(y), .blend_rgb(word_in[23:0]), \
        .view_mode(`VIEW_PANO), .auto_busy(1'b0), .geometry_changed(1'b0), \
        .disp_fresh_toggle(fresh), .base_confirm(1'b0)
    veg_monitor #(.FIELD_MODE(0), .PANO_W(1024), .PANO_H(480)) legacy (
        `PORTS, .veg_cell_cov(cov0), .veg_cell_valid(valid0));
    veg_monitor #(.FIELD_MODE(1), .PANO_W(1024), .PANO_H(480)) field (
        `PORTS, .veg_cell_cov(cov1), .veg_cell_valid(valid1));
    `undef PORTS
    task frame_boundary;
        begin
            de=0;
            @(negedge clk);
            vs=1;
            repeat(2) @(negedge clk);
            fresh=~fresh;
            repeat(600) @(negedge clk);
            vs=0;
            repeat(4) @(negedge clk);
        end
    endtask
    integer fr, n, fd, row, col, i, j, k, rc;
    initial begin
        fd=$fopen("pixels.hex","r");
        if (!fd || !$value$plusargs("frames=%d",n)) $finish;
        repeat(5) @(negedge clk);
        rst_n=1;
        frame_boundary;
        for (fr=0;fr<n;fr=fr+1) begin
            for(row=0;row<3;row=row+1)
                for(i=0;i<112;i=i+1)
                    for(col=0;col<6;col=col+1)
                        for(j=0;j<112;j=j+1) begin
                            de=1;
                            x=136+col*128+j;
                            y=56+row*128+i;
                            rc=$fscanf(fd,"%h",word_in);
                            if(rc!=1) $finish;
                            @(negedge clk);
                        end
            frame_boundary;
            for(k=0;k<18;k=k+1)
                $display("CELL %0d %0d %b %0d %b %0d",fr,k,valid0[k],cov0[k*7+:7],valid1[k],cov1[k*7+:7]);
        end
        $fclose(fd);
        $display("REPLAY DONE");
        $finish;
    end
endmodule
