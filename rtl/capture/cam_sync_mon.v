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
    output reg        cam_drop_err_r,
    input  wire       cam_init_done
);

    reg [5:0] meta, sync, delayed;
    wire [5:0] rising = sync & ~delayed;
    wire lv = rising[5], rv = rising[4];
    reg [15:0] frames_l, frames_r;
    reg [1:0] waiting;
    reg align_pair;
    reg [7:0] lines, fps;
    localparam TIMEOUT=ONE_SEC_CYC/30<32 ? 32 : ONE_SEC_CYC/30;
    reg [31:0] cycles,timeout_ticks;
    // Interval and comparison limit are encoded as ticks minus one.
    // 16 bits cover 1.31 ms at the board's 50 MHz control clock.
    reg [15:0] href_age,line_limit,wait_limit,wait_ticks;
    reg [16:0] elapsed_ticks;
    reg have_href,period_valid,timed_pair;
    wire [16:0] line_ticks={1'b0,line_limit}+17'd1;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin {href_age,line_limit,have_href,period_valid}<=0; end
        else if (!cam_init_done) begin have_href<=0; period_valid<=0; href_age<=0; end
        else if(lv || sync[5] || waiting!=0) begin href_age<=0; have_href<=0; end
        else if(rising[3]) begin
            if(have_href && href_age!=0 && !(&href_age)) begin
                line_limit<=href_age; period_valid<=1;
            end
            href_age<=0; have_href<=1;
        end else if(!(&href_age)) href_age<=href_age+1'b1;
    end
    wire line_edge = (waiting[1] && rising[3]) || (waiting[0] && rising[2]);
    wire carry=wait_ticks==wait_limit;
    wire count_line=timed_pair ? carry : line_edge;
    wire [7:0] measured = (count_line && !(&lines)) ? lines+1'b1 : lines;
    // Enforce strict <= 1.0 line (+4 clk_ctrl = 80 ns CDC jitter margin) rather than 1.499 lines.
    wire [16:0] strict_limit = {1'b0,wait_limit}+17'd5;
    wire over_one_line = timed_pair && (elapsed_ticks > strict_limit);
    wire [7:0] reported_err = (over_one_line && measured<=`SYNC_MAX_LINE_ERR) ? (`SYNC_MAX_LINE_ERR+8'd1) : measured;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            {meta,sync,delayed,frames_l,frames_r,waiting,lines,fps,cycles,timeout_ticks} <= 0;
            {wait_limit,wait_ticks,timed_pair,elapsed_ticks}<=0;
            align_pair<=1;
            {cam_fps_val,cam_sync_ok,cam_sync_line_err,cam_drop_err_l,cam_drop_err_r} <= 0;
        end else if (!cam_init_done) begin
            {meta,sync,delayed,frames_l,frames_r,waiting,lines,fps,cycles,timeout_ticks} <= 0;
            {wait_limit,wait_ticks,timed_pair,elapsed_ticks}<=0;
            {cam_fps_val,cam_sync_ok,cam_sync_line_err,cam_drop_err_l,cam_drop_err_r} <= 0;
            align_pair<=1;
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
            if(waiting==0 || lv || rv) timeout_ticks<=0;
            else if(timeout_ticks<TIMEOUT) timeout_ticks<=timeout_ticks+1'b1;
            if (clr_err_pulse) begin
                {frames_l,frames_r,waiting,lines,elapsed_ticks,cam_sync_line_err,cam_sync_ok}<=0;
                align_pair<=1;
            end else if (lv && rv) begin
                cam_sync_ok <= align_pair || frames_l == frames_r;
                if (align_pair) begin frames_l<=1; frames_r<=1; align_pair<=0; end
                cam_sync_line_err <= 0;
                waiting <= 0;
                lines <= 0;
                elapsed_ticks <= 0;
            end else if ((waiting[1] && rv) || (waiting[0] && lv)) begin
                waiting <= 0;
                cam_sync_line_err <= reported_err;
                cam_sync_ok <= reported_err <= `SYNC_MAX_LINE_ERR &&
                               (align_pair || frames_l+{15'd0,lv} == frames_r+{15'd0,rv});
                if (align_pair && reported_err <= `SYNC_MAX_LINE_ERR) begin
                    frames_l<=1; frames_r<=1; align_pair<=0;
                end
            end else if (lv || rv) begin
                waiting <= {lv,rv};
                if(waiting!=0) cam_sync_ok<=0;
                lines <= 0;
                // Round to the closest line, while strict_limit caps sync_ok at 1.0 line + CDC margin.
                timed_pair<=period_valid; wait_limit<=line_limit;
                wait_ticks<=line_ticks[16:1]; elapsed_ticks<=17'd1;
            end else if (waiting != 0) begin
                wait_ticks<=carry ? 16'd0 : wait_ticks+1'b1;
                if(!(&elapsed_ticks)) elapsed_ticks<=elapsed_ticks+1'b1;
                lines<=measured;
                if(reported_err>`SYNC_MAX_LINE_ERR || timeout_ticks>=TIMEOUT-1) begin
                    cam_sync_ok<=0; cam_sync_line_err<=reported_err;
                    if(timeout_ticks>=TIMEOUT-1) begin waiting<=0; cam_sync_line_err<=0; end
                end
            end
        end
    end
endmodule
