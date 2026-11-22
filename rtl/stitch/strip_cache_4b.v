// strip_cache_4b | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module strip_cache_4b #(
    parameter [9:0]   CAM_W          = `DEF_CAM_W,
    parameter [9:0]   CAM_H          = `DEF_CAM_H,
    parameter integer WIN_ROWS       = `STRIP_WIN_ROWS,
    parameter integer PREFETCH_AHEAD = 12
) (
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        scan_frame_sof,

    // [冻结边界 1] 与成员 A ddr3_frame_hub 的顺序行预取接口
    output wire        pf_req,
    output wire [9:0]  pf_row_idx,
    input  wire        pf_ack,
    input  wire        pf_pix_valid,
    input  wire [15:0] pf_pix_rgb565,
    input  wire [9:0]  pf_pix_col,
    input  wire [9:0]  pf_pix_row,
    input  wire        pf_row_done,

    // 来自 warp_coord_gen 的读坐标 (Q12.4) 与随路时序
    input  wire signed [`COORD_W-1:0] coord_u,
    input  wire signed [`COORD_W-1:0] coord_v,
    input  wire                       coord_valid,
    input  wire                       coord_vsync,
    input  wire                       coord_hsync,
    input  wire                       coord_de,
    input  wire [11:0]                coord_x,
    input  wire [11:0]                coord_y,
    input  wire                       coord_in_pano,
    input  wire [10:0]                coord_pano_x,
    input  wire [9:0]                 coord_pano_y,

    // 输出至 bilinear_interp 的 2x2 邻域像素 (RGB565) 与小数权重
    output wire [15:0] nbr_p00,
    output wire [15:0] nbr_p10,
    output wire [15:0] nbr_p01,
    output wire [15:0] nbr_p11,
    output wire [3:0]  nbr_u_frac,
    output wire [3:0]  nbr_v_frac,
    output wire        nbr_valid,

    // 随路同步时序 (与 nbr_* 同拍对齐)
    output wire        nbr_vsync,
    output wire        nbr_hsync,
    output wire        nbr_de,
    output wire [11:0] nbr_x,
    output wire [11:0] nbr_y,
    output wire        nbr_in_pano,
    output wire [10:0] nbr_pano_x,
    output wire [9:0]  nbr_pano_y
);

    localparam HALF_W = (CAM_W+1)/2, DEPTH = ((WIN_ROWS+1)/2)*HALF_W;
    reg [WIN_ROWS-1:0] present;
    reg [9:0] tags [0:WIN_ROWS-1];
    reg [10:0] next_row, horizon;
    reg enabled, outstanding, discard_old;
    reg [9:0] src_y,src_x;
    always @* begin
        src_x=0; src_y=0;
        if (rst_vout_n && coord_valid) begin src_x=coord_u[13:4]; src_y=coord_v[13:4]; end
    end
    // The previous scanline's lowest requested row may be revisited at the
    // opposite edge of the next tilted scanline. Reserve its slot and a neighbor.
    reg [9:0] prev_line_min_y,line_min_y;
    reg have_min,have_previous;
    wire line_start=coord_in_pano && coord_pano_x==0;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin prev_line_min_y<=0; line_min_y<=0; have_min<=0; have_previous<=0; end
        else if(scan_frame_sof) begin prev_line_min_y<=0; have_min<=0; have_previous<=0; end
        else if(line_start) begin
            if(have_min) begin prev_line_min_y<=line_min_y; have_previous<=1; end
            have_min<=coord_valid; line_min_y<=src_y;
        end else if(coord_in_pano && coord_valid) begin
            have_min<=1; if(!have_min || src_y<line_min_y) line_min_y<=src_y;
        end
    end
    wire [11:0] protect_limit=have_previous ? prev_line_min_y+WIN_ROWS-1 : WIN_ROWS;
    function [9:0] row_slot;
        input [9:0] row_number;
        integer bit_no;
        reg [10:0] remainder;
        begin
            if((WIN_ROWS & (WIN_ROWS-1))==0) row_slot=row_number & (WIN_ROWS-1);
            else begin
                remainder=0;
                for(bit_no=9;bit_no>=0;bit_no=bit_no-1) begin
                    remainder={remainder[9:0],row_number[bit_no]};
                    if(remainder>=WIN_ROWS) remainder=remainder-WIN_ROWS;
                end
                row_slot=remainder[9:0];
            end
        end
    endfunction
    wire [10:0] target = src_y + PREFETCH_AHEAD;
    assign pf_req = enabled && !outstanding && next_row < CAM_H && next_row <= horizon && next_row < protect_limit;
    assign pf_row_idx = next_row[9:0];
    wire [9:0] write_slot = row_slot(pf_pix_row);
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {enabled,outstanding,discard_old,next_row,horizon,present} <= 0;
        end else if (scan_frame_sof) begin
            enabled <= 1;
            present <= 0;
            next_row <= 0;
            horizon <= WIN_ROWS-1;
            outstanding <= (outstanding || pf_ack) && !pf_row_done;
            discard_old <= (outstanding || pf_ack) && !pf_row_done;
        end else begin
            if (coord_valid && coord_in_pano && target > horizon) horizon <= target;
            if (pf_ack) outstanding <= 1;
            if (pf_pix_valid && !discard_old)
                present[write_slot] <= pf_row_done;
            if (pf_row_done) begin
                outstanding <= 0;
                discard_old <= 0;
                if (!discard_old) next_row <= next_row+1'b1;
            end
        end
    end
    always @(posedge clk_vout)
        if (pf_row_done && !discard_old) tags[write_slot] <= pf_pix_row;

    // Edge replication is used only for the identity preview's last column/row.
    wire [9:0] x1 = src_x == CAM_W-1 ? src_x : src_x+1'b1;
    wire [9:0] y1 = src_y == CAM_H-1 ? src_y : src_y+1'b1;
    reg hit;
    always @* begin
        hit=0;
        if (rst_vout_n && coord_valid)
            hit=present[row_slot(src_y)] && present[row_slot(y1)] &&
                tags[row_slot(src_y)]==src_y && tags[row_slot(y1)]==y1;
    end
    reg [7:0] order;
    reg [15:0] p00,p10,p01,p11;
    // The default 320-pixel bank stride needs a 256 + 64 shift/add.
    // Only set bits of the constant stride survive elaboration at other widths.
    function [14:0] bank_row_base;
        input [9:0] half_row;
        integer bit_no;
        begin
            bank_row_base=0;
            for(bit_no=0;bit_no<10;bit_no=bit_no+1)
                if((HALF_W>>bit_no)&1) bank_row_base=bank_row_base+({5'b0,half_row}<<bit_no);
        end
    endfunction
    wire [15:0] bank_data [0:3];
    localparam BLOCK_DEPTH=DEPTH<1024 ? DEPTH : 1024;
    localparam BLOCK_COUNT=(DEPTH+1023)/1024;
    genvar b,block_idx;
    generate for (b=0;b<4;b=b+1) begin : bank
        wire [9:0] r = (src_y[0] == (b>>1)) ? src_y : y1;
        wire [9:0] x = (src_x[0] == (b&1)) ? src_x : x1;
        wire [14:0] ra = bank_row_base(row_slot(r)>>1)+(x>>1);
        wire [14:0] wa = bank_row_base(write_slot>>1)+(pf_pix_col>>1);
        wire write_bank=pf_pix_valid && !discard_old && {pf_pix_row[0],pf_pix_col[0]}==b;
        wire [15:0] word [0:BLOCK_COUNT-1];
        reg [4:0] read_block;
        always @(posedge clk_vout) read_block<=ra[14:10];
        // A 5120-word logical bank uses five native 1024-word memories.
        for(block_idx=0;block_idx<BLOCK_COUNT;block_idx=block_idx+1) begin : page
            reg [15:0] ram [0:BLOCK_DEPTH-1];
            reg [15:0] q;
            always @(posedge clk_vout) begin
                if(write_bank && wa[14:10]==block_idx) ram[wa[9:0]]<=pf_pix_rgb565;
                q<=ram[ra[9:0]];
            end
            assign word[block_idx]=q;
        end
        if(BLOCK_COUNT==1) begin : single_page
            assign bank_data[b]=word[0];
        end else begin : page_select
            reg [15:0] value;
            integer i;
            always @* begin
                value=0;
                for(i=0;i<BLOCK_COUNT;i=i+1)
                    if(read_block==i) value=word[i];
            end
            assign bank_data[b]=value;
        end
    end endgenerate
    always @(posedge clk_vout) begin
        order <= {src_y[0],src_x[0],src_y[0],x1[0],y1[0],src_x[0],y1[0],x1[0]};
        p00 <= bank_data[order[7:6]];
        p10 <= bank_data[order[5:4]];
        p01 <= bank_data[order[3:2]];
        p11 <= bank_data[order[1:0]];
    end
    assign {nbr_p00,nbr_p10,nbr_p01,nbr_p11} = nbr_valid ? {p00,p10,p01,p11} : 64'd0;
    stitch_delay #(58,2) control(clk_vout,rst_vout_n,
        {hit,coord_u[3:0],coord_v[3:0],coord_vsync, coord_hsync, coord_de, coord_x, coord_y, coord_in_pano, coord_pano_x, coord_pano_y},
        {nbr_valid,nbr_u_frac,nbr_v_frac,nbr_vsync, nbr_hsync, nbr_de, nbr_x, nbr_y, nbr_in_pano, nbr_pano_x, nbr_pano_y});
endmodule
