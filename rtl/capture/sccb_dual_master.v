// sccb_dual_master | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module sccb_dual_master #(
    parameter integer CLK_FREQ=50_000_000,
    parameter integer OPT_CTRL_EN=0
) (
    input  wire clk_ctrl,
    input  wire rst_ctrl_n,
    input  wire cam_rst_n_sync,

    output wire cam_l_scl,
    inout  wire cam_l_sda,
    output wire cam_r_scl,
    inout  wire cam_r_sda,

    input  wire        wb_req_toggle,
    input  wire [11:0] wb_r_gain,
    input  wire [10:0] wb_b_gain,

    output reg  cam_init_done,

    // Lab-only optical SCCB runtime control (clk_ctrl domain, gated by OPT_CTRL_EN)
    input  wire        opt_sccb_raw_req,
    input  wire [1:0]  opt_sccb_target,
    input  wire [23:0] opt_sccb_word,
    input  wire        opt_wb_req,
    input  wire [11:0] opt_wb_r_gain,
    input  wire [10:0] opt_wb_b_gain,
    output wire        opt_sccb_busy,
    output reg         opt_sccb_done_pulse,
    output reg         opt_sccb_l_ok,
    output reg         opt_sccb_r_ok,
    output reg  [23:0] opt_sccb_last_word
);

    localparam RESET_DELAY=CLK_FREQ/50, SETTLE_DELAY=CLK_FREQ/200;
    function [23:0] config_word;
        input [7:0] index;
        begin
            case(index)
                // Reset, standby, digital pads and PLL. 24 MHz / 3 * 90 = 720 MHz VCO. SYS /3, root /1, bit /2.5, SCLK /2 = 48 MHz.
                8'd0: config_word=24'h300882;
                8'd1: config_word=24'h300842;
                8'd2: config_word=24'h310311;
                8'd3: config_word=24'h3017ff;
                8'd4: config_word=24'h3018ff;
                8'd5: config_word=24'h30341a;
                8'd6: config_word=24'h303531;
                8'd7: config_word=24'h30365a;
                8'd8: config_word=24'h303703;
                8'd9: config_word=24'h310801;
                8'd10: config_word=24'h310303;
                // Analog and binning settings for the DVP readout.
                8'd11: config_word=24'h363036;
                8'd12: config_word=24'h36310e;
                8'd13: config_word=24'h3632e2;
                8'd14: config_word=24'h363312;
                8'd15: config_word=24'h3621e0;
                8'd16: config_word=24'h3704a0;
                8'd17: config_word=24'h37035a;
                8'd18: config_word=24'h371578;
                8'd19: config_word=24'h371701;
                8'd20: config_word=24'h370b60;
                8'd21: config_word=24'h37051a;
                8'd22: config_word=24'h390502;
                8'd23: config_word=24'h390610;
                8'd24: config_word=24'h39010a;
                8'd25: config_word=24'h373112;
                8'd26: config_word=24'h360008;
                8'd27: config_word=24'h360133;
                8'd28: config_word=24'h302d60;
                8'd29: config_word=24'h362052;
                8'd30: config_word=24'h371b20;
                8'd31: config_word=24'h471c50;
                8'd32: config_word=24'h363513;
                8'd33: config_word=24'h363603;
                8'd34: config_word=24'h363440;
                8'd35: config_word=24'h362201;
                8'd36: config_word=24'h361800;
                8'd37: config_word=24'h361229;
                8'd38: config_word=24'h370864;
                8'd39: config_word=24'h370952;
                8'd40: config_word=24'h370c03;
                // Centered 1296 x 976 readout, 2x subsampling, 4-pixel ISP margins on both axes; HTS 1600, VTS 500.
                8'd41: config_word=24'h382047;
                8'd42: config_word=24'h382101;
                8'd43: config_word=24'h381431;
                8'd44: config_word=24'h381531;
                8'd45: config_word=24'h380002;
                8'd46: config_word=24'h380198;
                8'd47: config_word=24'h380201;
                8'd48: config_word=24'h3803ee;
                8'd49: config_word=24'h380407;
                8'd50: config_word=24'h3805a7;
                8'd51: config_word=24'h380605;
                8'd52: config_word=24'h3807bd;
                8'd53: config_word=24'h380802;
                8'd54: config_word=24'h380980;
                8'd55: config_word=24'h380a01;
                8'd56: config_word=24'h380be0;
                8'd57: config_word=24'h380c06;
                8'd58: config_word=24'h380d40;
                8'd59: config_word=24'h380e01;
                8'd60: config_word=24'h380ff4;
                8'd61: config_word=24'h381000;
                8'd62: config_word=24'h381104;
                8'd63: config_word=24'h381200;
                8'd64: config_word=24'h381304;
                // Parallel RGB565, red high byte first; keep the board-qualified 0x4740 polarity.
                8'd65: config_word=24'h300000;
                8'd66: config_word=24'h3004ff;
                8'd67: config_word=24'h300e58;
                8'd68: config_word=24'h30021c;
                8'd69: config_word=24'h3006c3;
                8'd70: config_word=24'h400102;
                8'd71: config_word=24'h400402;
                8'd72: config_word=24'h40051a;
                8'd73: config_word=24'h460b35;
                8'd74: config_word=24'h460c22;
                8'd75: config_word=24'h382402;
                8'd76: config_word=24'h430061;
                8'd77: config_word=24'h501f01;
                8'd78: config_word=24'h5000a7;
                // Enable UV average (bit[2]=1 -> 0xA7) to suppress Bayer green/magenta edge zipper.
                8'd79: config_word=24'h5001a7;
                8'd80: config_word=24'h474020;
                // Standard OV5640 ISP tables: AWB, CMX, CIP, Gamma and SDE.
                8'd81: config_word=24'h5180ff;
                8'd82: config_word=24'h5181f2;
                8'd83: config_word=24'h518200;
                8'd84: config_word=24'h518314;
                8'd85: config_word=24'h518425;
                8'd86: config_word=24'h518524;
                8'd87: config_word=24'h518609;
                8'd88: config_word=24'h518709;
                8'd89: config_word=24'h518809;
                8'd90: config_word=24'h518975;
                8'd91: config_word=24'h518a54;
                8'd92: config_word=24'h518be0;
                8'd93: config_word=24'h518cb2;
                8'd94: config_word=24'h518d42;
                8'd95: config_word=24'h518e3d;
                8'd96: config_word=24'h518f56;
                8'd97: config_word=24'h519046;
                8'd98: config_word=24'h5191f8;
                8'd99: config_word=24'h519204;
                8'd100: config_word=24'h519370;
                8'd101: config_word=24'h5194f0;
                8'd102: config_word=24'h5195f0;
                8'd103: config_word=24'h519603;
                8'd104: config_word=24'h519701;
                8'd105: config_word=24'h519804;
                8'd106: config_word=24'h519912;
                8'd107: config_word=24'h519a04;
                8'd108: config_word=24'h519b00;
                8'd109: config_word=24'h519c06;
                8'd110: config_word=24'h519d82;
                8'd111: config_word=24'h519e38;
                8'd112: config_word=24'h53811e;
                8'd113: config_word=24'h53825b;
                8'd114: config_word=24'h538308;
                8'd115: config_word=24'h53840a;
                8'd116: config_word=24'h53857e;
                8'd117: config_word=24'h538688;
                8'd118: config_word=24'h53877c;
                8'd119: config_word=24'h53886c;
                8'd120: config_word=24'h538910;
                8'd121: config_word=24'h538a01;
                8'd122: config_word=24'h538b98;
                8'd123: config_word=24'h530008;
                8'd124: config_word=24'h530130;
                // Manual CIP anti-halo profile (paired with 0x5308=0x65 before stream-on):
                // eliminates B/W edge overshoot & false-green ExG halos while preserving sharpness.
                8'd125: config_word=24'h530200;
                8'd126: config_word=24'h530300;
                8'd127: config_word=24'h530408;
                8'd128: config_word=24'h530530;
                8'd129: config_word=24'h530600;
                8'd130: config_word=24'h530700;
                8'd131: config_word=24'h530908;
                8'd132: config_word=24'h530a30;
                8'd133: config_word=24'h530b18;
                8'd134: config_word=24'h530c06;
                8'd135: config_word=24'h548001;
                8'd136: config_word=24'h548108;
                8'd137: config_word=24'h548214;
                8'd138: config_word=24'h548328;
                8'd139: config_word=24'h548451;
                8'd140: config_word=24'h548565;
                8'd141: config_word=24'h548671;
                8'd142: config_word=24'h54877d;
                8'd143: config_word=24'h548887;
                8'd144: config_word=24'h548991;
                8'd145: config_word=24'h548a9a;
                8'd146: config_word=24'h548baa;
                8'd147: config_word=24'h548cb8;
                8'd148: config_word=24'h548dcd;
                8'd149: config_word=24'h548edd;
                8'd150: config_word=24'h548fea;
                8'd151: config_word=24'h54901d;
                // Keep contrast; bypass saturation adjustment, hue and fixed U/V.
                // 5583/5584 therefore cannot tint one chroma channel independently.
                8'd152: config_word=24'h558004;
                8'd153: config_word=24'h558340;
                8'd154: config_word=24'h558410;
                8'd155: config_word=24'h558910;
                8'd156: config_word=24'h558a00;
                8'd157: config_word=24'h558bf8;
                8'd158: config_word=24'h502500;
                // Fixed-frame-rate AEC/AGC; use normal convergence, not the fast half/double zones.
                8'd159: config_word=24'h3a0058;
                8'd160: config_word=24'h3a0201;
                8'd161: config_word=24'h3a03f0;
                8'd162: config_word=24'h3a1401;
                8'd163: config_word=24'h3a15f0;
                8'd164: config_word=24'h3a1343;
                8'd165: config_word=24'h3a1800;
                8'd166: config_word=24'h3a19f8;
                // Tightened symmetric 2-luma AEC hysteresis (WPT=0x36/WPT2=0x38, BPT=0x32/BPT2=0x30).
                8'd167: config_word=24'h3a0f36;
                8'd168: config_word=24'h3a1032;
                8'd169: config_word=24'h3a1b38;
                8'd170: config_word=24'h3a1e30;
                8'd171: config_word=24'h3a11ff;
                8'd172: config_word=24'h3a1f00;
                8'd173: config_word=24'h350300;
                // Freeze both sensors' WB while still in standby.
                8'd174: config_word=24'h340601;
                8'd175: config_word=24'h3a0510;
                8'd176: config_word=24'h501d40;
                8'd177: config_word=24'h580023;
                8'd178: config_word=24'h580114;
                8'd179: config_word=24'h58020f;
                8'd180: config_word=24'h58030f;
                8'd181: config_word=24'h580412;
                8'd182: config_word=24'h580526;
                8'd183: config_word=24'h58060c;
                8'd184: config_word=24'h580708;
                8'd185: config_word=24'h580805;
                8'd186: config_word=24'h580905;
                8'd187: config_word=24'h580a08;
                8'd188: config_word=24'h580b0d;
                8'd189: config_word=24'h580c08;
                8'd190: config_word=24'h580d03;
                8'd191: config_word=24'h580e00;
                8'd192: config_word=24'h580f00;
                8'd193: config_word=24'h581003;
                8'd194: config_word=24'h581109;
                8'd195: config_word=24'h581207;
                8'd196: config_word=24'h581303;
                8'd197: config_word=24'h581400;
                8'd198: config_word=24'h581501;
                8'd199: config_word=24'h581603;
                8'd200: config_word=24'h581708;
                8'd201: config_word=24'h58180d;
                8'd202: config_word=24'h581908;
                8'd203: config_word=24'h581a05;
                8'd204: config_word=24'h581b06;
                8'd205: config_word=24'h581c08;
                8'd206: config_word=24'h581d0e;
                8'd207: config_word=24'h581e29;
                8'd208: config_word=24'h581f17;
                8'd209: config_word=24'h582011;
                8'd210: config_word=24'h582111;
                8'd211: config_word=24'h582215;
                8'd212: config_word=24'h582328;
                8'd213: config_word=24'h582446;
                8'd214: config_word=24'h582526;
                8'd215: config_word=24'h582608;
                8'd216: config_word=24'h582726;
                8'd217: config_word=24'h582864;
                8'd218: config_word=24'h582926;
                8'd219: config_word=24'h582a24;
                8'd220: config_word=24'h582b22;
                8'd221: config_word=24'h582c24;
                8'd222: config_word=24'h582d24;
                8'd223: config_word=24'h582e06;
                8'd224: config_word=24'h582f22;
                8'd225: config_word=24'h583040;
                8'd226: config_word=24'h583142;
                8'd227: config_word=24'h583224;
                8'd228: config_word=24'h583326;
                8'd229: config_word=24'h583424;
                8'd230: config_word=24'h583522;
                8'd231: config_word=24'h583622;
                8'd232: config_word=24'h583726;
                8'd233: config_word=24'h583844;
                8'd234: config_word=24'h583924;
                8'd235: config_word=24'h583a26;
                8'd236: config_word=24'h583b28;
                8'd237: config_word=24'h583c42;
                // Calibrated LENC BR offset: B_offset=0xC, R_offset=0xD (-63% radial chroma shading vs 0xCE).
                8'd238: config_word=24'h583dcd;
                // Shared manual WB starting point calibrated on the measured indoor rig.
                // R=1.2890625x (0x0528), G=1x (0x0400), B=1.1298828x (0x0485); 0x0400 is unity.
                8'd239: config_word=24'h340005;
                8'd240: config_word=24'h340128;
                8'd241: config_word=24'h340204;
                8'd242: config_word=24'h340300;
                8'd243: config_word=24'h340404;
                8'd244: config_word=24'h340585;
                // Enable manual CIP edge-MT control (bit[6]=1) using calibrated 0x5302/0x530B above.
                8'd245: config_word=24'h530865;
                // Stream on is the last transaction for both sensors.
                8'd246: config_word=24'h300802;
                default: config_word=0;
            endcase
        end
    endfunction
    localparam LAST=246;
    reg [7:0] index;
    reg [31:0] pause_count;
    reg launch,waiting;
    reg [1:0] wb_sync;
    reg wb_seen,wb_active;
    reg [2:0] wb_step;
    reg [1:0] wb_retry;
    reg [11:0] wb_r_lat;
    reg [10:0] wb_b_lat;
    reg [23:0] wb_word;
    // Direct 7-register manual WB update (no 0x3212 Group 0 SRM access, which
    // collides with OV5640 internal AEC/AGC shadow RAM during exposure changes).
    always @* case(wb_step)
        3'd0: wb_word=24'h340601;
        3'd1: wb_word={16'h3400,4'h0,wb_r_lat[11:8]};
        3'd2: wb_word={16'h3401,wb_r_lat[7:0]};
        3'd3: wb_word=24'h340204;
        3'd4: wb_word=24'h340300;
        3'd5: wb_word={16'h3404,5'h00,wb_b_lat[10:8]};
        default: wb_word={16'h3405,wb_b_lat[7:0]};
    endcase
    reg        opt_raw_active, opt_wb_active;
    reg        opt_pend_raw, opt_pend_wb;
    reg [1:0]  opt_raw_target, opt_pend_target;
    reg [23:0] opt_raw_word, opt_pend_word;
    reg [11:0] opt_pend_wb_r;
    reg [10:0] opt_pend_wb_b;
    reg        left_done_lat, right_done_lat, left_ok_lat, right_ok_lat;

    wire left_done,right_done,left_ok,right_ok;
    wire use_opt_raw = (OPT_CTRL_EN != 0) && opt_raw_active;
    wire launch_l = (OPT_CTRL_EN != 0) ? (launch && (!opt_raw_active || opt_raw_target[0])) : launch;
    wire launch_r = (OPT_CTRL_EN != 0) ? (launch && (!opt_raw_active || opt_raw_target[1])) : launch;
    wire [23:0] tx_word = use_opt_raw ? opt_raw_word : (wb_active ? wb_word : config_word(index));
    wire [31:0] command={8'h78, tx_word};
    stitch_sccb_writer #(CLK_FREQ) left(clk_ctrl,rst_ctrl_n,launch_l,command,cam_l_scl,cam_l_sda,left_done,left_ok);
    stitch_sccb_writer #(CLK_FREQ) right(clk_ctrl,rst_ctrl_n,launch_r,command,cam_r_scl,cam_r_sda,right_done,right_ok);

    wire need_l = (OPT_CTRL_EN != 0) ? (!opt_raw_active || opt_raw_target[0]) : 1'b1;
    wire need_r = (OPT_CTRL_EN != 0) ? (!opt_raw_active || opt_raw_target[1]) : 1'b1;
    wire cur_l_done = (OPT_CTRL_EN != 0) ? (left_done_lat || left_done) : left_done;
    wire cur_r_done = (OPT_CTRL_EN != 0) ? (right_done_lat || right_done) : right_done;
    wire cur_l_ok = (OPT_CTRL_EN != 0) ? (left_done ? left_ok : left_ok_lat) : left_ok;
    wire cur_r_ok = (OPT_CTRL_EN != 0) ? (right_done ? right_ok : right_ok_lat) : right_ok;
    wire tx_all_done = (OPT_CTRL_EN != 0) ? ((!need_l || cur_l_done) && (!need_r || cur_r_done)) : (left_done && right_done);
    wire tx_all_ok = (OPT_CTRL_EN != 0) ? ((!need_l || cur_l_ok) && (!need_r || cur_r_ok)) : (left_ok && right_ok);

    assign opt_sccb_busy = (OPT_CTRL_EN != 0) &&
                           (opt_raw_active || opt_wb_active || opt_pend_raw || opt_pend_wb || wb_active || !cam_init_done);

    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            index<=0; pause_count<=RESET_DELAY; launch<=0; waiting<=0; cam_init_done<=0;
            wb_sync<=0; wb_seen<=0; wb_active<=0; wb_step<=0; wb_retry<=0;
            wb_r_lat<=12'h528; wb_b_lat<=11'h485;
            opt_raw_active<=0; opt_wb_active<=0; opt_pend_raw<=0; opt_pend_wb<=0;
            opt_raw_target<=2'b11; opt_pend_target<=2'b11;
            opt_raw_word<=24'd0; opt_pend_word<=24'd0;
            opt_pend_wb_r<=12'h528; opt_pend_wb_b<=11'h485;
            left_done_lat<=0; right_done_lat<=0; left_ok_lat<=0; right_ok_lat<=0;
            opt_sccb_done_pulse<=0; opt_sccb_l_ok<=1'b1; opt_sccb_r_ok<=1'b1; opt_sccb_last_word<=24'd0;
        end else begin
            launch<=0;
            opt_sccb_done_pulse<=0;
            wb_sync<={wb_sync[0],wb_req_toggle};

            if (OPT_CTRL_EN != 0) begin
                if (opt_sccb_raw_req) begin
                    opt_pend_raw    <= 1'b1;
                    opt_pend_target <= opt_sccb_target;
                    opt_pend_word   <= opt_sccb_word;
                end
                if (opt_wb_req) begin
                    opt_pend_wb   <= 1'b1;
                    opt_pend_wb_r <= opt_wb_r_gain;
                    opt_pend_wb_b <= opt_wb_b_gain;
                end
            end

            if (!cam_rst_n_sync) begin
                index<=0; pause_count<=RESET_DELAY; waiting<=0; cam_init_done<=0;
                wb_active<=0; wb_step<=0; wb_retry<=0;
                if (OPT_CTRL_EN != 0) begin
                    opt_raw_active<=0; opt_wb_active<=0; opt_pend_raw<=0; opt_pend_wb<=0;
                    left_done_lat<=0; right_done_lat<=0; left_ok_lat<=0; right_ok_lat<=0;
                end
            end else if (pause_count!=0) begin
                pause_count<=pause_count-1'b1;
            end else if (!waiting && !cam_init_done) begin
                launch<=1; waiting<=1;
                if (OPT_CTRL_EN != 0) begin left_done_lat<=0; right_done_lat<=0; end
            end else if (!waiting && cam_init_done && !wb_active && !use_opt_raw && wb_sync[1]!=wb_seen) begin
                wb_seen<=wb_sync[1]; wb_r_lat<=wb_r_gain; wb_b_lat<=wb_b_gain;
                wb_active<=1'b1; wb_step<=3'd0; wb_retry<=2'd0;
                if (OPT_CTRL_EN != 0) opt_wb_active<=1'b0;
            end else if ((OPT_CTRL_EN != 0) && !waiting && cam_init_done && !wb_active && !opt_raw_active && opt_pend_raw) begin
                opt_pend_raw<=1'b0; opt_raw_active<=1'b1;
                opt_raw_target<=opt_pend_target; opt_raw_word<=opt_pend_word;
                wb_retry<=2'd0;
            end else if ((OPT_CTRL_EN != 0) && !waiting && cam_init_done && !wb_active && !opt_raw_active && opt_pend_wb) begin
                opt_pend_wb<=1'b0; wb_active<=1'b1; opt_wb_active<=1'b1;
                wb_r_lat<=opt_pend_wb_r; wb_b_lat<=opt_pend_wb_b;
                wb_step<=3'd0; wb_retry<=2'd0;
            end else if (!waiting && (wb_active || use_opt_raw)) begin
                launch<=1; waiting<=1;
                if (OPT_CTRL_EN != 0) begin left_done_lat<=0; right_done_lat<=0; end
            end else if (waiting) begin
                if (OPT_CTRL_EN != 0) begin
                    if (left_done)  begin left_done_lat<=1'b1;  left_ok_lat<=left_ok;   end
                    if (right_done) begin right_done_lat<=1'b1; right_ok_lat<=right_ok; end
                end
                if (tx_all_done) begin
                    waiting<=0;
                    if (OPT_CTRL_EN != 0) begin left_done_lat<=0; right_done_lat<=0; end
                    if (use_opt_raw) begin
                        if (tx_all_ok || (wb_retry == 2'd3)) begin
                            opt_raw_active      <= 1'b0;
                            wb_retry            <= 2'd0;
                            opt_sccb_done_pulse <= 1'b1;
                            opt_sccb_l_ok       <= need_l ? cur_l_ok : 1'b1;
                            opt_sccb_r_ok       <= need_r ? cur_r_ok : 1'b1;
                            opt_sccb_last_word  <= opt_raw_word;
                        end else begin
                            wb_retry <= wb_retry + 1'b1;
                        end
                    end else if (wb_active) begin
                        if (cur_l_ok && cur_r_ok) begin
                            wb_retry<=2'd0;
                            if (wb_step==3'd6) begin
                                wb_active<=1'b0;
                                if ((OPT_CTRL_EN != 0) && opt_wb_active) begin
                                    opt_wb_active       <= 1'b0;
                                    opt_sccb_done_pulse <= 1'b1;
                                    opt_sccb_l_ok       <= 1'b1;
                                    opt_sccb_r_ok       <= 1'b1;
                                    opt_sccb_last_word  <= wb_word;
                                end
                            end else begin
                                wb_step<=wb_step+1'b1;
                            end
                        end else if (wb_retry != 2'd3) begin
                            wb_retry<=wb_retry+1'b1;
                        end else begin
                            wb_active<=1'b0; wb_retry<=2'd0;
                            if ((OPT_CTRL_EN != 0) && opt_wb_active) begin
                                opt_wb_active       <= 1'b0;
                                opt_sccb_done_pulse <= 1'b1;
                                opt_sccb_l_ok       <= cur_l_ok;
                                opt_sccb_r_ok       <= cur_r_ok;
                                opt_sccb_last_word  <= wb_word;
                            end
                        end
                    end else if (cur_l_ok && cur_r_ok) begin
                        if (index==0) pause_count<=SETTLE_DELAY;
                        if (index==LAST) cam_init_done<=1; else index<=index+1'b1;
                    end
                end
            end
        end
    end
endmodule
