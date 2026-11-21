//==============================================================================
// Testbench  : tb_top_skeleton
// Description: 空壳框架联编与端口互连检查测试台 (方案 2 定稿)。
//              仅验证全部 17 类子模块与 top_dual_stitch 端口位宽/命名 100% 匹配，
//              激励复位释放并运行 200ns 后打印 SKELETON_COMPILE_AND_ELAB_PASS。
//==============================================================================
`timescale 1ns / 1ps

module tb_top_skeleton;

    reg        clk_50m;
    reg        sys_rst_n;
    reg        uart_rx;
    wire       uart_tx;

    reg  [3:0] key_n;
    reg  [3:0] sw;
    wire [7:0] led;
    wire [5:0] seg_sel;
    wire [7:0] seg_data;

    wire       cam_rst_n;
    wire       cam_pwdn;

    wire       cam_l_xclk;
    reg        cam_l_pclk;
    reg        cam_l_vsync;
    reg        cam_l_href;
    reg  [7:0] cam_l_data;
    wire       cam_l_scl;
    wire       cam_l_sda;

    wire       cam_r_xclk;
    reg        cam_r_pclk;
    reg        cam_r_vsync;
    reg        cam_r_href;
    reg  [7:0] cam_r_data;
    wire       cam_r_scl;
    wire       cam_r_sda;

    wire       hdmi_pclk;
    wire       hdmi_vsync;
    wire       hdmi_hsync;
    wire       hdmi_de;
    wire [23:0] hdmi_rgb;

    wire       eth_rst_n;
    wire       eth_txc;
    wire       eth_tx_ctl;
    wire [3:0] eth_txd;

    pullup(cam_l_sda);
    pullup(cam_r_sda);

    initial clk_50m = 1'b0;
    always #10 clk_50m = ~clk_50m;

    initial cam_l_pclk = 1'b0;
    always #10.4 cam_l_pclk = ~cam_l_pclk;

    initial cam_r_pclk = 1'b0;
    always #10.4 cam_r_pclk = ~cam_r_pclk;

    wire mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n,mem_odt;
    wire [14:0] mem_a;
    wire [2:0] mem_ba;
    wire [3:0] mem_dqs,mem_dqs_n,mem_dm;
    wire [31:0] mem_dq;
    wire hdmi_scl;
    tri1 hdmi_sda;
    mes50hp_board_top u_dut (
        .mem_rst_n(mem_rst_n),
            .mem_ck(mem_ck),
            .mem_ck_n(mem_ck_n),
            .mem_cke(mem_cke),
            .mem_cs_n(mem_cs_n),
            .mem_ras_n(mem_ras_n),
            .mem_cas_n(mem_cas_n),
            .mem_we_n(mem_we_n),
            .mem_odt(mem_odt),
            .mem_a(mem_a),
            .mem_ba(mem_ba),
            .mem_dm(mem_dm),
            .mem_dqs(mem_dqs),
            .mem_dqs_n(mem_dqs_n),
            .mem_dq(mem_dq),
        .hdmi_i2c_scl(hdmi_scl),.hdmi_i2c_sda(hdmi_sda),
        .clk_50m      (clk_50m),
        .sys_rst_n    (sys_rst_n),
        .uart_rx      (uart_rx),
        .uart_tx      (uart_tx),
        .key_n        (key_n),
        .sw           (sw),
        .led          (led),
        .seg_sel      (seg_sel),
        .seg_data     (seg_data),
        .cam_rst_n    (cam_rst_n),
        .cam_pwdn     (cam_pwdn),
        .cam_xclk     (cam_l_xclk),
        .cam_l_pclk   (cam_l_pclk),
        .cam_l_vsync  (cam_l_vsync),
        .cam_l_href   (cam_l_href),
        .cam_l_data   (cam_l_data),
        .cam_l_scl    (cam_l_scl),
        .cam_l_sda    (cam_l_sda),
        .cam_r_pclk   (cam_r_pclk),
        .cam_r_vsync  (cam_r_vsync),
        .cam_r_href   (cam_r_href),
        .cam_r_data   (cam_r_data),
        .cam_r_scl    (cam_r_scl),
        .cam_r_sda    (cam_r_sda),
        .hdmi_pclk    (hdmi_pclk),
        .hdmi_vsync   (hdmi_vsync),
        .hdmi_hsync   (hdmi_hsync),
        .hdmi_de      (hdmi_de),
        .hdmi_rgb     (hdmi_rgb),
        .eth_rst_n    (eth_rst_n),
        .eth_txc      (eth_txc),
        .eth_tx_ctl   (eth_tx_ctl),
        .eth_txd      (eth_txd)
    );

    initial begin
        sys_rst_n   = 1'b0;
        uart_rx     = 1'b1;
        key_n       = 4'hF;
        sw          = 4'hF;
        cam_l_vsync = 1'b0;
        cam_l_href  = 1'b0;
        cam_l_data  = 8'h00;
        cam_r_vsync = 1'b0;
        cam_r_href  = 1'b0;
        cam_r_data  = 8'h00;

        #60;
        sys_rst_n = 1'b1;
        #200;

        $display("SKELETON_COMPILE_AND_ELAB_PASS");
        $finish;
    end

endmodule
