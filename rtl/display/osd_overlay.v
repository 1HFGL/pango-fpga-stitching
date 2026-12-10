// osd_overlay | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module osd_overlay #(
    parameter [11:0] BOTTOM_Y=`UI_BOT_Y0,
    parameter integer PANO_W=`DEF_PANO_W,PANO_H=`DEF_PANO_H,
    parameter [11:0] BLIND_THRESH=12'd112,
    parameter integer BLIND_HOLD_FRAMES=16
) (
    input  wire        clk_ctrl,rst_ctrl_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_osd,

    input  wire [1:0]  view_mode,
    input  wire [1:0]  blend_mode,
    input  wire        en_color_comp,
    input  wire [1:0]  auto_status_vout,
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
    reg [1:0] cal_status;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {fps,pair_fps,cap_fps,delta,lines,healthy,link,request,ack_video,seen_ack,vs_d}<=0;
            cal_status<=0;
        end else begin
            vs_d<=blend_vsync; ack_video<={ack_video[0],ack};
            if(blend_vsync && !vs_d && request==ack_video[1]) request<=!request;
            if(blend_vsync) begin
                cal_status<=auto_status_vout;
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

    localparam LAST_X=PANO_W-1;
    localparam BOX_LEFT=24*PANO_W/1024, BOX_RIGHT=160*PANO_W/1024;
    localparam BOX_TOP=156*PANO_H/480, BOX_BOTTOM=300*PANO_H/480;
    localparam RIGHT_LEFT=LAST_X-BOX_RIGHT, RIGHT_RIGHT=LAST_X-BOX_LEFT;
    localparam INNER_W=BOX_RIGHT-BOX_LEFT-1, INNER_H=BOX_BOTTOM-BOX_TOP-1;
    localparam CELL_X1=BOX_LEFT+1+INNER_W/4, CELL_X2=BOX_LEFT+1+INNER_W/2;
    localparam CELL_X3=BOX_LEFT+1+3*INNER_W/4;
    localparam CELL_Y1=BOX_TOP+1+INNER_H/4, CELL_Y2=BOX_TOP+1+INNER_H/2;
    localparam CELL_Y3=BOX_TOP+1+3*INNER_H/4;

    function integer ceil_log2;
        input integer value;
        integer remaining;
        begin
            ceil_log2=0;
            for(remaining=value-1;remaining>0;remaining=remaining>>1)
                ceil_log2=ceil_log2+1;
        end
    endfunction
    localparam MAX_CELL_AREA=((INNER_W+3)/4)*((INNER_H+3)/4);
    localparam AREA_SHIFT=ceil_log2(MAX_CELL_AREA), SUM_BITS=AREA_SHIFT+8;
    localparam SIG_SHIFT=AREA_SHIFT+3;
    localparam [3:0] SIG_GAIN=MAX_CELL_AREA>0 ? (1<<SIG_SHIFT)/MAX_CELL_AREA : 8;
    localparam HOLD_BITS=BLIND_HOLD_FRAMES<2 ? 1 : ceil_log2(BLIND_HOLD_FRAMES+1);

    function [7:0] signature;
        input [SUM_BITS-1:0] total;
        reg [SUM_BITS+2:0] extended,scaled;
        begin
            extended={3'b0,total};
            scaled=(extended<<3)+(SIG_GAIN[2] ? extended<<2 : 0)
                                +(SIG_GAIN[1] ? extended<<1 : 0)
                                +(SIG_GAIN[0] ? extended : 0);
            signature=scaled[SIG_SHIFT+:8];
        end
    endfunction

    wire [10:0] px=blend_pano_x;
    wire [9:0] py=blend_pano_y;
    wire blind_enabled=frame_osd && frame_view!=`VIEW_LEFT && frame_view!=`VIEW_RIGHT;
    wire box_sample=blind_enabled && blend_de && blend_in_pano && !blend_vsync && py>BOX_TOP && py<BOX_BOTTOM;
    wire sample_l=box_sample && px>BOX_LEFT && px<BOX_RIGHT;
    wire sample_r=box_sample && px>RIGHT_LEFT && px<RIGHT_RIGHT;
    wire [1:0] cell_row=py<CELL_Y1 ? 2'd0 : py<CELL_Y2 ? 2'd1 : py<CELL_Y3 ? 2'd2 : 2'd3;
    wire [1:0] cell_col_l=px<CELL_X1 ? 2'd0 : px<CELL_X2 ? 2'd1 : px<CELL_X3 ? 2'd2 : 2'd3;
    wire [1:0] cell_col_r=px>LAST_X-CELL_X1 ? 2'd0 : px>LAST_X-CELL_X2 ? 2'd1 : px>LAST_X-CELL_X3 ? 2'd2 : 2'd3;
    wire [9:0] luma_sum={2'b0,blend_rgb[23:16]}+{1'b0,blend_rgb[15:8],1'b0}+{2'b0,blend_rgb[7:0]};
    wire [7:0] y8=luma_sum[9:2];

    reg [SUM_BITS-1:0] curr_l [0:15],curr_r [0:15];
    reg [7:0] prev_sig_l [0:15],prev_sig_r [0:15];
    reg have_prev,sampled,compare_busy;
    reg [3:0] cell_idx;
    reg [11:0] sad_l,sad_r;
    reg [HOLD_BITS-1:0] hold_l,hold_r;
    reg [2:0] blink_cnt;
    wire alert_l=hold_l!=0,alert_r=hold_r!=0;
    wire alert_blink=blink_cnt[2];
    wire frame_blank=blend_vsync && !vs_d;
    wire [3:0] bank_l={cell_row,cell_col_l};
    wire [3:0] bank_r={cell_row,cell_col_r};
    wire [SUM_BITS-1:0] cmp_sum_l=curr_l[cell_idx],cmp_sum_r=curr_r[cell_idx];
    wire [7:0] sig_l=signature(cmp_sum_l),sig_r=signature(cmp_sum_r);
    wire [7:0] old_l=prev_sig_l[cell_idx],old_r=prev_sig_r[cell_idx];
    wire rising_l=sig_l>=old_l,rising_r=sig_r>=old_r;
    wire [7:0] abs_l=(rising_l ? sig_l : old_l)-(rising_l ? old_l : sig_l);
    wire [7:0] abs_r=(rising_r ? sig_r : old_r)-(rising_r ? old_r : sig_r);
    wire [11:0] next_sad_l=sad_l+abs_l,next_sad_r=sad_r+abs_r;
    wire [SUM_BITS-1:0] pixel_sum_l=curr_l[bank_l]+y8,pixel_sum_r=curr_r[bank_r]+y8;

    genvar slot;
    generate for(slot=0;slot<16;slot=slot+1) begin : blind_cells
        always @(posedge clk_vout or negedge rst_vout_n) begin
            if(!rst_vout_n) begin
                curr_l[slot]<=0; curr_r[slot]<=0;
                prev_sig_l[slot]<=0; prev_sig_r[slot]<=0;
            end else if(!blind_enabled) begin
                curr_l[slot]<=0; curr_r[slot]<=0;
            end else if(compare_busy) begin
                if(cell_idx==slot) begin
                    curr_l[slot]<=0; curr_r[slot]<=0;
                    prev_sig_l[slot]<=sig_l; prev_sig_r[slot]<=sig_r;
                end
            end else begin
                if(sample_l && bank_l==slot) curr_l[slot]<=pixel_sum_l;
                if(sample_r && bank_r==slot) curr_r[slot]<=pixel_sum_r;
            end
        end
    end endgenerate
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {have_prev,sampled,compare_busy,cell_idx,sad_l,sad_r,hold_l,hold_r,blink_cnt}<=0;
        end else begin
            if(frame_blank) blink_cnt<=blink_cnt+1'b1;
            if(!blind_enabled) begin
                {have_prev,sampled,compare_busy,hold_l,hold_r}<=0;
            end else if(compare_busy) begin
                sad_l<=next_sad_l; sad_r<=next_sad_r;
                cell_idx<=cell_idx+1'b1;
                if(cell_idx==4'd15) begin
                    compare_busy<=0; have_prev<=1;
                    if(have_prev && next_sad_l>=BLIND_THRESH) hold_l<=BLIND_HOLD_FRAMES[HOLD_BITS-1:0];
                    else if(alert_l) hold_l<=hold_l-1'b1;
                    if(have_prev && next_sad_r>=BLIND_THRESH) hold_r<=BLIND_HOLD_FRAMES[HOLD_BITS-1:0];
                    else if(alert_r) hold_r<=hold_r-1'b1;
                end
            end else if(frame_blank) begin
                sampled<=0; compare_busy<=sampled;
                {cell_idx,sad_l,sad_r}<=0;
                if(!sampled) begin
                    have_prev<=0;
                    if(alert_l) hold_l<=hold_l-1'b1;
                    if(alert_r) hold_r<=hold_r-1'b1;
                end
            end else if(sample_l || sample_r) sampled<=1;
        end
    end

    wire top_bar=blend_y<`UI_TOP_H;
    wire [11:0] text_y=top_bar ? blend_y-12'd16 : blend_y-BOTTOM_Y-12'd16;
    wire [7:0] cell_no=blend_x[10:3];
    wire alert_badge=blind_enabled && (alert_l || alert_r);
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
                70: if(alert_badge) symbol="B";
                71: if(alert_badge) symbol="L";
                72: if(alert_badge) symbol="I";
                73: if(alert_badge) symbol="N";
                74: if(alert_badge) symbol="D";
                76: if(alert_badge) symbol=alert_l ? "L" : "R";
                77: if(alert_badge && alert_l && alert_r) symbol="R";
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
                // First unused bottom-bar cells after ETH. Status is a
                // frame snapshot even when panorama guides are disabled.
                60: if(cal_status!=0) symbol="C";
                61: if(cal_status!=0) symbol="A";
                62: if(cal_status!=0) symbol="L";
                64: case(cal_status)
                    1: symbol="R"; 2: symbol="O"; 3: symbol="F"; default: symbol=" ";
                endcase
                65: case(cal_status)
                    1: symbol="U"; 2: symbol="K"; 3: symbol="A"; default: symbol=" ";
                endcase
                66: case(cal_status)
                    1: symbol="N"; 3: symbol="I"; default: symbol=" ";
                endcase
                67: if(cal_status==3) symbol="L";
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
    localparam RAIL_TOP=412*PANO_W/1024;
    localparam [23:0] RAIL_SLOPE=(64'd480*PANO_W*65536)/(2048*PANO_H);
    localparam THICK=(3*PANO_W+512)/1024>0 ? (3*PANO_W+512)/1024 : 1;
    localparam GUIDE_TOP=160*PANO_H/480, LINE1=232*PANO_H/480, LINE2=320*PANO_H/480, LINE3=416*PANO_H/480;
    localparam YELLOW_Y=270*PANO_H/480, RED_Y=380*PANO_H/480;
    localparam BLIND_W_LIMIT=(BOX_RIGHT-BOX_LEFT+1)/2, BLIND_H_LIMIT=(BOX_BOTTOM-BOX_TOP+1)/2;
    localparam BLIND_LIMIT=BLIND_W_LIMIT<BLIND_H_LIMIT ? BLIND_W_LIMIT : BLIND_H_LIMIT;
    localparam BLIND_THICK=BLIND_LIMIT>=3 ? 3 : BLIND_LIMIT>=1 ? BLIND_LIMIT : 1;
    wire [33:0] incline=py*RAIL_SLOPE;
    wire [10:0] rail=RAIL_TOP-(incline>>16),mirror=LAST_X-rail;
    wire guides=py>GUIDE_TOP && ((px>=rail && px<rail+THICK) || (px<=mirror && px+THICK>mirror) ||
               ((py==LINE1 || py==LINE2 || py==LINE3) && px>=rail && px<=mirror));
    wire box_y=py>=BOX_TOP && py<=BOX_BOTTOM;
    wire edge_y=py==BOX_TOP || py==BOX_BOTTOM;
    wire bold_y=py<BOX_TOP+BLIND_THICK || py>BOX_BOTTOM-BLIND_THICK;
    wire blind_l=box_y && px>=BOX_LEFT && px<=BOX_RIGHT &&
               (edge_y || px==BOX_LEFT || px==BOX_RIGHT ||
                (alert_l && (bold_y || px<BOX_LEFT+BLIND_THICK || px>BOX_RIGHT-BLIND_THICK)));
    wire blind_r=box_y && px>=RIGHT_LEFT && px<=RIGHT_RIGHT &&
               (edge_y || px==RIGHT_LEFT || px==RIGHT_RIGHT ||
                (alert_r && (bold_y || px<RIGHT_LEFT+BLIND_THICK || px>RIGHT_RIGHT-BLIND_THICK)));
    wire [23:0] alert_rgb=alert_blink ? 24'hffce38 : 24'hff3838;
    wire [23:0] blind_rgb=(blind_l && alert_l) || (blind_r && alert_r) ? alert_rgb : 24'h38ed88;
    wire [23:0] guide_rgb=py>=RED_Y ? 24'hff3838 : py>=YELLOW_Y ? 24'hffce38 : 24'h38ed88;
    wire [23:0] scene=blend_in_pano && frame_osd ? (blind_l || blind_r ? blind_rgb : guides ? guide_rgb : blend_rgb) : blend_rgb;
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
