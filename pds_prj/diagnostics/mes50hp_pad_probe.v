// Package and electrical DRC only. Use PNR reports; never configure a board with this top.
`timescale 1ns/1ps
`include "stitch_params.vh"
`include "probe_board_ports.vh"
    reg [31:0] pattern;
    wire [31:0] sampled_dq;
    wire [3:0] sampled_dqs;
    wire feedback=^{pattern[31:29],uart_rx,key_n,option_key_n,
        cam_l_data,cam_r_data,cam_l_vsync,cam_l_href,cam_r_vsync,cam_r_href,
        cam_l_pclk,cam_r_pclk,cam_l_sda,cam_r_sda,hdmi_i2c_sda,sampled_dq,sampled_dqs};
    always @(posedge clk_50m or negedge sys_rst_n) begin
        if(!sys_rst_n) begin pattern<=1; hdmi_rst_n<=0; end
        else begin pattern<={pattern[30:0],feedback}; hdmi_rst_n<=pattern[31]; end
    end
    assign {led,hdmi_rgb}=pattern;
    assign {eth_txd,eth_txc,eth_tx_ctl,eth_rst_n,uart_tx}=pattern[7:0];
    assign {cam_l_scl,cam_r_scl,cam_l_rst_n,cam_r_rst_n,hdmi_i2c_scl,
            hdmi_hsync,hdmi_vsync,hdmi_de,hdmi_pclk}=pattern[18:10];
    assign cam_l_sda=pattern[0] ? 1'bz : 1'b0;
    assign cam_r_sda=pattern[1] ? 1'bz : 1'b0;
    assign hdmi_i2c_sda=pattern[2] ? 1'bz : 1'b0;
    assign {mem_a,mem_ba,mem_dm}=pattern[21:0];
    assign {mem_rst_n,mem_cke,mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n,mem_odt}=pattern[28:22];
    GTP_OUTBUFTCO ck(.O(mem_ck),.OB(mem_ck_n),.I(pattern[30]),.T(1'b0));
    genvar b;
    generate for(b=0;b<32;b=b+1) begin : dq
        GTP_IOBUF #(.TERM_DDR("ON")) pad(.IO(mem_dq[b]),.O(sampled_dq[b]),
            .I(pattern[b]),.T(pattern[31]));
    end
    for(b=0;b<4;b=b+1) begin : dqs
        GTP_IOBUFCO #(.TERM_DDR("ON")) pad(.IO(mem_dqs[b]),.IOB(mem_dqs_n[b]),
            .O(sampled_dqs[b]),.I(pattern[b]),.T(pattern[31]));
    end endgenerate
endmodule
