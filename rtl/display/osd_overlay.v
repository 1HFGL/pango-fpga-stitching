// osd_overlay | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module osd_overlay #(
    parameter [11:0] BOTTOM_Y=`UI_BOT_Y0,
    parameter integer PANO_W=`DEF_PANO_W,PANO_H=`DEF_PANO_H
) (
    input  wire        clk_ctrl,rst_ctrl_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_osd,

    input  wire [1:0]  view_mode,
    input  wire [1:0]  blend_mode,
    input  wire        en_color_comp,
    input  wire        eth_link_up,

    input  wire [7:0]  cam_fps_val,
    input  wire [7:0]  pair_fps_val,out_fps_val,
    input  wire [7:0]  cam_sync_line_err,
    input  wire        cam_sync_ok,
    input  wire [7:0]  stat_luma_diff,

    input  wire        blend_vsync,
    input  wire        blend_hsync,
    input  wire        blend_de,
    input  wire [11:0] blend_x,
    input  wire [11:0] blend_y,
    input  wire        blend_in_pano,
    input  wire [10:0] blend_pano_x,
    input  wire [9:0]  blend_pano_y,
    input  wire [23:0] blend_rgb,
    input  wire [23:0] blend_l_rgb,
    input  wire [23:0] blend_r_rgb,
    input  wire        blend_valid_mask,
    input  wire        blend_on_seam,
    input  wire        blend_dp_used,

    output reg         osd_vsync,
    output reg         osd_hsync,
    output reg         osd_de,
    output reg  [23:0] osd_rgb,
    output reg  [23:0] osd_l_rgb,
    output reg  [23:0] osd_r_rgb,
    output reg         osd_valid_mask,
    output reg         osd_on_seam
);

    wire [1:0] frame_view,frame_blend;
    wire frame_osd,frame_comp;
    stitch_frame_setting #(6,22,8) frame_settings(clk_vout,rst_vout_n,blend_vsync,{en_osd,en_color_comp,blend_mode,view_mode},{frame_osd,frame_comp,frame_blend,frame_view});

    // The bottom bar follows the panorama. Accumulate actual narrow-band pixels for this frame.
    reg dp_this_frame;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) dp_this_frame<=0;
        else if (blend_vsync) dp_this_frame<=0;
        else if (blend_de && blend_in_pano && blend_dp_used) dp_this_frame<=1;
    end

    // ASCII cells contain a 5x7 face centered in an 8x16 grid.
    function [34:0] glyph;
        input [7:0] ch;
        begin
            case(ch)
                "0": glyph=35'h3a33ae62e;
                "1": glyph=35'h11842108e;
                "2": glyph=35'h3a211111f;
                "3": glyph=35'h78217043e;
                "4": glyph=35'h8ca97c42;
                "5": glyph=35'h7e10f043e;
                "6": glyph=35'h3a10f462e;
                "7": glyph=35'h7c2222108;
                "8": glyph=35'h3a317462e;
                "9": glyph=35'h3a317842e;
                "A": glyph=35'h3a31fc631;
                "B": glyph=35'h7a31f463e;
                "C": glyph=35'h3e108420f;
                "D": glyph=35'h7a318c63e;
                "E": glyph=35'h7e10f421f;
                "F": glyph=35'h7e10f4210;
                "G": glyph=35'h3e10bc62f;
                "H": glyph=35'h4631fc631;
                "I": glyph=35'h38842108e;
                "J": glyph=35'h1c4214a4c;
                "K": glyph=35'h4654c5251;
                "L": glyph=35'h42108421f;
                "M": glyph=35'h4775ac631;
                "N": glyph=35'h4739ace71;
                "O": glyph=35'h3a318c62e;
                "P": glyph=35'h7a31f4210;
                "R": glyph=35'h7a31f5251;
                "S": glyph=35'h3e107043e;
                "T": glyph=35'h7c8421084;
                "U": glyph=35'h46318c62e;
                "V": glyph=35'h46318c544;
                "W": glyph=35'h4631ad6aa;
                "X": glyph=35'h462a22a31;
                "Y": glyph=35'h462a21084;
                default: glyph=0;
            endcase
        end
    endfunction
    // One request per blank; the source captures all 33 bits together and
    // holds the mailbox through both synchronizer clocks and the acknowledgement.
    reg request,ack,seen_ack,vs_d;
    reg [1:0] req_ctrl,ack_video;
    reg [32:0] mailbox;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin req_ctrl<=0; ack<=0; mailbox<=0; end
        else begin
            req_ctrl<={req_ctrl[0],request};
            if(req_ctrl[1]!=ack) begin
                mailbox<={out_fps_val,pair_fps_val,cam_fps_val,cam_sync_line_err,cam_sync_ok}; ack<=req_ctrl[1];
            end
        end
    end
    reg [7:0] fps,pair_fps,cap_fps,delta,lines;
    reg healthy,link;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {fps,pair_fps,cap_fps,delta,lines,healthy,link,request,ack_video,seen_ack,vs_d}<=0;
        end else begin
            vs_d<=blend_vsync; ack_video<={ack_video[0],ack};
            if(blend_vsync && !vs_d && request==ack_video[1]) request<=!request;
            if(blend_vsync) begin
                delta<=stat_luma_diff; link<=eth_link_up;
                if(ack_video[1]!=seen_ack) begin
                    {fps,pair_fps,cap_fps,lines,healthy}<=mailbox; seen_ack<=ack_video[1];
                end
            end
        end
    end
    wire [11:0] fps_bcd,lines_bcd,delta_bcd;
    stitch_bcd8 fps_digits(clk_vout,rst_vout_n,blend_vsync,fps,fps_bcd);
    wire [11:0] pair_bcd,cap_bcd;
    stitch_bcd8 pair_digits(clk_vout,rst_vout_n,blend_vsync,pair_fps,pair_bcd);
    stitch_bcd8 cap_digits(clk_vout,rst_vout_n,blend_vsync,cap_fps,cap_bcd);
    stitch_bcd8 sync_digits(clk_vout,rst_vout_n,blend_vsync,lines,lines_bcd);
    stitch_bcd8 diff_digits(clk_vout,rst_vout_n,blend_vsync,delta,delta_bcd);
    wire top_bar=blend_y<`UI_TOP_H;
    wire [11:0] text_y=top_bar ? blend_y-12'd16 : blend_y-BOTTOM_Y-12'd16;
    wire [7:0] cell_no=blend_x[10:3];
    reg [7:0] symbol;
    always @* begin
        symbol=" ";
        if (top_bar) begin
            case(cell_no)
                2: symbol="O";
                3: symbol="U";
                4: symbol="T";
                6: symbol="0"+fps_bcd[11:8];
                7: symbol="0"+fps_bcd[7:4];
                8: symbol="0"+fps_bcd[3:0];
                12: symbol="S";
                13: symbol="Y";
                14: symbol="N";
                15: symbol="C";
                17: symbol="0"+lines_bcd[11:8];
                18: symbol="0"+lines_bcd[7:4];
                19: symbol="0"+lines_bcd[3:0];
                21: symbol="L";
                23: symbol=healthy ? "Y" : "N";
                28: symbol="D";
                29: symbol="I";
                30: symbol="F";
                31: symbol="F";
                33: symbol="0"+delta_bcd[11:8];
                34: symbol="0"+delta_bcd[7:4];
                35: symbol="0"+delta_bcd[3:0];
                39: symbol="E";
                40: symbol="T";
                41: symbol="H";
                43: symbol=link ? "U" : "D";
                44: symbol=link ? "P" : "O";
                45: symbol=link ? " " : "W";
                46: symbol=link ? " " : "N";
                49: symbol="P";
                50: symbol="A";
                51: symbol="I";
                52: symbol="R";
                54: symbol="0"+pair_bcd[11:8];
                55: symbol="0"+pair_bcd[7:4];
                56: symbol="0"+pair_bcd[3:0];
                60: symbol="C";
                61: symbol="A";
                62: symbol="P";
                64: symbol="0"+cap_bcd[11:8];
                65: symbol="0"+cap_bcd[7:4];
                66: symbol="0"+cap_bcd[3:0];
                default: symbol=" ";
            endcase
        end else begin
            case(cell_no)
                2: symbol="V";
                3: symbol="I";
                4: symbol="E";
                5: symbol="W";
                7: symbol="0"+frame_view;
                12: symbol="B";
                13: symbol="L";
                14: symbol="E";
                15: symbol="N";
                16: symbol="D";
                18: symbol="0"+frame_blend;
                23: symbol="C";
                24: symbol="O";
                25: symbol="L";
                26: symbol="O";
                27: symbol="R";
                29: symbol="0"+frame_comp;
                34: symbol="D";
                35: symbol="P";
                37: symbol="0"+dp_this_frame;
                42: symbol="O";
                43: symbol="S";
                44: symbol="D";
                46: symbol="0"+frame_osd;
                51: symbol="E";
                52: symbol="T";
                53: symbol="H";
                55: symbol="0"+link;
                default: symbol=" ";
            endcase
        end
    end
    wire [34:0] face=glyph(symbol);
    wire [2:0] xbit=blend_x[2:0],ybit=text_y[3:1];
    reg ink;
    always @* begin
        ink=0;
        if(text_y<14 && xbit>=1 && xbit<=5) ink=face[(6-ybit)*5+5-xbit];
    end
    wire [23:0] bar_rgb=ink ? 24'hffffff : top_bar ? 24'h153148 : 24'h203948;
    wire bar=blend_de && (top_bar || blend_y>=BOTTOM_Y);
    localparam RAIL_TOP=412*PANO_W/1024, LAST_X=PANO_W-1;
    localparam [23:0] RAIL_SLOPE=(64'd480*PANO_W*65536)/(2048*PANO_H);
    localparam THICK=(3*PANO_W+512)/1024>0 ? (3*PANO_W+512)/1024 : 1;
    localparam BOX_LEFT=24*PANO_W/1024, BOX_RIGHT=160*PANO_W/1024;
    localparam BOX_TOP=156*PANO_H/480, BOX_BOTTOM=300*PANO_H/480;
    localparam GUIDE_TOP=160*PANO_H/480, LINE1=232*PANO_H/480, LINE2=320*PANO_H/480, LINE3=416*PANO_H/480;
    localparam YELLOW_Y=270*PANO_H/480, RED_Y=380*PANO_H/480;
    wire [10:0] px=blend_pano_x;
    wire [9:0] py=blend_pano_y;
    wire [33:0] incline=py*RAIL_SLOPE;
    wire [10:0] rail=RAIL_TOP-(incline>>16),mirror=LAST_X-rail;
    wire guides=py>GUIDE_TOP && ((px>=rail && px<rail+THICK) || (px<=mirror && px+THICK>mirror) ||
               ((py==LINE1 || py==LINE2 || py==LINE3) && px>=rail && px<=mirror));
    wire box_x=(px>=BOX_LEFT && px<=BOX_RIGHT) || (px>=LAST_X-BOX_RIGHT && px<=LAST_X-BOX_LEFT);
    wire blind=box_x && (py==BOX_TOP || py==BOX_BOTTOM || (py>BOX_TOP && py<BOX_BOTTOM &&
               (px==BOX_LEFT || px==BOX_RIGHT || px==LAST_X-BOX_RIGHT || px==LAST_X-BOX_LEFT)));
    wire [23:0] guide_rgb=blind || py>=RED_Y ? 24'hff3838 : py>=YELLOW_Y ? 24'hffce38 : 24'h38ed88;
    wire [23:0] scene=blend_in_pano && frame_osd && (guides || blind) ? guide_rgb : blend_rgb;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {osd_vsync,osd_hsync,osd_de,osd_rgb,osd_l_rgb,osd_r_rgb,osd_valid_mask,osd_on_seam}<=0;
        end else begin
            {osd_vsync,osd_hsync,osd_de}<={blend_vsync,blend_hsync,blend_de};
            if (bar) osd_rgb<=bar_rgb;
            else case (frame_view)
                `VIEW_LEFT:  osd_rgb<=blend_l_rgb;
                `VIEW_RIGHT: osd_rgb<=blend_r_rgb;
                default:     osd_rgb<=scene;
            endcase
            osd_l_rgb<=bar ? bar_rgb : blend_l_rgb;
            osd_r_rgb<=bar ? bar_rgb : blend_r_rgb;
            osd_valid_mask<=blend_valid_mask && !bar;
            osd_on_seam<=blend_on_seam && !bar;
        end
    end
endmodule
