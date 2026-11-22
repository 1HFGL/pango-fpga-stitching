// PDS connectivity experiment with one output serializer in each DDR region.
// The run script extracts the actual clock primitives from DDR3_50H.v.
// No DDR commands or training are generated. This top is for routing reports.
`timescale 1ns/1ps
module mes50hp_clock_probe(
    input wire clk_50m,sys_rst_n,cam_l_pclk,cam_r_pclk,
    output wire hdmi_pclk,eth_txc,eth_tx_ctl,
    output wire [2:0] region_pin,
    output wire [7:0] led
);
    wire ref50,ui,gate,shared_ioclk,shared_locked,locked;
    wire [2:0] ioclk;
    mes50hp_probe_phy phy(clk_50m,sys_rst_n,shared_ioclk,shared_locked,ref50,ui,gate,ioclk);
    mes50hp_probe_core core(ref50,sys_rst_n,cam_l_pclk,cam_r_pclk,ui,gate,
                            shared_ioclk,shared_locked,locked,hdmi_pclk,eth_txc,eth_tx_ctl,led);
    reg [7:0] pattern;
    always @(posedge ui or negedge sys_rst_n)
        if(!sys_rst_n) pattern<=1; else pattern<={pattern[6:0],pattern[7]^pattern[5]};
    genvar g;
    generate for(g=0;g<3;g=g+1) begin : regional_load
        GTP_OSERDES #(.OSERDES_MODE("OSER8")) sink(
            .RCLK(ui),.SERCLK(ioclk[g]),.OCLK(1'b0),.RST(!locked),
            .DI(pattern),.TI(4'd0),.DO(region_pin[g]),.TQ());
    end endgenerate
endmodule

module mes50hp_probe_core(input wire ref50,resetn,lp,rp,ui,gate,
    output wire shared,shared_lock,locked,hp,ec,ctl,output wire [7:0] led);
    wire ctrl,video,eth,eth90,ctrl_release,video_release,ui_release,l_release,r_release;
    sys_clk_rst u_sys_clk_rst(.clk_50m(ref50),.sys_rst_n(resetn),.cam_l_pclk(lp),.cam_r_pclk(rp),
        .clk_ddr_ui_in(ui),.ddr_init_done(1'b1),.phy_pll_reset(!resetn),.phy_ioclk_gate(gate),
        .shared_ioclk(shared),.shared_locked(shared_lock),.clk_eth_tx(eth),.clk_eth_tx90(eth90),
        .clk_ctrl(ctrl),.clk_vout(video),.clk_ddr_ui(),.cam_l_xclk(),.cam_r_xclk(),
        .pll_locked(locked),.rst_ctrl_n(ctrl_release),.rst_vout_n(video_release),
        .rst_ddr_n(ui_release),.rst_caml_n(l_release),.rst_camr_n(r_release),
        .cam_rst_n_sync(),.cam_pwdn_sync());
    stitch_oddr hdmi_forward(video,!video_release,1'b0,1'b1,hp);
    stitch_oddr eth_forward(eth,!resetn,1'b1,1'b0,ec);
    reg eth_pattern;
    always @(posedge eth or negedge resetn)
        if(!resetn) eth_pattern<=0; else eth_pattern<=!eth_pattern;
    stitch_oddr eth_control(eth,!resetn,eth_pattern,!eth_pattern,ctl);
    assign led={shared_lock,locked,l_release,r_release,ctrl_release,video_release,ui_release,gate};
endmodule

module mes50hp_probe_phy(input wire ref_clk,resetn,shared_ioclk,shared_locked,
    output wire ref50_global,ddrphy_clkin,phy_ioclk_gate,output wire [2:0] ioclk);
    wire pll_clkin,ioclk_gate_clk_pll,ioclk_gate_clk;
    wire [1:0] pll_ioclk_lock,ddrphy_ioclk_source;
    wire [8:0] ddrphy_ioclk;
    wire ddrphy_pll_rst=!resetn;
    wire ddrphy_dqs_rst=!resetn;
    wire phy_pll_reset;
    reg ddrphy_ioclk_gate;
    always @(posedge ioclk_gate_clk or negedge resetn)
        if(!resetn) ddrphy_ioclk_gate<=0; else ddrphy_ioclk_gate<=1;
    `include "probe_phy_clock_cells.vh"
endmodule
