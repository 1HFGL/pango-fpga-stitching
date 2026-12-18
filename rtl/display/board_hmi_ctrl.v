// board_hmi_ctrl | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module board_hmi_ctrl #(
    parameter integer CLK_FREQ = 50_000_000,
    parameter [0:0]   OSD_DEFAULT = 1'b0,
    parameter integer VOUT_FREQ = CLK_FREQ,
    parameter integer OPT_CTRL_EN = 0
) (
    input  wire       clk_ctrl,
    input  wire       rst_ctrl_n,
    input  wire       clk_vout,
    input  wire       rst_vout_n,

    input  wire [3:0] key_n,
    input  wire [3:0] sw,
    input  wire       auto_busy_vout,
    output reg        auto_start_vout,
    output reg        auto_cancel_vout,
    output reg        veg_base_armed_vout,
    output reg        veg_base_confirm_vout,

    // 系统诊断与以太网状态输入
    input  wire       pll_locked,
    input  wire       ddr_init_done,
    input  wire       cam_init_done,
    input  wire       cam_sync_ok,
    input  wire       cam_drop_err_l,
    input  wire       cam_drop_err_r,
    input  wire       param_updated_led,
    input  wire       hdmi_configured,
    input  wire [7:0] cam_fps_val,
    input  wire [7:0] cam_sync_line_err,
    input  wire [7:0] out_fps_val,
    input  wire       disp_new_frame,

    output wire [1:0] view_mode_vout,
    output wire [1:0] blend_mode_vout,
    output wire       en_color_comp_vout,
    output wire       en_dp_seam_vout,
    output wire       en_osd_vout,
    output wire       en_eth_tx_vout,
    output wire       clr_err_pulse_ctrl,
    output wire       hdmi_reinit_pulse_ctrl,

    output wire [7:0] led,
    output wire [5:0] seg_sel,
    output wire [7:0] seg_data,

    // Lab-only optical HMI overrides & pulses (gated by OPT_CTRL_EN)
    input  wire       opt_clr_err_pulse,
    input  wire       opt_hdmi_reinit_pulse,
    input  wire       opt_hmi_ovr_en,
    input  wire [1:0] opt_hmi_view,
    input  wire [1:0] opt_hmi_blend,
    input  wire       opt_hmi_color,
    input  wire       opt_hmi_dp,
    input  wire       opt_hmi_osd_val,
    input  wire       opt_auto_start,
    input  wire       opt_auto_cancel,
    input  wire       opt_preset_toggle,
    input  wire       opt_veg_base_confirm
);

    localparam SCAN_DIV = CLK_FREQ>=6000 ? CLK_FREQ/6000 : 1;
    reg [3:0] sw1,sw2;
    wire [1:0] press;
    reg [1:0] view_sel,blend_sel;
    reg [31:0] scan_ticks;
    reg [2:0] digit;
    genvar k;
    generate for(k=0;k<2;k=k+1) begin : key_filter
        stitch_key_press #(CLK_FREQ) filter(clk_ctrl,rst_ctrl_n,key_n[k],press[k]);
    end endgenerate
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            {sw1,sw2,view_sel,digit,scan_ticks}<=0; blend_sel<=`BLEND_DP_NARROW;
        end else begin
            sw1<=sw; sw2<=sw1;
            if (press[0]) view_sel<=view_sel+1'b1;
            if (press[1]) blend_sel<=blend_sel+2'd1;
            if (scan_ticks==SCAN_DIV-1) begin
                scan_ticks<=0; digit<=digit==5 ? 0 : digit+1'b1;
            end else scan_ticks<=scan_ticks+1'b1;
        end
    end
    // KEY2 short release clears once; holding >= 0.5 s shows diagnostic LEDs;
    // holding >= 2.5 s and releasing triggers an unconditional MS7210 hard reset.
    wire key3_down,key3_press;
    stitch_key_state #(CLK_FREQ) diagnostic_key(clk_ctrl,rst_ctrl_n,key_n[2],key3_press,key3_down);
    localparam HOLD_STEPS=CLK_FREQ>=2 ? CLK_FREQ/SCAN_DIV/2 : 1;
    localparam HDMI_REINIT_STEPS=HOLD_STEPS*4;
    reg [12:0] hold_steps;
    reg [13:0] reinit_steps;
    reg was_down,diagnostic_hold,clear_short,reinit_armed,reinit_pulse;
    reg [4:0] heartbeat_count;
    reg heartbeat;
    reg [1:0] ready_pipe;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin
            {hold_steps,reinit_steps,was_down,diagnostic_hold,clear_short,reinit_armed,reinit_pulse,heartbeat_count,heartbeat,ready_pipe}<=0;
        end else begin
            ready_pipe<={ready_pipe[0],pll_locked && ddr_init_done && cam_init_done && hdmi_configured};
            was_down<=key3_down;
            clear_short<=was_down && !key3_down && !diagnostic_hold;
            reinit_pulse<=was_down && !key3_down && reinit_armed;
            if(!key3_down) begin
                hold_steps<=0; reinit_steps<=0; diagnostic_hold<=0; reinit_armed<=0;
            end else if(scan_ticks==SCAN_DIV-1) begin
                if(!diagnostic_hold) begin
                    if(hold_steps==HOLD_STEPS-1) diagnostic_hold<=1;
                    else hold_steps<=hold_steps+1'b1;
                end else if(!reinit_armed) begin
                    if(reinit_steps==HDMI_REINIT_STEPS-1) reinit_armed<=1'b1;
                    else reinit_steps<=reinit_steps+1'b1;
                end
            end
            if(disp_new_frame) begin
                if(heartbeat_count==29) begin heartbeat<=!heartbeat; heartbeat_count<=0; end
                else heartbeat_count<=heartbeat_count+1'b1;
            end
        end
    end
    assign clr_err_pulse_ctrl=clear_short || ((OPT_CTRL_EN != 0) && opt_clr_err_pulse);
    assign hdmi_reinit_pulse_ctrl=reinit_pulse || ((OPT_CTRL_EN != 0) && opt_hdmi_reinit_pulse);
    reg [7:0] controls1,controls2,controls3,controls;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin controls1<=8'h08; controls2<=8'h08; controls3<=8'h08; controls<=8'h08; end
        else begin
            controls1<={sw2,blend_sel,view_sel}; controls2<=controls1; controls3<=controls2;
            if (controls2==controls3) controls<=controls3;
        end
    end
    // Bit 6 transports the debounced KEY6 level: short release toggles vegetation OSD,
    // holding >= 1 s arms baseline capture (BASE?), and a short release within 3 s confirms.
    // Bit 7 transports the debounced KEY7 level over the same constrained
    // sw2 -> controls1 path as the other options. Classify gestures only
    // after synchronization, so the engine state never crosses to clk_ctrl.
    localparam integer KEY6_HOLD_CYC=VOUT_FREQ>=2 ? VOUT_FREQ : 1;
    localparam integer KEY6_ARM_CYC=VOUT_FREQ>=2 ? (VOUT_FREQ*3) : 3;
    localparam integer KEY7_HOLD_CYC=VOUT_FREQ>=2 ? VOUT_FREQ/2 : 1;
    function integer key7_bits;
        input integer last_count;
        begin
            key7_bits=1;
            while(last_count>1) begin key7_bits=key7_bits+1; last_count=last_count>>1; end
        end
    endfunction
    reg [key7_bits(KEY6_HOLD_CYC-1)-1:0] key6_ticks;
    reg [key7_bits(KEY6_ARM_CYC)-1:0] key6_arm_ticks;
    reg key6_was_down,key6_consumed,veg_osd_en;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {key6_ticks,key6_arm_ticks,key6_was_down,key6_consumed}<=0;
            {veg_base_armed_vout,veg_base_confirm_vout}<=0;
            veg_osd_en<=OSD_DEFAULT;
        end else begin
            veg_base_confirm_vout<=0;
            key6_was_down<=controls[6];
            // The deadline runs even during a hold. An overdue second
            // press must be released before a new gesture can start.
            if(veg_base_armed_vout && key6_arm_ticks<=1) begin
                veg_base_armed_vout<=1'b0;
                key6_arm_ticks<=0;
                key6_consumed<=controls[6];
                key6_ticks<=0;
            end else begin
                if(veg_base_armed_vout) key6_arm_ticks<=key6_arm_ticks-1'b1;
                if(!controls[6]) begin
                    key6_ticks<=0;
                    key6_consumed<=0;
                    if(key6_was_down && !key6_consumed) begin
                        if(veg_base_armed_vout) begin
                            veg_base_confirm_vout<=1'b1;
                            veg_base_armed_vout<=1'b0;
                            key6_arm_ticks<=0;
                            veg_osd_en<=1'b1;
                        end else begin
                            veg_osd_en<=!veg_osd_en;
                        end
                    end
                end else if(!key6_consumed) begin
                    if(key6_ticks==KEY6_HOLD_CYC-1) begin
                        if(!veg_base_armed_vout) begin
                            veg_base_armed_vout<=1'b1;
                            key6_arm_ticks<=KEY6_ARM_CYC;
                        end
                        key6_consumed<=1'b1;
                    end else key6_ticks<=key6_ticks+1'b1;
                end
            end
            if ((OPT_CTRL_EN != 0) && opt_veg_base_confirm) begin
                veg_base_confirm_vout<=1'b1;
                veg_base_armed_vout<=1'b0;
                key6_arm_ticks<=0;
                veg_osd_en<=1'b1;
            end
        end
    end
    reg [key7_bits(KEY7_HOLD_CYC-1)-1:0] key7_ticks;
    reg key7_was_down,key7_consumed,preset_toggle;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            {key7_ticks,key7_was_down,key7_consumed,preset_toggle,auto_start_vout,auto_cancel_vout}<=0;
        end else begin
            auto_start_vout<=0; auto_cancel_vout<=0;
            key7_was_down<=controls[7];
            if(!controls[7]) begin
                if(key7_was_down && !key7_consumed) preset_toggle<=!preset_toggle;
                key7_ticks<=0; key7_consumed<=0;
            end else if(!key7_consumed) begin
                if(!key7_was_down && auto_busy_vout) begin
                    auto_cancel_vout<=1; key7_consumed<=1;
                end else if(key7_ticks==KEY7_HOLD_CYC-1) begin
                    auto_start_vout<=1; key7_consumed<=1;
                end else key7_ticks<=key7_ticks+1'b1;
            end
            if ((OPT_CTRL_EN != 0) && opt_auto_start)  auto_start_vout<=1'b1;
            if ((OPT_CTRL_EN != 0) && opt_auto_cancel) auto_cancel_vout<=1'b1;
        end
    end
    wire use_opt_hmi = (OPT_CTRL_EN != 0) && opt_hmi_ovr_en;
    // Legacy simulation exposes the preset toggle as the virtual UDP enable.
    assign en_eth_tx_vout=(OPT_CTRL_EN != 0) ? (preset_toggle ^ opt_preset_toggle) : preset_toggle;
    assign en_osd_vout=use_opt_hmi ? opt_hmi_osd_val : veg_osd_en;
    assign en_dp_seam_vout=use_opt_hmi ? opt_hmi_dp : controls[5];
    assign view_mode_vout=use_opt_hmi ? opt_hmi_view : controls[1:0];
    assign blend_mode_vout=use_opt_hmi ? opt_hmi_blend : controls[3:2];
    assign en_color_comp_vout=(use_opt_hmi ? opt_hmi_color : controls[4]) && view_mode_vout!=`VIEW_LEFT && view_mode_vout!=`VIEW_RIGHT;
    wire [7:0] diagnostic_led={hdmi_configured,param_updated_led,cam_drop_err_r,cam_drop_err_l,
                              cam_sync_ok,cam_init_done,ddr_init_done,pll_locked};
    wire rate_grade=out_fps_val>=60 || (out_fps_val>=25 && heartbeat);
    assign led=!ready_pipe[1] || diagnostic_hold ? diagnostic_led :
               {cam_drop_err_l || cam_drop_err_r,cam_sync_ok,blend_sel,view_sel,rate_grade,heartbeat};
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
