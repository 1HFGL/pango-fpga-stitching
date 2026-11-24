// sccb_dual_master | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module sccb_dual_master #(
    parameter integer CLK_FREQ=50_000_000
) (
    input  wire clk_ctrl,
    input  wire rst_ctrl_n,
    input  wire cam_rst_n_sync,

    output wire cam_l_scl,
    inout  wire cam_l_sda,
    output wire cam_r_scl,
    inout  wire cam_r_sda,

    output reg  cam_init_done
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
                8'd32: config_word=24'h363582;
                8'd33: config_word=24'h363413;
                8'd34: config_word=24'h362201;
                8'd35: config_word=24'h361800;
                8'd36: config_word=24'h361229;
                8'd37: config_word=24'h370952;
                8'd38: config_word=24'h370c03;
                // Centered 1296 x 976 readout, binned and cropped to VGA; HTS 1600, VTS 500.
                8'd39: config_word=24'h382041;
                8'd40: config_word=24'h382107;
                8'd41: config_word=24'h381431;
                8'd42: config_word=24'h381531;
                8'd43: config_word=24'h380002;
                8'd44: config_word=24'h380198;
                8'd45: config_word=24'h380201;
                8'd46: config_word=24'h3803ee;
                8'd47: config_word=24'h380407;
                8'd48: config_word=24'h3805a7;
                8'd49: config_word=24'h380605;
                8'd50: config_word=24'h3807bd;
                8'd51: config_word=24'h380802;
                8'd52: config_word=24'h380980;
                8'd53: config_word=24'h380a01;
                8'd54: config_word=24'h380be0;
                8'd55: config_word=24'h380c06;
                8'd56: config_word=24'h380d40;
                8'd57: config_word=24'h380e01;
                8'd58: config_word=24'h380ff4;
                8'd59: config_word=24'h381000;
                8'd60: config_word=24'h381108;
                8'd61: config_word=24'h381200;
                8'd62: config_word=24'h381304;
                // Parallel RGB565, red high byte first, positive HREF and VSYNC.
                8'd63: config_word=24'h300e58;
                8'd64: config_word=24'h30021c;
                8'd65: config_word=24'h3006c3;
                8'd66: config_word=24'h400102;
                8'd67: config_word=24'h400402;
                8'd68: config_word=24'h460b35;
                8'd69: config_word=24'h460c22;
                8'd70: config_word=24'h382402;
                8'd71: config_word=24'h430061;
                8'd72: config_word=24'h501f01;
                8'd73: config_word=24'h500006;
                8'd74: config_word=24'h5001a3;
                8'd75: config_word=24'h474022;
                // Manual exposure (240 lines), unity analog gain and fixed R/G/B gains.
                8'd76: config_word=24'h350307;
                8'd77: config_word=24'h350000;
                8'd78: config_word=24'h35010f;
                8'd79: config_word=24'h350200;
                8'd80: config_word=24'h350a00;
                8'd81: config_word=24'h350b10;
                8'd82: config_word=24'h340601;
                8'd83: config_word=24'h340004;
                8'd84: config_word=24'h340100;
                8'd85: config_word=24'h340204;
                8'd86: config_word=24'h340300;
                8'd87: config_word=24'h340404;
                8'd88: config_word=24'h340500;
                // Stream on is the last transaction for both sensors.
                8'd89: config_word=24'h300802;
                default: config_word=0;
            endcase
        end
    endfunction
    localparam LAST=89;
    reg [7:0] index;
    reg [31:0] pause_count;
    reg launch,waiting;
    wire left_done,right_done,left_ok,right_ok;
    wire [31:0] command={8'h78,config_word(index)};
    stitch_sccb_writer #(CLK_FREQ) left(clk_ctrl,rst_ctrl_n,launch,command,cam_l_scl,cam_l_sda,left_done,left_ok);
    stitch_sccb_writer #(CLK_FREQ) right(clk_ctrl,rst_ctrl_n,launch,command,cam_r_scl,cam_r_sda,right_done,right_ok);
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin index<=0; pause_count<=RESET_DELAY; launch<=0; waiting<=0; cam_init_done<=0; end
        else begin
            launch<=0;
            if (!cam_rst_n_sync) begin index<=0; pause_count<=RESET_DELAY; waiting<=0; cam_init_done<=0; end
            else if (pause_count!=0) pause_count<=pause_count-1'b1;
            else if (!waiting && !cam_init_done) begin launch<=1; waiting<=1; end
            else if (left_done && right_done) begin
                waiting<=0;
                if (left_ok && right_ok) begin
                    if (index==0) pause_count<=SETTLE_DELAY;
                    if (index==LAST) cam_init_done<=1; else index<=index+1'b1;
                end
            end
        end
    end
endmodule
