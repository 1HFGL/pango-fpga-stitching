// Timing-only harness. The pads, PLLs, DVP capture and output registers come
// from the board design. A video-domain pattern replaces the frame processor.
`timescale 1ns/1ps
module mes50hp_io_probe(
    input wire clk_50m, sys_rst_n,
    input wire cam_l_pclk, cam_l_vsync, cam_l_href,
    input wire [7:0] cam_l_data,
    input wire cam_r_pclk, cam_r_vsync, cam_r_href,
    input wire [7:0] cam_r_data,
    output wire hdmi_pclk, hdmi_vsync, hdmi_hsync, hdmi_de,
    output wire [23:0] hdmi_rgb,
    output wire eth_txc, eth_tx_ctl,
    output wire [3:0] eth_txd,
    output wire [1:0] led
);
    wire ref50, video, eth, eth90, video_reset_n, left_reset_n, right_reset_n;
    GTP_CLKBUFG input_buffer(.CLKIN(clk_50m), .CLKOUT(ref50));
    mes50hp_io_clocks core(ref50, sys_rst_n, cam_l_pclk, cam_r_pclk, video, eth, eth90,
                          video_reset_n, left_reset_n, right_reset_n);

    wire [15:0] left_pixel, right_pixel;
    wire left_valid, right_valid, left_drop, right_drop;
    dvp_rx_channel left(.cam_pclk(cam_l_pclk), .rst_cam_n(left_reset_n), .cam_init_done(1'b1),
        .cam_vsync(cam_l_vsync), .cam_href(cam_l_href), .cam_data(cam_l_data),
        .frame_vsync(),.rx_pix_valid(left_valid), .rx_pix_rgb565(left_pixel), .rx_drop_err(left_drop),
        .rx_pix_col(), .rx_pix_row(), .rx_frame_sof(), .rx_frame_eof());
    dvp_rx_channel right(.cam_pclk(cam_r_pclk), .rst_cam_n(right_reset_n), .cam_init_done(1'b1),
        .cam_vsync(cam_r_vsync), .cam_href(cam_r_href), .cam_data(cam_r_data),
        .frame_vsync(),.rx_pix_valid(right_valid), .rx_pix_rgb565(right_pixel), .rx_drop_err(right_drop),
        .rx_pix_col(), .rx_pix_row(), .rx_frame_sof(), .rx_frame_eof());
    assign led[0] = (^left_pixel) ^ left_valid ^ left_drop;
    assign led[1] = (^right_pixel) ^ right_valid ^ right_drop;

    reg [26:0] pattern;
    always @(posedge video or negedge video_reset_n) begin
        if (!video_reset_n) pattern <= 27'd1;
        else pattern <= {pattern[25:0],pattern[26] ^ pattern[4] ^ pattern[1] ^ pattern[0]};
    end
    hdmi_tx_packer display(.clk_vout(video), .rst_vout_n(video_reset_n), .view_mode(2'd0),
        .osd_vsync(pattern[26]), .osd_hsync(pattern[25]), .osd_de(pattern[24]),
        .osd_rgb(pattern[23:0]), .osd_l_rgb(pattern[23:0]), .osd_r_rgb(pattern[23:0]),
        .osd_valid_mask(1'b1), .osd_on_seam(1'b0), .hdmi_pclk(hdmi_pclk),
        .hdmi_vsync(hdmi_vsync), .hdmi_hsync(hdmi_hsync), .hdmi_de(hdmi_de), .hdmi_rgb(hdmi_rgb));
    eth_udp_tx ethernet(.clk_eth_tx(eth), .clk_eth_tx90(eth90), .clk_vout(video),
        .rst_vout_n(video_reset_n), .en_eth_tx(1'b1), .osd_vsync(pattern[26]),
        .osd_hsync(pattern[25]), .osd_de(pattern[24]), .osd_rgb(pattern[23:0]),
        .eth_txc(eth_txc), .eth_tx_ctl(eth_tx_ctl), .eth_txd(eth_txd),
        .eth_rst_n(), .eth_link_up());
endmodule

module mes50hp_io_clocks(input wire ref50, reset_n, left_pclk, right_pclk,
    output wire video, eth, eth90, video_reset_n, left_reset_n, right_reset_n);
    sys_clk_rst u_sys_clk_rst(.clk_50m(ref50), .sys_rst_n(reset_n),
        .cam_l_pclk(left_pclk), .cam_r_pclk(right_pclk), .clk_ddr_ui_in(ref50),
        .ddr_init_done(1'b1), .phy_pll_reset(!reset_n), .phy_ioclk_gate(1'b1),
        .clk_vout(video), .clk_eth_tx(eth), .clk_eth_tx90(eth90), .rst_vout_n(video_reset_n),
        .rst_caml_n(left_reset_n), .rst_camr_n(right_reset_n), .shared_ioclk(),
        .shared_locked(), .clk_ctrl(), .clk_ddr_ui(), .cam_l_xclk(), .cam_r_xclk(),
        .pll_locked(), .rst_ctrl_n(), .rst_ddr_n(), .cam_rst_n_sync(), .cam_pwdn_sync());
endmodule
