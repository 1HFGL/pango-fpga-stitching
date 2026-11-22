// The runner imports the board's production parameters, core, and MS7210 instance.
// The native PHY clock network is present. Only the DDR controller and memory
// are replaced by a registered UI traffic sink/source. Never program this top.
`include "probe_core_board.vh"
    wire [2:0] region_clk;
    mes50hp_probe_phy phy(clk_50m,sys_rst_n,shared_ioclk,shared_locked,
        ref50_global,clk_ddr_ui_in,phy_ioclk_gate,region_clk);
    assign phy_pll_reset=!sys_rst_n;
    stitch_reset ready_sync(clk_ddr_ui_in,sys_rst_n && shared_locked,ddr_calibrated);

    reg reading,writing;
    reg [3:0] remaining;
    reg [27:0] address;
    assign ui_awready=!reading && !writing;
    assign ui_arready=ui_awready && !ui_awvalid;
    assign ui_wready=writing;
    assign ui_wlast=writing && remaining==0;
    assign ui_rvalid=reading;
    assign ui_rlast=reading && remaining==0;
    always @(posedge clk_ddr_ui_in or negedge ddr_calibrated) begin
        if(!ddr_calibrated) begin reading<=0; writing<=0; remaining<=0; address<=0; end
        else if(ui_awvalid && ui_awready) begin
            writing<=1; remaining<=ui_awlen; address<=ui_awaddr;
        end else if(ui_arvalid && ui_arready) begin
            reading<=1; remaining<=ui_arlen; address<=ui_araddr;
        end else if(reading || writing) begin
            remaining<=remaining-1'b1; address<=address+1'b1;
            if(remaining==0) begin reading<=0; writing<=0; end
        end
    end
    // Each byte lane influences its own read data and one physical witness.
    wire [31:0] lane_parity;
    genvar lane;
    generate for(lane=0;lane<32;lane=lane+1) begin : ui_lane
        reg [7:0] stamp;
        wire [7:0] salt={address[(lane+21)%28],address[(lane+18)%28],
                         address[(lane+15)%28],address[(lane+12)%28],address[(lane+9)%28],
                         address[(lane+6)%28],address[(lane+3)%28],address[lane%28]};
        always @(posedge clk_ddr_ui_in or negedge ddr_calibrated)
            if(!ddr_calibrated) stamp<=lane+1;
            else if(writing && ui_wstrb[lane]) stamp<=ui_wdata[lane*8+:8]^salt;
            else if(reading) stamp<={stamp[6:0],stamp[7]^stamp[5]}^salt;
        assign ui_rdata[lane*8+:8]=stamp;
        assign lane_parity[lane]=^stamp;
    end endgenerate
    reg [7:0] witness;
    reg [2:0] board_status;
    always @(posedge clk_ctrl or negedge rst_ctrl_n)
        if(!rst_ctrl_n) board_status<=0;
        else board_status<={hdmi_configured,^digit_select,^digit_segments};
    always @(posedge clk_ddr_ui_in or negedge ddr_calibrated)
        if(!ddr_calibrated) witness<=0;
        else witness<=lane_parity[7:0]^lane_parity[15:8]^lane_parity[23:16]^
                      lane_parity[31:24]^{5'd0,board_status};
    genvar region;
    generate for(region=0;region<3;region=region+1) begin : regional_load
        GTP_OSERDES #(.OSERDES_MODE("OSER8")) sink(
            .RCLK(clk_ddr_ui_in),.SERCLK(region_clk[region]),.OCLK(1'b0),
            .RST(1'b0),.DI(witness),.TI(4'd0),.DO(region_pin[region]),.TQ());
    end endgenerate
endmodule
