// sys_clk_rst | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module sys_clk_rst (
    input  wire clk_50m,          // 板载 50MHz 晶振
    input  wire sys_rst_n,        // 板载低有效复位按键
    input  wire cam_l_pclk,       // 左 OV5640 随路像素时钟
    input  wire cam_r_pclk,       // 右 OV5640 随路像素时钟
    input  wire clk_ddr_ui_in,    // 来自 HMSS DDR3 IP 的 100MHz 用户时钟
    input  wire ddr_init_done,    // DDR3 校准完成标志

    input wire phy_pll_reset,phy_ioclk_gate,
    output wire shared_ioclk,shared_locked,
    output wire clk_eth_tx,clk_eth_tx90,
    output wire clk_ctrl,         // 50.00MHz 系统控制/I2C/UART/HMI 时钟
    output wire clk_vout,         // 49.20MHz 拼接与 1024x600@60.1Hz HDMI 像素主时钟
    output wire clk_ddr_ui,       // 100MHz DDR3 帧存仲裁时钟
    output wire cam_l_xclk,       // 24.00MHz 左摄像头同源 XCLK
    output wire cam_r_xclk,       // 24.00MHz 右摄像头同源 XCLK

    output wire pll_locked,       // PLL 锁定指示
    output wire rst_ctrl_n,       // clk_ctrl 域同步释放复位
    output wire rst_vout_n,       // clk_vout 域同步释放复位
    output wire rst_ddr_n,        // clk_ddr_ui 域同步释放复位
    output wire rst_caml_n,       // cam_l_pclk 域同步释放复位
    output wire rst_camr_n,       // cam_r_pclk 域同步释放复位

    output wire cam_rst_n_sync,   // 双目共用硬件复位 (同复位域同步释放)
    output wire cam_pwdn_sync     // 双目共用 PWDN (低有效工作)
);

    wire xclk;
    assign clk_ddr_ui=clk_ddr_ui_in;
`ifdef SIM
    reg ioclock=0;
    always #1.25 ioclock=~ioclock;
    assign shared_ioclk=ioclock && phy_ioclk_gate;
    assign shared_locked=pll_locked && !phy_pll_reset;
    reg vclock=0, camclock=0, mac_clock=0;
    always #10.162602 vclock=~vclock;
    always #20.833333 camclock=~camclock;
    always #4 mac_clock=~mac_clock;
    assign clk_eth_tx=mac_clock;
    assign #2 clk_eth_tx90=mac_clock;
    assign clk_ctrl=clk_50m;
    assign clk_vout=vclock;
    assign xclk=camclock;
    reg [3:0] locking;
    always @(posedge clk_50m or negedge sys_rst_n)
        if (!sys_rst_n) locking<=0; else locking<={locking[2:0],1'b1};
    assign pll_locked=locking[3];
`else
    wire master_lock,video_lock,mac_lock,raw24;
    // Independent board-reference branches; only video has one buffered parent PLL.
    // O0 keeps the PHY gate controlled by native training. O1/O2 are ungated.
    stitch_pll #(50,1,24,3,24,50,16,"TRUE",21) master_pll(
        clk_50m,phy_pll_reset,phy_ioclk_gate,shared_ioclk,clk_ctrl,raw24,master_lock);
    assign shared_locked=master_lock;
    GTP_CLKBUFG xclk_global(.CLKIN(raw24),.CLKOUT(xclk));
    stitch_pll #(24,1,41,20,20,20) video_pll(xclk,!master_lock,1'b1,clk_vout,,,video_lock);
    // CLKOUT1 supplies the optional +2 ns output. MES50HP uses CLKOUT0 for all RGMII pins.
    stitch_pll #(50,2,40,8,8,8,32) ethernet_pll(clk_50m,!sys_rst_n,1'b1,clk_eth_tx,clk_eth_tx90,,mac_lock);
    assign pll_locked=master_lock && video_lock && mac_lock;
`endif
    wire running=sys_rst_n && pll_locked;
    stitch_reset ctrl_reset(clk_ctrl,running,rst_ctrl_n);
    stitch_reset video_reset(clk_vout,running,rst_vout_n);
    stitch_reset memory_reset(clk_ddr_ui,running,rst_ddr_n);
    stitch_reset camera_reset(clk_ctrl,running && ddr_init_done,cam_rst_n_sync);
    stitch_reset left_reset(cam_l_pclk,cam_rst_n_sync,rst_caml_n);
    stitch_reset right_reset(cam_r_pclk,cam_rst_n_sync,rst_camr_n);
    assign cam_pwdn_sync=!running;
    stitch_oddr left_clock(xclk,!running,1'b1,1'b0,cam_l_xclk);
    stitch_oddr right_clock(xclk,!running,1'b1,1'b0,cam_r_xclk);
endmodule
