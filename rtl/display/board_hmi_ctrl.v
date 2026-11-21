// board_hmi_ctrl | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module board_hmi_ctrl #(
    parameter integer CLK_FREQ = 50_000_000
) (
    input  wire       clk_ctrl,
    input  wire       rst_ctrl_n,
    input  wire       clk_vout,
    input  wire       rst_vout_n,

    input  wire [3:0] key_n,
    input  wire [3:0] sw,

    // 系统诊断与以太网状态输入
    input  wire       pll_locked,
    input  wire       ddr_init_done,
    input  wire       cam_init_done,
    input  wire       cam_sync_ok,
    input  wire       cam_drop_err_l,
    input  wire       cam_drop_err_r,
    input  wire       param_updated_led,
    input  wire       eth_link_up,
    input  wire [7:0] cam_fps_val,
    input  wire [7:0] cam_sync_line_err,

    output wire [1:0] view_mode_vout,
    output wire [1:0] blend_mode_vout,
    output wire       en_color_comp_vout,
    output wire       en_dp_seam_vout,
    output wire       en_osd_vout,
    output wire       en_eth_tx_vout,
    output wire       clr_err_pulse_ctrl,

    output wire [7:0] led,
    output wire [5:0] seg_sel,
    output wire [7:0] seg_data
);

    localparam DEBOUNCE = CLK_FREQ>=50 ? CLK_FREQ/50 : 1;
    localparam SCAN_DIV = CLK_FREQ>=6000 ? CLK_FREQ/6000 : 1;
    reg [3:0] keys1,keys2,sw1,sw2;
    reg [2:0] down,press;
    reg [1:0] view_sel,blend_sel;
    reg [31:0] scan_ticks;
    reg [2:0] digit;
    genvar k;
    generate for(k=0;k<3;k=k+1) begin : key_filter
        reg [31:0] stable;
        always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
            if (!rst_ctrl_n) begin stable<=0; down[k]<=0; press[k]<=0; end
            else begin
                press[k]<=0;
                if (keys2[k]==down[k]) stable<=0;
                else if (stable==DEBOUNCE-1) begin
                    down[k]<=keys2[k]; press[k]<=keys2[k]; stable<=0;
                end else stable<=stable+1'b1;
            end
        end
    end endgenerate
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            {keys1,keys2,sw1,sw2,view_sel,digit,scan_ticks}<=0; blend_sel<=`BLEND_DP_NARROW;
        end else begin
            keys1<=~key_n; keys2<=keys1; sw1<=sw; sw2<=sw1;
            if (press[0]) view_sel<=view_sel+1'b1;
            if (press[1]) blend_sel<=blend_sel==2 ? 0 : blend_sel+1'b1;
            if (scan_ticks==SCAN_DIV-1) begin
                scan_ticks<=0; digit<=digit==5 ? 0 : digit+1'b1;
            end else scan_ticks<=scan_ticks+1'b1;
        end
    end
    assign clr_err_pulse_ctrl=press[2];
    reg [7:0] controls1,controls2,controls3,controls;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin controls1<=8'h08; controls2<=8'h08; controls3<=8'h08; controls<=8'h08; end
        else begin
            controls1<={sw2,blend_sel,view_sel}; controls2<=controls1; controls3<=controls2;
            if (controls2==controls3) controls<=controls3;
        end
    end
    assign {en_eth_tx_vout,en_osd_vout,en_dp_seam_vout}=controls[7:5];
    assign en_color_comp_vout=controls[4] && view_mode_vout!=`VIEW_LEFT && view_mode_vout!=`VIEW_RIGHT;
    assign {blend_mode_vout,view_mode_vout}=controls[3:0];
    assign led={eth_link_up,param_updated_led,cam_drop_err_r,cam_drop_err_l,
                cam_sync_ok,cam_init_done,ddr_init_done,pll_locked};
    assign seg_sel=~(6'b000001<<digit);
    wire [11:0] fps_bcd,line_bcd;
    stitch_bcd8 fps_digits(clk_ctrl,rst_ctrl_n,1'b1,cam_fps_val,fps_bcd);
    stitch_bcd8 line_digits(clk_ctrl,rst_ctrl_n,1'b1,cam_sync_line_err,line_bcd);
    wire [11:0] display_digits=digit>=3 ? fps_bcd : line_bcd;
    wire [3:0] decimal=digit==2 || digit==5 ? display_digits[11:8] :
                       digit==1 || digit==4 ? display_digits[7:4] : display_digits[3:0];
    function [7:0] segments;
        input [3:0] val;
        begin case(val)
            0: segments=8'hc0; 1: segments=8'hf9; 2: segments=8'ha4; 3: segments=8'hb0;
            4: segments=8'h99; 5: segments=8'h92; 6: segments=8'h82; 7: segments=8'hf8;
            8: segments=8'h80; 9: segments=8'h90; default: segments=8'hff;
        endcase end
    endfunction
    assign seg_data=segments(decimal);
endmodule
