// dp_seam_finder | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module dp_seam_finder #(
    parameter [9:0]   PANO_H      = `DEF_PANO_H,
    parameter integer OV_MAX_W    = `OV_MAX_W,
    parameter integer DP_DS_SHIFT = `DP_DS_SHIFT
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_dp_seam,

    input  wire [10:0] ov_x_start,
    input  wire [10:0] ov_x_end,

    input  wire        eq_vsync,
    input  wire        eq_de,
    input  wire        eq_in_ov,
    input  wire [10:0] eq_pano_x,
    input  wire [9:0]  eq_pano_y,
    input  wire [23:0] eq_l_rgb,
    input  wire [23:0] eq_r_rgb,

    input  wire [9:0]  seam_rd_y,
    output wire [10:0] seam_x_cur,
    output wire        seam_ready
);

    wire frame_enable;
    stitch_frame_setting #(1,19,0) frame_settings(clk_vout,rst_vout_n,eq_vsync,en_dp_seam,frame_enable);

    localparam COLS=(OV_MAX_W+1)>>DP_DS_SHIFT, ROWS=(PANO_H+1)>>DP_DS_SHIFT;
    localparam [17:0] INF=18'h3ffff;
    localparam IDLE=0, LOAD=1, NEIGHBORS=2, STORE_CELL=3, TRACE_READ=4, TRACE_STEP=5,PREPARE=6;
    wire [11:0] span=ov_x_end>=ov_x_start ? ov_x_end-ov_x_start+12'd1 : 12'd0;
    wire [8:0] columns=(span+1'b1)>>1;
    wire usable_span=span>=33 && span<=OV_MAX_W;
    wire [11:0] offset={1'b0,eq_pano_x}-ov_x_start;
    wire in_grid=eq_de && offset<span && usable_span && eq_pano_y<PANO_H;
    wire [7:0] col_id=in_grid ? offset>>1 : 0;
    wire [8:0] row_id=eq_pano_y>>1;
    wire end_col=eq_pano_x==ov_x_end;
    function [7:0] luma;
        input [23:0] rgb;
        begin luma=({2'b0,rgb[23:16]}+({2'b0,rgb[15:8]}<<1)+rgb[7:0])>>2; end
    endfunction
    wire signed [9:0] difference=$signed({1'b0,luma(eq_l_rgb)})-$signed({1'b0,luma(eq_r_rgb)});
    reg signed [9:0] previous;
    wire signed [10:0] gradient=offset==0 ? 0 : difference-previous;
    wire [9:0] energy=eq_in_ov ? (difference<0 ? -difference : difference)+
                                   (gradient<0 ? -gradient : gradient) : 10'd765;
    reg [9:0] first;
    wire [10:0] horizontal=offset[0] ? {1'b0,first}+energy : {energy,1'b0};
    reg [10:0] upper [0:COLS-1];
    reg [9:0] cell_energy [0:COLS-1];
    wire end_cell=in_grid && (offset[0] || end_col);
    wire lower_row=eq_pano_y[0] || eq_pano_y==PANO_H-1;
    reg [10:0] upper_q,horizontal_q;
    reg [7:0] column_q;
    reg odd_q,store_energy;
    wire [11:0] block_sum={1'b0,horizontal_q}+(odd_q ? upper_q : horizontal_q);
    always @(posedge clk_vout) begin
        if(in_grid) begin previous<=difference; first<=energy; end
        if(end_cell && !eq_pano_y[0]) upper[col_id]<=horizontal;
        if(end_cell && lower_row) begin
            if(eq_pano_y[0]) upper_q<=upper[col_id];
            horizontal_q<=horizontal; odd_q<=eq_pano_y[0]; column_q<=col_id;
        end
        if(store_energy) cell_energy[column_q]<=block_sum[11:2];
    end
    always @(posedge clk_vout or negedge rst_vout_n)
        if(!rst_vout_n) store_energy<=0; else store_energy<=end_cell && lower_row;

    // Expand the measured energy over the +/-16px feather footprint. A path
    // grazing an object with a clean center pixel would still blend two images.
    reg [9:0] window [0:15];
    reg [9:0] energy_q;
    reg padded_column;
    wire [9:0] incoming=padded_column ? 10'd0 : energy_q;
    reg [2:0] state;
    wire [9:0] window_max [1:31];
    genvar node;
    generate for(node=0;node<16;node=node+1) begin : energy_leaf
        assign window_max[16+node]=window[node];
    end
    for(node=1;node<16;node=node+1) begin : energy_pair
        assign window_max[node]=window_max[2*node]>window_max[2*node+1] ?
                                window_max[2*node] : window_max[2*node+1];
    end endgenerate
    reg [9:0] peak;
    always @(posedge clk_vout)
        if(state==NEIGHBORS) peak<=incoming>window_max[1] ? incoming : window_max[1];
    reg [8:0] cursor,active_row,rows_done;
    reg [7:0] cell_x,trace_x,best_x;
    reg [17:0] cost [0:COLS-1];
    reg [17:0] left_old,center_old,cost_q,best_cost;
    reg [1:0] predecessor [0:ROWS*COLS-1];
    reg [1:0] trace_dir;
    reg [9:0] active_width;
    wire [17:0] right_old=cell_x+9'd1<active_width ? cost_q : INF;
    reg [8:0] trace_row;
    reg [10:0] seam [0:ROWS-1];
    reg ready,seen,bad_frame,vs_d;
    reg [10:0] path_start,path_end,frame_start,frame_end;
    wire [10:0] center=({1'b0,ov_x_start}+ov_x_end)>>1;
    assign seam_ready=ready && frame_enable && path_start==ov_x_start && path_end==ov_x_end;
    reg [10:0] read_seam;
    reg row_available;
    always @(posedge clk_vout or negedge rst_vout_n)
        if(!rst_vout_n) row_available<=0; else row_available<=seam_rd_y<PANO_H;
    assign seam_x_cur=seam_ready && row_available ? read_seam : center;
    wire go_left=left_old<center_old && left_old<=right_old;
    wire go_right=right_old<center_old && right_old<left_old;
    wire [17:0] minimum=go_left ? left_old : go_right ? right_old : center_old;
    wire [18:0] total={1'b0,minimum}+peak;
    reg feather_fits;
    always @(posedge clk_vout) if(state==NEIGHBORS)
        feather_fits<=cell_x>=8 && cell_x+9'd8<active_width;
    wire [17:0] next_cost=!feather_fits ? INF : active_row==0 ? {8'd0,peak} : total>=INF ? INF : total[17:0];
    wire [8:0] middle=(active_width-1)>>1;
    wire [8:0] distance=cell_x>middle ? cell_x-middle : middle-cell_x;
    wire [8:0] best_distance=best_x>middle ? best_x-middle : middle-best_x;
    wire [10:0] traced=path_start+{trace_x,1'b0};
    reg use_history;
    wire [7:0] load_x=cursor>=8 ? cursor-8 : 0;
    wire [7:0] neighbor_x=cell_x+9'd1<active_width ? cell_x+1'b1 : cell_x;
    wire [8:0] seam_address=state==TRACE_READ ? trace_row : (seam_rd_y>>1);
    wire write_cell=state==STORE_CELL && cursor>=8;
    wire [1:0] direction=active_row==0 ? 2'd0 : go_left ? 2'd1 : go_right ? 2'd2 : 2'd0;
    // Each table has one registered read port and one write port. Only
    // control/valid bits reset; BRAM contents are completely written before use.
    always @(posedge clk_vout) begin
        if(state==LOAD) begin
            padded_column<=cursor>=active_width;
            if(cursor<active_width) energy_q<=cell_energy[cursor];
            cost_q<=cost[load_x];
        end
        else if(state==NEIGHBORS) cost_q<=cost[neighbor_x];
        if(write_cell) begin
            cost[cell_x]<=next_cost;
            predecessor[active_row*COLS+cell_x]<=direction;
        end
        if(state==TRACE_READ) trace_dir<=predecessor[trace_row*COLS+trace_x];
        if(state==TRACE_READ || (seam_ready && seam_rd_y<PANO_H))
            read_seam<=seam[seam_address];
        if(state==TRACE_STEP)
            seam[trace_row]<=!use_history ? traced : read_seam+12'd2<traced ? read_seam+11'd2 :
                             traced+12'd2<read_seam ? read_seam-11'd2 : read_seam;
    end
    integer n;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {state,cursor,active_row,rows_done,cell_x,trace_x,best_x,trace_row}<=0;
            {ready,seen,bad_frame,vs_d,use_history,path_start,path_end,frame_start,frame_end,active_width}<=0;
            {best_cost,left_old,center_old}<=0;
            for(n=0;n<16;n=n+1) window[n]<=0;
        end else begin
            vs_d<=eq_vsync;
            if (!frame_enable) begin state<=IDLE; ready<=0; seen<=0; rows_done<=0; bad_frame<=0; end
            else if (eq_vsync && !vs_d) begin
                if (seen && !bad_frame && rows_done==ROWS && state==IDLE &&
                    frame_start==ov_x_start && frame_end==ov_x_end && usable_span) begin
                    trace_x<=best_x; trace_row<=ROWS-1; state<=TRACE_READ;
                    ready<=seam_ready; use_history<=seam_ready; path_start<=frame_start; path_end<=frame_end;
                end else begin ready<=seam_ready && state!=TRACE_READ && state!=TRACE_STEP; state<=IDLE; end
                seen<=0; bad_frame<=0; rows_done<=0;
            end else begin
                if (in_grid && eq_in_ov) seen<=1;
                if (end_cell && end_col && lower_row) begin
                    if (state!=IDLE || row_id!=rows_done ||
                        (rows_done!=0 && (ov_x_start!=frame_start || ov_x_end!=frame_end))) bad_frame<=1;
                    else begin
                        if (rows_done==0) begin frame_start<=ov_x_start; frame_end<=ov_x_end; end
                        state<=PREPARE; active_row<=row_id; active_width<=columns;
                        cursor<=0; best_cost<=INF; best_x<=0; left_old<=INF;
                        for(n=0;n<16;n=n+1) window[n]<=0;
                    end
                end
                case(state)
                    PREPARE: state<=LOAD;
                    LOAD: begin
                        cell_x<=cursor>=8 ? cursor-8 : 0;
                        state<=NEIGHBORS;
                    end
                    NEIGHBORS: begin
                        center_old<=cost_q;
                        state<=STORE_CELL;
                    end
                    STORE_CELL: begin
                        for(n=1;n<16;n=n+1) window[n]<=window[n-1];
                        window[0]<=incoming;
                        if (cursor>=8) begin
                            if (next_cost<best_cost || (next_cost==best_cost && distance<best_distance)) begin
                                best_cost<=next_cost; best_x<=cell_x;
                            end
                            left_old<=center_old;
                        end
                        if (cursor==active_width+7) begin rows_done<=rows_done+1'b1; state<=IDLE; end
                        else begin cursor<=cursor+1'b1; state<=LOAD; end
                    end
                    TRACE_READ: begin
                        state<=TRACE_STEP;
                    end
                    TRACE_STEP: begin
                        if (trace_row==0) begin ready<=1; state<=IDLE; end
                        else begin
                            trace_row<=trace_row-1'b1;
                            if (trace_dir==1) trace_x<=trace_x-1'b1;
                            if (trace_dir==2) trace_x<=trace_x+1'b1;
                            state<=TRACE_READ;
                        end
                    end
                    default: begin end
                endcase
            end
        end
    end
endmodule
