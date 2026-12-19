`timescale 1ns/1ps
`include "stitch_params.vh"

module mes50hp_board_top #(
    parameter [9:0]   CAM_W       = `DEF_CAM_W,
    parameter [9:0]   CAM_H       = `DEF_CAM_H,
    parameter [10:0]  PANO_W      = `DEF_PANO_W,
    parameter [9:0]   PANO_H      = `DEF_PANO_H,
    parameter [3:0]   SKIP_FRAMES = 4'd8,
    parameter integer ONE_SEC_CYC = 50_000_000,
    parameter integer VOUT_SEC_CYC = 49_200_000,
    parameter integer OPT_CTRL_EN = 0,
    parameter integer OPT_HDMI_RX = 0
) (
    // 板载系统时钟、复位与串口 (MES-HDMI-BASE V1.1: 外部 3.3V USB-TTL 接 J16.15/16)
    input  wire        clk_50m,
    input  wire        sys_rst_n,
    input  wire        uart_rx,
    output wire        uart_tx,

    // KEY0..2 (B1/R9/R8) select view, blend, clear. KEY3 (U6) is sys_rst_n.
    // KEY4..6 (T7/W9/Y8) toggle color, DP and OSD. KEY7 (Y7) controls calibration.
    input  wire [2:0]  key_n,
    input  wire [3:0]  option_key_n,
    output wire [7:0]  led,

    // J17 on DOUBLE-DVP-OV5640 carries separate resets. U27 supplies XCLK.
    output wire        cam_l_rst_n,
    output wire        cam_r_rst_n,

    // 左目 OV5640 DVP & SCCB 接口
    input  wire        cam_l_pclk,
    input  wire        cam_l_vsync,
    input  wire        cam_l_href,
    input  wire [7:0]  cam_l_data,
    output wire        cam_l_scl,
    inout  wire        cam_l_sda,

    // 右目 OV5640 DVP & SCCB 接口
    input  wire        cam_r_pclk,
    input  wire        cam_r_vsync,
    input  wire        cam_r_href,
    input  wire [7:0]  cam_r_data,
    output wire        cam_r_scl,
    inout  wire        cam_r_sda,

    // MS7210 RGB24 (Bank 0 on MES-HDMI-BASE V1.1), CLB7INH 1024x600
    output reg         hdmi_rst_n,
    output wire        hdmi_pclk,
    output wire        hdmi_vsync,
    output wire        hdmi_hsync,
    output wire        hdmi_de,
    output wire [23:0] hdmi_rgb,
    output wire hdmi_i2c_scl,
    inout wire hdmi_i2c_sda,
    output wire mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n,mem_odt,
    output wire [14:0] mem_a,
    output wire [2:0] mem_ba,
    output wire [3:0] mem_dm,
    inout wire [3:0] mem_dqs,mem_dqs_n,
    inout wire [31:0] mem_dq
    /* LAB_HDMI_IN_PORTS */
);
    /* LAB_HDMI_IN_DECLS_BEGIN */
    wire       hdmi_rx_rst_n;
    wire       hdmi_rx_scl;
    wire       hdmi_rx_sda;
    wire       hdmi_rx_pclk = 1'b0;
    wire       hdmi_rx_de   = 1'b0;
    wire [7:0] hdmi_rx_g    = 8'd0;
    /* LAB_HDMI_IN_DECLS_END */
    wire       ms7200_connected;
    wire       ms7200_edid_done;
    wire       ms7200_rx_locked;
    wire [1:0] ms7200_clk_sts;
    wire ref50_global,phy_pll_reset,phy_ioclk_gate,shared_ioclk,shared_locked;
    // Diagnostic LED8 reports completion of the MS7210 acknowledged write sequence.
    wire clk_ddr_ui_in,ddr_calibrated,clk_ctrl,rst_ctrl_n,hdmi_configured,hdmi_reinit_pulse;
    wire [1:0] option_press;
    reg [1:0] latched_options;
    wire key6_down,key7_down;
    wire [3:0] sw={key7_down,key6_down,latched_options};
    genvar k;
    generate for(k=0;k<2;k=k+1) begin : option_buttons
        stitch_key_press #(ONE_SEC_CYC) filter(clk_ctrl,rst_ctrl_n,option_key_n[k],option_press[k]);
    end endgenerate
    stitch_key_state #(ONE_SEC_CYC) osd_key(.clk(clk_ctrl),.rst_n(rst_ctrl_n),
        .key_n(option_key_n[2]),.press(),.down(key6_down));
    stitch_key_state #(ONE_SEC_CYC) calib_key(.clk(clk_ctrl),.rst_n(rst_ctrl_n),
        .key_n(option_key_n[3]),.press(),.down(key7_down));
`ifdef SIM
    localparam [1:0] SW_DEFAULT = 2'b00;
    localparam [0:0] OSD_DEFAULT = 1'b0;
    localparam integer FLAT_PRESET = 0;
`else
    // Video board boots with color equalization (KEY4), DP seam (KEY5), and
    // vegetation monitoring OSD (KEY6) active. KEY6 short toggles OSD, hold>=1s+press
    // confirms baseline capture; KEY7 short cycles presets, hold>=0.5s calibrates.
    localparam [1:0] SW_DEFAULT = 2'b11;
    localparam [0:0] OSD_DEFAULT = 1'b1;
    localparam integer FLAT_PRESET = 1;
`endif
    always @(posedge clk_ctrl or negedge rst_ctrl_n)
        if (!rst_ctrl_n) latched_options<=SW_DEFAULT; else latched_options<=latched_options^option_press;
    assign cam_r_rst_n=cam_l_rst_n;
    // The board example holds the common MS7200/MS7210 reset for 1 ms.
    localparam HDMI_RESET_TICKS=ONE_SEC_CYC>=1000 ? ONE_SEC_CYC/1000 : 1;
    reg [15:0] hdmi_reset_count;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin hdmi_reset_count<=0; hdmi_rst_n<=0; end
        else if (hdmi_reinit_pulse) begin hdmi_reset_count<=0; hdmi_rst_n<=0; end
        else if (!hdmi_rst_n) begin
            if (hdmi_reset_count==HDMI_RESET_TICKS-1) hdmi_rst_n<=1;
            else hdmi_reset_count<=hdmi_reset_count+1'b1;
        end
    end
    wire [27:0] ui_awaddr;
    wire [3:0] ui_awlen;
    wire ui_awvalid;
    wire ui_awready;
    wire [255:0] ui_wdata;
    wire [31:0] ui_wstrb;
    wire ui_wready;
    wire ui_wlast;
    wire [27:0] ui_araddr;
    wire [3:0] ui_arlen;
    wire ui_arvalid;
    wire ui_arready;
    wire [255:0] ui_rdata;
    wire ui_rvalid;
    wire ui_rlast;
    top_dual_stitch #(.CAM_W(CAM_W),.CAM_H(CAM_H),.PANO_W(PANO_W),.PANO_H(PANO_H),
        .SKIP_FRAMES(SKIP_FRAMES),.ONE_SEC_CYC(ONE_SEC_CYC),.FLAT_PRESET(FLAT_PRESET),
        .OSD_DEFAULT(OSD_DEFAULT),.VOUT_SEC_CYC(VOUT_SEC_CYC),.OPT_CTRL_EN(OPT_CTRL_EN),
        .OPT_HDMI_RX(OPT_HDMI_RX)) core(
        .clk_50m(ref50_global),.hdmi_configured(hdmi_configured),.hdmi_reinit_pulse(hdmi_reinit_pulse),
        .phy_pll_reset(phy_pll_reset),.phy_ioclk_gate(phy_ioclk_gate),
        .shared_ioclk(shared_ioclk),.shared_locked(shared_locked),
        .sys_rst_n(sys_rst_n),
        .uart_rx(uart_rx),
        .uart_tx(uart_tx),
        .key_n({1'b1,key_n}),
        .sw(sw),
        .led(led),
        .seg_sel(),
        .seg_data(),
        .cam_rst_n(cam_l_rst_n),
        .cam_pwdn(),
        .cam_l_xclk(),
        .cam_l_pclk(cam_l_pclk),
        .cam_l_vsync(cam_l_vsync),
        .cam_l_href(cam_l_href),
        .cam_l_data(cam_l_data),
        .cam_l_scl(cam_l_scl),
        .cam_l_sda(cam_l_sda),
        .cam_r_xclk(),
        .cam_r_pclk(cam_r_pclk),
        .cam_r_vsync(cam_r_vsync),
        .cam_r_href(cam_r_href),
        .cam_r_data(cam_r_data),
        .cam_r_scl(cam_r_scl),
        .cam_r_sda(cam_r_sda),
        .hdmi_pclk(hdmi_pclk),
        .hdmi_vsync(hdmi_vsync),
        .hdmi_hsync(hdmi_hsync),
        .hdmi_de(hdmi_de),
        .hdmi_rgb(hdmi_rgb),
        .eth_rst_n(),
        .eth_txc(),
        .eth_tx_ctl(),
        .eth_txd(),
        .clk_ddr_ui_in(clk_ddr_ui_in),.ddr_calibrated(ddr_calibrated),
        .clk_ctrl_out(clk_ctrl),.rst_ctrl_out(rst_ctrl_n),
        .ui_awaddr(ui_awaddr),
        .ui_awlen(ui_awlen),
        .ui_awvalid(ui_awvalid),
        .ui_awready(ui_awready),
        .ui_wdata(ui_wdata),
        .ui_wstrb(ui_wstrb),
        .ui_wready(ui_wready),
        .ui_wlast(ui_wlast),
        .ui_araddr(ui_araddr),
        .ui_arlen(ui_arlen),
        .ui_arvalid(ui_arvalid),
        .ui_arready(ui_arready),
        .ui_rdata(ui_rdata),
        .ui_rvalid(ui_rvalid),
        .ui_rlast(ui_rlast),
        .opt_hdmi_pclk(hdmi_rx_pclk),
        .opt_hdmi_de(hdmi_rx_de),
        .opt_hdmi_g(hdmi_rx_g),
        .opt_ms7200_connected(ms7200_connected),
        .opt_ms7200_edid_done(ms7200_edid_done),
        .opt_ms7200_rx_locked(ms7200_rx_locked),
        .opt_ms7200_clk_sts(ms7200_clk_sts));
    mes50hp_ms7210_init hdmi_init(.clk(clk_ctrl),.rst_n(hdmi_rst_n),
        .scl(hdmi_i2c_scl),.sda(hdmi_i2c_sda),.configured(hdmi_configured));
    generate if ((OPT_CTRL_EN != 0) && (OPT_HDMI_RX != 0)) begin : gen_lab_ms7200
        assign hdmi_rx_rst_n = hdmi_rst_n;
        opt_ms7200_init #(.CLK_FREQ(ONE_SEC_CYC)) u_ms7200_init (
            .clk              (clk_ctrl),
            .rst_n            (hdmi_rst_n),
            .scl              (hdmi_rx_scl),
            .sda              (hdmi_rx_sda),
            .ms7200_connected (ms7200_connected),
            .ms7200_edid_done (ms7200_edid_done),
            .ms7200_rx_locked (ms7200_rx_locked),
            .ms7200_clk_sts   (ms7200_clk_sts)
        );
    end else begin : gen_lab_ms7200_stub
        assign hdmi_rx_rst_n    = 1'b1;
        assign hdmi_rx_scl      = 1'b1;
        assign hdmi_rx_sda      = 1'bz;
        assign ms7200_connected = 1'b0;
        assign ms7200_edid_done = 1'b0;
        assign ms7200_rx_locked = 1'b0;
        assign ms7200_clk_sts   = 2'd0;
    end endgenerate
`ifdef SIM
    assign ref50_global=clk_50m;
    assign phy_pll_reset=!sys_rst_n;
    assign phy_ioclk_gate=sys_rst_n;
    stitch_ddr3_sim #(CAM_W,CAM_H) phy_model(.resetn(sys_rst_n),.ddrphy_clkin(clk_ddr_ui_in),
        .calibrated(ddr_calibrated),.ui_awaddr(ui_awaddr),
        .ui_awlen(ui_awlen),
        .ui_awvalid(ui_awvalid),
        .ui_awready(ui_awready),
        .ui_wdata(ui_wdata),
        .ui_wstrb(ui_wstrb),
        .ui_wready(ui_wready),
        .ui_wlast(ui_wlast),
        .ui_araddr(ui_araddr),
        .ui_arlen(ui_arlen),
        .ui_arvalid(ui_arvalid),
        .ui_arready(ui_arready),
        .ui_rdata(ui_rdata),
        .ui_rvalid(ui_rvalid),
        .ui_rlast(ui_rlast));
    assign {mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n,mem_odt}=9'b001011110;
    assign {mem_a,mem_ba,mem_dm}=0;
`else
    DDR3_50H phy(.ref_clk(clk_50m),.ref50_global(ref50_global),
        .phy_pll_reset(phy_pll_reset),.phy_ioclk_gate(phy_ioclk_gate),
        .shared_ioclk(shared_ioclk),.shared_locked(shared_locked),.resetn(sys_rst_n),.ddr_init_done(ddr_calibrated),.ddrphy_clkin(clk_ddr_ui_in),
        .axi_awaddr(ui_awaddr),.axi_awuser_ap(1'b0),.axi_awuser_id(4'd0),.axi_awlen(ui_awlen),
        .axi_awready(ui_awready),.axi_awvalid(ui_awvalid),.axi_wdata(ui_wdata),.axi_wstrb(ui_wstrb),
        .axi_wready(ui_wready),.axi_wusero_last(ui_wlast),.axi_araddr(ui_araddr),
        .axi_aruser_ap(1'b0),.axi_aruser_id(4'd0),.axi_arlen(ui_arlen),.axi_arready(ui_arready),
        .axi_arvalid(ui_arvalid),.axi_rdata(ui_rdata),.axi_rlast(ui_rlast),.axi_rvalid(ui_rvalid),
        .apb_clk(1'b0),.apb_rst_n(1'b1),.apb_sel(1'b0),.apb_enable(1'b0),.apb_addr(8'd0),
        .apb_write(1'b0),.apb_wdata(16'd0),.force_ck_dly_en(1'b0),.force_ck_dly_set_bin(8'h05),
        .init_read_clk_ctrl(2'b00),.init_slip_step(4'd0),.force_read_clk_ctrl(1'b0),
        .ddrphy_gate_update_en(1'b0),.rd_fake_stop(1'b0),
        .mem_rst_n(mem_rst_n),.mem_ck(mem_ck),.mem_ck_n(mem_ck_n),.mem_cke(mem_cke),.mem_cs_n(mem_cs_n),
        .mem_ras_n(mem_ras_n),.mem_cas_n(mem_cas_n),.mem_we_n(mem_we_n),.mem_odt(mem_odt),
        .mem_a(mem_a),.mem_ba(mem_ba),.mem_dqs(mem_dqs),.mem_dqs_n(mem_dqs_n),.mem_dq(mem_dq),.mem_dm(mem_dm));
`endif
endmodule
