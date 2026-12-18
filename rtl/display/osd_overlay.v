// osd_overlay | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module osd_overlay #(
    parameter [11:0] BOTTOM_Y=`UI_BOT_Y0,
    parameter integer PANO_W=`DEF_PANO_W,PANO_H=`DEF_PANO_H,
    parameter integer OPT_CTRL_EN=0
) (
    input  wire         clk_ctrl,rst_ctrl_n,
    input  wire         clk_vout,
    input  wire         rst_vout_n,
    input  wire         en_osd,

    input  wire [1:0]   view_mode,
    input  wire [1:0]   blend_mode,
    input  wire         en_color_comp,
    input  wire [1:0]   auto_status_vout,
    input  wire         eth_link_up,

    input  wire [7:0]   cam_fps_val,
    input  wire [7:0]   pair_fps_val,out_fps_val,
    input  wire [7:0]   cam_sync_line_err,
    input  wire         cam_sync_ok,
    input  wire [7:0]   stat_luma_diff,

    input  wire [35:0]  veg_cell_state,
    input  wire [125:0] veg_cell_cov,
    input  wire [17:0]  veg_cell_valid,
    input  wire [1:0]   veg_phase,
    input  wire         veg_paused,
    input  wire         veg_base_armed,
    input  wire [6:0]   veg_period,
    input  wire [3:0]   veg_sample_idx,
    input  wire [4:0]   veg_red_cnt,
    input  wire [4:0]   veg_yel_cnt,
    input  wire [4:0]   veg_gry_cnt,

    input  wire         blend_vsync,
    input  wire         blend_hsync,
    input  wire         blend_de,
    input  wire [11:0]  blend_x,
    input  wire [11:0]  blend_y,
    input  wire         blend_in_pano,
    input  wire [10:0]  blend_pano_x,
    input  wire [9:0]   blend_pano_y,
    input  wire [23:0]  blend_rgb,
    input  wire [23:0]  blend_l_rgb,
    input  wire [23:0]  blend_r_rgb,
    input  wire         blend_valid_mask,
    input  wire         blend_on_seam,
    input  wire         blend_dp_used,

    output reg          osd_vsync,
    output reg          osd_hsync,
    output reg          osd_de,
    output reg  [23:0]  osd_rgb,
    output reg  [23:0]  osd_l_rgb,
    output reg  [23:0]  osd_r_rgb,
    output reg          osd_valid_mask,
    output reg          osd_on_seam,

    // Lab-only optical status text & 64-bit bottom telemetry strip (gated by OPT_CTRL_EN)
    input  wire [5:0]   opt_osd_seq,
    input  wire [1:0]   opt_osd_state,
    input  wire [63:0]  opt_telem_frame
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
                "-": glyph=35'h0000f8000;
                "%": glyph=35'h674222173;
                "?": glyph=35'h3a2221004;
                default: glyph=0;
            endcase
        end
    endfunction

    function [3:0] bcd_tens;
        input [6:0] val;
        begin
            if      (val >= 7'd90) bcd_tens = 4'd9;
            else if (val >= 7'd80) bcd_tens = 4'd8;
            else if (val >= 7'd70) bcd_tens = 4'd7;
            else if (val >= 7'd60) bcd_tens = 4'd6;
            else if (val >= 7'd50) bcd_tens = 4'd5;
            else if (val >= 7'd40) bcd_tens = 4'd4;
            else if (val >= 7'd30) bcd_tens = 4'd3;
            else if (val >= 7'd20) bcd_tens = 4'd2;
            else if (val >= 7'd10) bcd_tens = 4'd1;
            else                   bcd_tens = 4'd0;
        end
    endfunction

    function [3:0] bcd_ones;
        input [6:0] val;
        input [3:0] tens;
        begin
            bcd_ones = val - (({3'd0, tens} << 3) + ({3'd0, tens} << 1));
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
    reg [35:0]  veg_state_r;
    // Precompute the decimal digits in blanking. Pixel coordinates select
    // already registered digits instead of feeding a decimal subtractor.
    // A0 is a private display encoding for 100 percent.
    wire [143:0] coverage_bcd;
    reg  [143:0] veg_digits_r;
    genvar cell_no_bcd;
    generate for (cell_no_bcd=0; cell_no_bcd<18; cell_no_bcd=cell_no_bcd+1) begin : digits
        wire [6:0] percent = veg_cell_cov[7*cell_no_bcd+:7];
        wire [3:0] tens = bcd_tens(percent);
        assign coverage_bcd[8*cell_no_bcd+:8] =
            percent >= 7'd100 ? 8'ha0 : {tens,bcd_ones(percent,tens)};
    end endgenerate
    reg [17:0]  veg_valid_r;
    reg [1:0]   veg_phase_r;
    reg         veg_paused_r,veg_armed_r;
    reg [6:0]   veg_period_r;
    reg [3:0]   veg_sample_r;
    reg [4:0]   veg_red_r,veg_yel_r,veg_gry_r;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {fps,pair_fps,cap_fps,delta,lines,healthy,link,request,ack_video,seen_ack,vs_d}<=0;
            cal_status<=0;
            {veg_state_r,veg_digits_r,veg_valid_r,veg_phase_r,veg_paused_r,veg_armed_r,
             veg_period_r,veg_sample_r,veg_red_r,veg_yel_r,veg_gry_r}<=0;
        end else begin
            vs_d<=blend_vsync; ack_video<={ack_video[0],ack};
            if(blend_vsync && !vs_d && request==ack_video[1]) request<=!request;
            if(blend_vsync) begin
                cal_status<=auto_status_vout;
                delta<=stat_luma_diff; link<=eth_link_up;
                veg_state_r<=veg_cell_state; veg_digits_r<=coverage_bcd; veg_valid_r<=veg_cell_valid;
                veg_phase_r<=veg_phase; veg_paused_r<=veg_paused; veg_armed_r<=veg_base_armed;
                veg_period_r<=veg_period; veg_sample_r<=veg_sample_idx;
                veg_red_r<=veg_red_cnt; veg_yel_r<=veg_yel_cnt; veg_gry_r<=veg_gry_cnt;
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

    // 3x6 vegetation grid geometry matching veg_monitor.v
    localparam integer CELL_W  = (PANO_W >= 1024) ? 128 : ((PANO_W >= 384) ? 48 : ((PANO_W >= 192) ? 24 : 16));
    localparam integer CELL_H  = (PANO_H >= 480)  ? 128 : ((PANO_H >= 120) ? 32 : ((PANO_H >= 36)  ? 12 : 4));
    localparam integer GRID_X0 = (PANO_W - 6 * CELL_W) / 2;
    localparam integer GRID_Y0 = (PANO_H - 3 * CELL_H) / 2;
    localparam integer BADGE_EN = (CELL_W >= 64) && (CELL_H >= 32);

    wire [10:0] px = blend_pano_x;
    wire [9:0]  py = blend_pano_y;
    wire in_gx = (px >= GRID_X0) && (px < GRID_X0 + 6 * CELL_W);
    wire in_gy = (py >= GRID_Y0) && (py < GRID_Y0 + 3 * CELL_H);
    wire in_grid = in_gx && in_gy;
    wire [10:0] rx = px - GRID_X0;
    wire [9:0]  ry = py - GRID_Y0;

    reg [2:0] cell_col;
    reg [7:0] lx;
    always @* begin
        if (rx < CELL_W)          begin cell_col = 3'd0; lx = rx[7:0]; end
        else if (rx < 2 * CELL_W) begin cell_col = 3'd1; lx = rx - CELL_W; end
        else if (rx < 3 * CELL_W) begin cell_col = 3'd2; lx = rx - 2 * CELL_W; end
        else if (rx < 4 * CELL_W) begin cell_col = 3'd3; lx = rx - 3 * CELL_W; end
        else if (rx < 5 * CELL_W) begin cell_col = 3'd4; lx = rx - 4 * CELL_W; end
        else                      begin cell_col = 3'd5; lx = rx - 5 * CELL_W; end
    end

    reg [1:0] cell_row;
    reg [7:0] ly;
    always @* begin
        if (ry < CELL_H)          begin cell_row = 2'd0; ly = ry[7:0]; end
        else if (ry < 2 * CELL_H) begin cell_row = 2'd1; ly = ry - CELL_H; end
        else                      begin cell_row = 2'd2; ly = ry - 2 * CELL_H; end
    end

    wire [4:0] row_x6   = {1'b0, cell_row, 2'b00} + {2'b00, cell_row, 1'b0};
    wire [4:0] cell_idx = row_x6 + {2'b00, cell_col};

    reg [1:0] cur_state;
    reg [7:0] cur_digits;
    reg       cur_valid;
    always @* begin
        case (cell_idx)
            5'd0, 5'd1, 5'd2, 5'd3, 5'd4, 5'd5, 5'd6, 5'd7, 5'd8,
            5'd9, 5'd10, 5'd11, 5'd12, 5'd13, 5'd14, 5'd15, 5'd16, 5'd17: begin
                cur_state  = veg_state_r[cell_idx*2+:2];
                cur_digits = veg_digits_r[cell_idx*8+:8];
                cur_valid  = veg_valid_r[cell_idx];
            end
            default: begin cur_state=2'd0; cur_digits=8'd0; cur_valid=1'b0; end
        endcase
    end

    wire [6:0] per_clamped = (veg_period_r > 7'd99) ? 7'd99 : veg_period_r;
    wire [3:0] per_tens = bcd_tens(per_clamped), per_ones = bcd_ones(per_clamped, per_tens);
    wire [3:0] samp_clamped = (veg_sample_r > 4'd9) ? 4'd9 : veg_sample_r;
    wire [6:0] r_clamped = {2'd0, (veg_red_r > 5'd18) ? 5'd18 : veg_red_r};
    wire [6:0] y_clamped = {2'd0, (veg_yel_r > 5'd18) ? 5'd18 : veg_yel_r};
    wire [6:0] g_clamped = {2'd0, (veg_gry_r > 5'd18) ? 5'd18 : veg_gry_r};
    wire [3:0] r_tens = bcd_tens(r_clamped), r_ones = bcd_ones(r_clamped, r_tens);
    wire [3:0] y_tens = bcd_tens(y_clamped), y_ones = bcd_ones(y_clamped, y_tens);
    wire [3:0] g_tens = bcd_tens(g_clamped), g_ones = bcd_ones(g_clamped, g_tens);
    wire [3:0] opt_tens = bcd_tens({1'b0, opt_osd_seq}), opt_ones = bcd_ones({1'b0, opt_osd_seq}, opt_tens);
    wire [3:0] cell_tens = cur_digits[7:4], cell_ones = cur_digits[3:0];
    wire cell_full = (cell_tens == 4'd10);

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
                70: symbol="D";
                71: symbol="E";
                72: symbol="M";
                73: symbol="O";
                75: symbol=veg_paused_r ? "P" : veg_phase_r==2'd3 ? "R" : veg_phase_r==2'd0 ? "L" : veg_phase_r==2'd1 ? "B" : "P";
                76: symbol=veg_paused_r ? "A" : veg_phase_r==2'd3 ? "E" : veg_phase_r==2'd0 ? "I" : veg_phase_r==2'd1 ? "A" : ("0"+per_tens);
                77: symbol=veg_paused_r ? "U" : veg_phase_r==2'd3 ? "B" : veg_phase_r==2'd0 ? "V" : veg_phase_r==2'd1 ? "S" : ("0"+per_ones);
                78: symbol=veg_paused_r ? "S" : veg_phase_r==2'd3 ? "A" : veg_phase_r==2'd0 ? "E" : veg_phase_r==2'd1 ? "E" : " ";
                79: symbol=veg_paused_r ? "E" : veg_phase_r==2'd3 ? "S" : veg_phase_r==2'd0 ? " " : veg_phase_r==2'd1 ? " " : ("0"+samp_clamped);
                80: symbol=veg_paused_r ? " " : veg_phase_r==2'd3 ? "E" : veg_phase_r==2'd0 ? " " : veg_phase_r==2'd1 ? "S" : "S";
                81: symbol=(!veg_paused_r && veg_phase_r==2'd1) ? ("0"+samp_clamped) : " ";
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
                70: symbol=veg_armed_r ? "B" : "R";
                71: symbol=veg_armed_r ? "A" : ("0"+r_tens);
                72: symbol=veg_armed_r ? "S" : ("0"+r_ones);
                73: symbol=veg_armed_r ? "E" : " ";
                74: symbol=veg_armed_r ? "?" : "Y";
                75: symbol=veg_armed_r ? " " : ("0"+y_tens);
                76: symbol=veg_armed_r ? "K" : ("0"+y_ones);
                77: symbol=veg_armed_r ? "E" : " ";
                78: symbol=veg_armed_r ? "Y" : "G";
                79: symbol=veg_armed_r ? "6" : ("0"+g_tens);
                80: symbol=veg_armed_r ? " " : ("0"+g_ones);
                84: if (OPT_CTRL_EN != 0) symbol="O";
                85: if (OPT_CTRL_EN != 0) symbol="P";
                86: if (OPT_CTRL_EN != 0) symbol="T";
                88: if (OPT_CTRL_EN != 0) symbol="0"+opt_tens;
                89: if (OPT_CTRL_EN != 0) symbol="0"+opt_ones;
                91: if (OPT_CTRL_EN != 0) case (opt_osd_state)
                    2'd1: symbol="O"; 2'd2: symbol="E"; 2'd3: symbol="B"; default: symbol="-";
                endcase
                92: if (OPT_CTRL_EN != 0) case (opt_osd_state)
                    2'd1: symbol="K"; 2'd2: symbol="R"; 2'd3: symbol="S"; default: symbol="-";
                endcase
                default: symbol=" ";
            endcase
        end
    end

    // Cell badge (lx in 4..59, ly in 4..19) shares the single 5x7 glyph ROM with bar text.
    wire [7:0] bx = lx - 8'd4;
    wire [7:0] by_rel = ly - 8'd4;
    wire [2:0] bchar = bx[5:3];
    wire [2:0] bxbit = bx[2:0];
    wire [2:0] bybit = by_rel[3:1];
    wire on_badge = (BADGE_EN != 0) && in_grid && (lx >= 8'd4) && (lx <= 8'd59) && (ly >= 8'd4) && (ly <= 8'd19);
    reg [7:0] badge_sym;
    always @* begin
        case (bchar)
            3'd0: badge_sym = "A" + {6'd0, cell_row};
            3'd1: badge_sym = "1" + {5'd0, cell_col};
            3'd2: badge_sym = " ";
            3'd3: badge_sym = !cur_valid ? "-" : cell_full ? "1" : ("0" + cell_tens);
            3'd4: badge_sym = !cur_valid ? "-" : cell_full ? "0" : ("0" + cell_ones);
            3'd5: badge_sym = !cur_valid ? " " : cell_full ? "0" : "%";
            3'd6: badge_sym = (!cur_valid || !cell_full) ? " " : "%";
            default: badge_sym = " ";
        endcase
    end

    wire bar = blend_de && (top_bar || blend_y >= BOTTOM_Y);
    wire [2:0] xbit_bar = blend_x[2:0], ybit_bar = text_y[3:1];
    wire [7:0] glyph_ch = bar ? symbol : badge_sym;
    wire [2:0] gxbit    = bar ? xbit_bar : bxbit;
    wire [2:0] gybit    = bar ? ybit_bar : bybit;
    wire       glyph_y_ok = bar ? (text_y < 14) : (by_rel < 14);
    wire [34:0] face = glyph(glyph_ch);
    reg         ink;
    always @* begin
        ink = 1'b0;
        if (glyph_y_ok && (gxbit >= 3'd1) && (gxbit <= 3'd5))
            ink = face[(6 - gybit) * 5 + 5 - gxbit];
    end

    // Lab-only 64-bit B&W machine telemetry strip at y=BOTTOM_Y+36..BOTTOM_Y+51 (564..579)
    // Strictly clear of hdmi_capture.py y_probe rows {534, 537, 586, 593}. Shift register avoids 64:1 mux.
    reg [3:0]  telem_sub;
    reg [63:0] telem_sr;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            telem_sub <= 4'd0;
            telem_sr  <= 64'd0;
        end else if ((OPT_CTRL_EN != 0) && blend_de) begin
            if (blend_x == 12'd127) begin
                telem_sub <= 4'd0;
                telem_sr  <= opt_telem_frame;
            end else if ((blend_x >= 12'd128) && (blend_x <= 12'd895)) begin
                if (telem_sub == 4'd11) begin
                    telem_sub <= 4'd0;
                    telem_sr  <= {telem_sr[62:0], 1'b0};
                end else begin
                    telem_sub <= telem_sub + 4'd1;
                end
            end
        end
    end
    wire in_telem_y     = (OPT_CTRL_EN != 0) && blend_de &&
                          (blend_y >= (BOTTOM_Y + 12'd36)) && (blend_y <= (BOTTOM_Y + 12'd51));
    wire telem_anchor_l = in_telem_y && (blend_x >= 12'd116) && (blend_x <= 12'd127);
    wire telem_data_box = in_telem_y && (blend_x >= 12'd128) && (blend_x <= 12'd895);
    wire telem_anchor_r = in_telem_y && (blend_x >= 12'd896) && (blend_x <= 12'd907);
    wire on_telem       = telem_anchor_l || telem_data_box || telem_anchor_r;
    wire telem_pix_hi   = telem_anchor_l || (telem_data_box && telem_sr[63]);

    wire [23:0] bar_rgb = on_telem ? (telem_pix_hi ? 24'hffffff : 24'h080c10) :
                          (ink ? 24'hffffff : top_bar ? 24'h153148 : 24'h203948);

    wire [2:0] border_w = (cur_state == 2'd0) ? 3'd1 : ((CELL_W >= 64) ? 3'd3 : 3'd1);
    wire on_border = in_grid && (
        (lx < {5'd0, border_w}) || (lx >= CELL_W - border_w) ||
        (ly < {5'd0, border_w}) || (ly >= CELL_H - border_w)
    );
    wire [23:0] border_rgb = (cur_state == 2'd2) ? 24'hff3838 :
                             (cur_state == 2'd1) ? 24'hffce38 :
                             (cur_state == 2'd3) ? 24'h9098a0 : 24'h38ed88;
    wire [23:0] badge_bg   = (cur_state == 2'd2) ? 24'hff3838 :
                             (cur_state == 2'd1) ? 24'hffce38 :
                             (cur_state == 2'd3) ? 24'h606870 : 24'h153148;
    wire [23:0] badge_fg   = (cur_state == 2'd1) ? 24'h152028 : 24'hffffff;
    wire [23:0] badge_rgb  = ink ? badge_fg : badge_bg;
    wire [23:0] scene = (blend_in_pano && frame_osd) ?
                        (on_border ? border_rgb : (on_badge ? badge_rgb : blend_rgb)) :
                        blend_rgb;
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
