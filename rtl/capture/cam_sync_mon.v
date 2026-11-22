// cam_sync_mon | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module cam_sync_mon #(
    parameter integer ONE_SEC_CYC = 50_000_000
) (
    input  wire       clk_ctrl,
    input  wire       rst_ctrl_n,
    input  wire       clr_err_pulse,

    input  wire       cam_l_vsync,
    input  wire       cam_l_href,
    input  wire       cam_r_vsync,
    input  wire       cam_r_href,
    input  wire       rx_drop_err_l,
    input  wire       rx_drop_err_r,

    output reg        cam_sync_ok,
    output reg  [7:0] cam_sync_line_err,
    output reg  [7:0] cam_fps_val,
    output reg        cam_drop_err_l,
    output reg        cam_drop_err_r
);

    reg [5:0] meta, sync, delayed;
    wire [5:0] rising = sync & ~delayed;
    wire lv = rising[5], rv = rising[4];
    reg [15:0] frames_l, frames_r;
    reg [1:0] waiting;
    reg [7:0] lines, fps;
    localparam TIMEOUT=ONE_SEC_CYC/30<32 ? 32 : ONE_SEC_CYC/30;
    reg [31:0] cycles,wait_ticks;
    wire line_edge = (waiting[1] && rising[3]) || (waiting[0] && rising[2]);
    wire [7:0] measured = (line_edge && !(&lines)) ? lines+1'b1 : lines;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            {meta,sync,delayed,frames_l,frames_r,waiting,lines,fps,cycles,wait_ticks} <= 0;
            {cam_fps_val,cam_sync_ok,cam_sync_line_err,cam_drop_err_l,cam_drop_err_r} <= 0;
        end else begin
            meta <= {cam_l_vsync,cam_r_vsync,cam_l_href,cam_r_href,rx_drop_err_l,rx_drop_err_r};
            sync <= meta;
            delayed <= sync;
            cam_drop_err_l <= (cam_drop_err_l && !clr_err_pulse) || sync[1];
            cam_drop_err_r <= (cam_drop_err_r && !clr_err_pulse) || sync[0];
            if (lv) frames_l <= frames_l+1'b1;
            if (rv) frames_r <= frames_r+1'b1;
            if (cycles == ONE_SEC_CYC-1) begin
                cycles <= 0;
                cam_fps_val <= (lv && !(&fps)) ? fps+1'b1 : fps;
                fps <= 0;
            end else begin
                cycles <= cycles+1'b1;
                if (lv && !(&fps)) fps <= fps+1'b1;
            end
            if(waiting==0 || lv || rv) wait_ticks<=0;
            else if(wait_ticks<TIMEOUT) wait_ticks<=wait_ticks+1'b1;
            if (lv && rv) begin
                cam_sync_ok <= frames_l == frames_r;
                cam_sync_line_err <= 0;
                waiting <= 0;
                lines <= 0;
            end else if ((waiting[1] && rv) || (waiting[0] && lv)) begin
                waiting <= 0;
                cam_sync_line_err <= measured;
                cam_sync_ok <= measured <= `SYNC_MAX_LINE_ERR &&
                               frames_l+{15'd0,lv} == frames_r+{15'd0,rv};
            end else if (lv || rv) begin
                waiting <= {lv,rv};
                if(waiting!=0) cam_sync_ok<=0;
                lines <= 0;
            end else if (waiting != 0) begin
                lines<=measured;
                if(measured>`SYNC_MAX_LINE_ERR || wait_ticks>=TIMEOUT-1) begin
                    cam_sync_ok<=0; cam_sync_line_err<=measured;
                    if(wait_ticks>=TIMEOUT-1) waiting<=0;
                end
            end
        end
    end
endmodule
