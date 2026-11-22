`timescale 1ns/1ps
module tb_production_stress;
    reg refclk=0, pclk=0, reset_n=0;
    always #10 refclk=~refclk;
    always #10.417 pclk=~pclk;
    wire rpclk;
    assign #1.25 rpclk=pclk;
    reg [3:0] options=15;
    wire lscl,rscl,lrst,rrst,lv,rv,lh,rh,ls,rs;
    tri1 lsda,rsda;
    wire [7:0] ld,rd;
    wire hc,vs,de,txc,ctl;
    wire [23:0] rgb;
    wire [3:0] txd;
    tri1 hd_sda;
    wire hd_scl;
    reg hd_ack=0;
    integer i2c_byte;
    assign hd_sda=hd_ack ? 1'b0 : 1'bz;
    initial forever begin
        @(negedge hd_sda);
        if(hd_scl && reset_n) begin
            for(i2c_byte=0;i2c_byte<4;i2c_byte=i2c_byte+1) begin
                repeat(8) @(posedge hd_scl);
                @(negedge hd_scl); hd_ack=1; @(negedge hd_scl); hd_ack=0;
            end
        end
    end
    // Use the production raster, MAC, DDR/native bridge and both capture paths.
    // Shorten only initial camera skipping, SCCB setup and button debounce.
    mes50hp_board_top #(.SKIP_FRAMES(1),.ONE_SEC_CYC(1000)) dut(
        .clk_50m(refclk),.sys_rst_n(reset_n),.uart_rx(1'b1),.key_n(3'b111),.option_key_n(options),
        .cam_l_rst_n(lrst),.cam_r_rst_n(rrst),.cam_l_pclk(pclk),.cam_r_pclk(rpclk),
        .cam_l_vsync(lv),.cam_r_vsync(rv),.cam_l_href(lh),.cam_r_href(rh),.cam_l_data(ld),.cam_r_data(rd),
        .cam_l_scl(lscl),.cam_r_scl(rscl),.cam_l_sda(lsda),.cam_r_sda(rsda),
        .hdmi_pclk(hc),.hdmi_vsync(vs),.hdmi_de(de),.hdmi_rgb(rgb),
        .eth_txc(txc),.eth_tx_ctl(ctl),.eth_txd(txd),.eth_rst_n(),.uart_tx(),.led(),
        .hdmi_rst_n(),.hdmi_hsync(),.hdmi_i2c_scl(hd_scl),.hdmi_i2c_sda(hd_sda),
        .mem_rst_n(),.mem_ck(),.mem_ck_n(),.mem_cke(),.mem_cs_n(),.mem_ras_n(),.mem_cas_n(),
        .mem_we_n(),.mem_odt(),.mem_a(),.mem_ba(),.mem_dm(),.mem_dqs(),.mem_dqs_n(),.mem_dq());
    defparam dut.core.u_sccb_dual.CLK_FREQ=1600000,dut.hdmi_init.CLK_FREQ=1600000;
    model_ov5640 #(640,480,0,1600,800000,-1) left(pclk,lrst,lscl,lsda,ls,lv,lh,ld);
    model_ov5640 #(640,480,1,1600,800000,-1) right(rpclk,rrst,rscl,rsda,rs,rv,rh,rd);
    integer stall=0,period=0;
    reg checking=0;
    task die;
        input [8*96-1:0] reason;
        begin $display("tb_production_stress FAIL %0s t=%0t stall=%0d",reason,$time,stall); $finish; end
    endtask

    integer miss_l=0,miss_r=0,max_fifo_l=0,max_fifo_r=0,rejected=0,accepted=0;
    integer over_l=0,over_r=0,write_ops=0,read_ops=0;
    time blackout_start;
    integer first_over=-1,first_miss=-1;
    reg [1:0] before_bank;
    always @(posedge dut.core.u_ddr3_frame_hub.capture_l.overflow) if(checking) over_l=over_l+1;
    always @(posedge dut.core.u_ddr3_frame_hub.capture_r.overflow) if(checking) over_r=over_r+1;
    always @(posedge dut.core.u_ddr3_frame_hub.capture_l.overflow or posedge dut.core.u_ddr3_frame_hub.capture_r.overflow)
        if(checking && first_over<0) first_over=($time-blackout_start)/10;
    always @(posedge dut.core.clk_vout) if(checking) begin
        if(dut.core.coord_valid_l && !dut.core.u_strip_cache_l.hit) miss_l=miss_l+1;
        if(dut.core.coord_valid_r && !dut.core.u_strip_cache_r.hit) miss_r=miss_r+1;
        if(first_miss<0 && (miss_l || miss_r)) first_miss=($time-blackout_start)/10;
    end
    always @(posedge dut.core.clk_ddr_ui) if(checking) begin
        if(dut.core.u_ddr3_frame_hub.level_l>max_fifo_l) max_fifo_l=dut.core.u_ddr3_frame_hub.level_l;
        if(dut.core.u_ddr3_frame_hub.level_r>max_fifo_r) max_fifo_r=dut.core.u_ddr3_frame_hub.level_r;
        if(dut.ui_awvalid && dut.ui_awready) write_ops=write_ops+1;
        if(dut.ui_arvalid && dut.ui_arready) read_ops=read_ops+1;
        if(dut.core.u_ddr3_frame_hub.have_read && dut.core.u_ddr3_frame_hub.awvalid &&
           dut.core.u_ddr3_frame_hub.awready &&
           dut.core.u_ddr3_frame_hub.awaddr[24:22]%3==dut.core.u_ddr3_frame_hub.rd_bank)
            die("wrote to the displayed stereo bank");
        if(dut.core.u_ddr3_frame_hub.ws==1 && dut.core.u_ddr3_frame_hub.mark_l && dut.core.u_ddr3_frame_hub.mark_r) begin
            before_bank=dut.core.u_ddr3_frame_hub.wr_bank;
            #1;
            if(dut.core.u_ddr3_frame_hub.wr_bank==before_bank) rejected=rejected+1; else accepted=accepted+1;
        end
    end

    reg [15:0] hdmi_pixels [0:491519];
    integer hx=0,hy=0,hd_frames=0,pan_pixels=0,stamp=-1,torn=0;
    reg prev_de=0,prev_vs=0,raster_started=0;
    always @(posedge hc) if(checking) begin
        if(vs && !prev_vs) begin
            if(raster_started && (hy!=600 || hx!=0)) die("physical HDMI raster height");
            raster_started=1; hd_frames=hd_frames+1; hx=0;hy=0;stamp=-1;
        end
        if(de && raster_started) begin
            if(^rgb===1'bx || hx>=1024 || hy>=600) die("unknown pixel or invalid HDMI raster");
            if(hy>=48 && hy<528) begin
                hdmi_pixels[(hy-48)*1024+hx]={rgb[23:19],rgb[15:10],rgb[7:3]};
                pan_pixels=pan_pixels+1;
                // The sensor stamps both eyes in red. Use interior rows/columns
                // to exclude the warp's intentionally invalid image borders.
                if(hy>=64 && hy<512 && hx>=16 && hx<1008) begin
                    if(stamp<0) stamp=rgb[23:19];
                    if(stamp==0 || rgb[23:19]!=stamp) torn=torn+1;
                end
            end
            hx=hx+1;
        end
        if(prev_de && !de && raster_started) begin
            if(hx!=1024) die("physical HDMI raster width");
            hx=0; hy=hy+1;
        end
        prev_de=de;prev_vs=vs;
    end

    // Decode actual RGMII pins; the Ethernet payload is checked against
    // independently sampled HDMI pixels in the corresponding source line.
    reg [3:0] lo;
    reg low_ctl;
    reg [7:0] octet;
    reg [15:0] fid,tag,size,pixel;
    reg [31:0] crc,fcs;
    integer pos=0,packets=0,net_frames=0,expected_half=0,previous_id=-1,idx,k;
    reg capture_wire=0;
    always @(posedge txc) begin #1;lo=txd;low_ctl=ctl;end
    always @(negedge txc) begin
        #1;
        if(!checking || !raster_started) capture_wire=0;
        else if(!ctl) capture_wire=1;
        if(capture_wire && ctl) begin
            if(!low_ctl || ^{txd,lo}===1'bx) die("invalid RGMII nibble");
            octet={txd,lo};
            if(pos==0) begin crc=32'hffffffff; fcs=0;end
            if(pos>=8 && pos<1082) begin
                crc=crc^{24'b0,octet};
                for(k=0;k<8;k=k+1) crc=crc[0] ? (crc>>1)^32'hedb88320 : crc>>1;
            end
            if(pos<7 && octet!=8'h55) die("preamble");
            if(pos==7 && octet!=8'hd5) die("delimiter");
            if((pos==42 || pos==44) && octet!=8'h17) die("UDP port high");
            if((pos==43 || pos==45) && octet!=8'hd6) die("UDP port low");
            case(pos)
                50: if(octet!=8'haa) die("magic high");
                51: if(octet!=8'h55) die("magic low");
                52: fid[15:8]=octet; 53: fid[7:0]=octet;
                54: tag[15:8]=octet; 55: tag[7:0]=octet;
                56: size[15:8]=octet; 57: size[7:0]=octet;
                default: begin end
            endcase
            if(pos>=58 && pos<1082) begin
                if(tag[14:0]>=480 || size!=512) die("UDP half-line address/size");
                if(pos%2==0) pixel[15:8]=octet;
                else begin
                    pixel[7:0]=octet;
                    idx=tag[14:0]*1024+tag[15]*512+(pos-58)/2;
                    if(pixel!==hdmi_pixels[idx]) die("wire RGB565 differs from HDMI");
                end
            end
            if(pos>=1082 && pos<1086) fcs[(pos-1082)*8+:8]=octet;
            pos=pos+1;
        end else if(pos!=0) begin
            if(pos!=1086 || fcs!==~crc) die("wire length or CRC32");
            if(tag[14:0]*2+tag[15]!=expected_half) die("missing or reordered UDP half");
            if(expected_half==0) begin
                if(previous_id>=0 && ((fid-previous_id)&65535)!=2) die("missing UDP frame");
                previous_id=fid;
            end else if(fid!=previous_id) die("mixed UDP frame IDs");
            packets=packets+1;
            if(expected_half==959) begin net_frames=net_frames+1;expected_half=0;end
            else expected_half=expected_half+1;
            pos=0;
        end
    end
    integer cycles,level_at_l,level_at_r;
    integer blocked=0,ui_clocks=0,write_beats=0,read_beats=0;
    reg armed=0;
    always @(posedge dut.core.clk_ddr_ui) if(armed) begin
        ui_clocks=ui_clocks+1;
        if(dut.ui_wready) write_beats=write_beats+1;
        if(dut.ui_rvalid) read_beats=read_beats+1;
    end
    task block_service;
        begin
            force dut.phy_model.ui_awready=0;force dut.phy_model.ui_arready=0;
            force dut.phy_model.ui_wready=0;force dut.phy_model.ui_rvalid=0;
            for(cycles=0;cycles<stall;cycles=cycles+1) begin
                @(posedge dut.core.clk_ddr_ui);
                if({dut.ui_awready,dut.ui_arready,dut.ui_wready,dut.ui_rvalid}!==0) die("blackout handshake");
                blocked=blocked+1;
            end
            @(negedge dut.core.clk_ddr_ui);
            release dut.phy_model.ui_awready;release dut.phy_model.ui_arready;
            release dut.phy_model.ui_wready;release dut.phy_model.ui_rvalid;
        end
    endtask
    initial begin
        wait(armed);
        if(stall>0) begin
            block_service;
            if(period>0) forever begin
                repeat(period-stall) @(negedge dut.core.clk_ddr_ui);
                block_service;
            end
        end
    end
    initial begin
        if(!$value$plusargs("STALL=%d",stall)) stall=0;
        if(!$value$plusargs("PERIOD=%d",period)) period=0;
        if(stall<0 || stall>100000) die("stall must be 0..100000 UI clocks");
        if(period<0 || (period>0 && period<=stall)) die("period must exceed stall duration");
        #120;reset_n=1; wait(dut.core.rst_ctrl_n);
        @(negedge refclk);options=4'b0101; repeat(65) @(negedge refclk);options=15;
        wait(dut.core.u_ddr3_frame_hub.have_read);
        @(posedge dut.core.scan_frame_sof); @(negedge dut.core.clk_vout); checking=1;
        wait(dut.core.scan_in_pano && dut.core.scan_pano_y==220 && dut.core.scan_pano_x==64);
        @(negedge dut.core.clk_ddr_ui);
        blackout_start=$time;
        level_at_l=dut.core.u_ddr3_frame_hub.level_l;level_at_r=dut.core.u_ddr3_frame_hub.level_r;
        armed=1;
        repeat(3) @(posedge dut.core.scan_frame_sof);
        $display("STRESS stall=%0d fifo_start=%0d,%0d fifo_max=%0d,%0d overflow=%0d,%0d rejected=%0d accepted=%0d cache_miss=%0d,%0d stamp_errors=%0d HDMI_pixels=%0d UDP_packets=%0d UDP_frames=%0d native_write=%0d native_read=%0d",
            stall,level_at_l,level_at_r,max_fifo_l,max_fifo_r,over_l,over_r,rejected,accepted,miss_l,miss_r,torn,pan_pixels,packets,net_frames,write_ops,read_ops);
        $display("SERVICE first_overflow_after_ui=%0d first_miss_after_ui=%0d hdmi_configured=%b",first_over,first_miss,dut.hdmi_configured);
        $display("NATIVE period=%0d measured_ui=%0d blocked_ui=%0d write_beats32B=%0d read_beats32B=%0d",period,ui_clocks,blocked,write_beats,read_beats);
        if(hd_frames!=3 || pan_pixels!=3*491520 || !ls || !rs || !dut.core.cam_sync_ok ||
           net_frames<1 || packets!=net_frames*960 || expected_half!=0 || accepted<1 ||
           !dut.hdmi_configured || !dut.core.en_dp_seam_vout || !dut.core.en_eth_tx_vout || write_ops==0 || read_ops==0)
            die("coverage or frame delivery");
        if(miss_l || miss_r || torn || rejected || over_l || over_r) die("frame integrity or DDR service deadline");
        $display("tb_production_stress PASS");$finish;
    end
    initial begin #180000000;die("production watchdog");end
endmodule
