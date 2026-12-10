`timescale 1ns/1ps
module tb_production_stress #(parameter FULL_RATE_WINDOW=0);
`ifdef FAST_SIM
    localparam CW=160, CH=32, PW=256, HEIGHT=128, TOP=48, SKIP_F=0, SCCB_FREQ=800000, HDMI_FREQ=400000;
    localparam CAM_LINE=400, CAM_FRAME=40000;
    localparam COL_L=16, COL_R=CW-16, HX_L=16, HX_R=PW-16;
    localparam HALF_W=PW/2, PAYLOAD_END=58+PW, PKT_BYTES=PAYLOAD_END+4, HALVES_PER_FRAME=2*CH;
    localparam RATE_TICKS=100000;
`else
    localparam CW=640, CH=480, PW=1024, HEIGHT=600, TOP=48, SKIP_F=1, SCCB_FREQ=1600000, HDMI_FREQ=1600000;
    localparam CAM_LINE=1600, CAM_FRAME=800000;
    localparam COL_L=64, COL_R=576, HX_L=64, HX_R=960;
    localparam HALF_W=512, PAYLOAD_END=1082, PKT_BYTES=1086, HALVES_PER_FRAME=960;
    localparam RATE_TICKS=FULL_RATE_WINDOW ? 50000000 : 2500000;
`endif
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
    wire [7:0] lamps;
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
    mes50hp_board_top #(.CAM_W(CW),.CAM_H(CH),.PANO_W(PW),.PANO_H(CH),.SKIP_FRAMES(SKIP_F),.ONE_SEC_CYC(1000)) dut(
        .clk_50m(refclk),.sys_rst_n(reset_n),.uart_rx(1'b1),.key_n(3'b111),.option_key_n(options),
        .cam_l_rst_n(lrst),.cam_r_rst_n(rrst),.cam_l_pclk(pclk),.cam_r_pclk(rpclk),
        .cam_l_vsync(lv),.cam_r_vsync(rv),.cam_l_href(lh),.cam_r_href(rh),.cam_l_data(ld),.cam_r_data(rd),
        .cam_l_scl(lscl),.cam_r_scl(rscl),.cam_l_sda(lsda),.cam_r_sda(rsda),
        .hdmi_pclk(hc),.hdmi_vsync(vs),.hdmi_de(de),.hdmi_rgb(rgb),
        .uart_tx(),.led(lamps),
        .hdmi_rst_n(),.hdmi_hsync(),.hdmi_i2c_scl(hd_scl),.hdmi_i2c_sda(hd_sda),
        .mem_rst_n(),.mem_ck(),.mem_ck_n(),.mem_cke(),.mem_cs_n(),.mem_ras_n(),.mem_cas_n(),
        .mem_we_n(),.mem_odt(),.mem_a(),.mem_ba(),.mem_dm(),.mem_dqs(),.mem_dqs_n(),.mem_dq());
    assign {txc,ctl,txd}={dut.core.eth_txc,dut.core.eth_tx_ctl,dut.core.eth_txd};
    defparam dut.core.u_sccb_dual.CLK_FREQ=SCCB_FREQ,dut.hdmi_init.CLK_FREQ=HDMI_FREQ,
        dut.core.u_ddr3_frame_hub.ONE_SEC_CYC=RATE_TICKS,
        dut.core.u_cam_sync_mon.ONE_SEC_CYC=RATE_TICKS;
`ifdef FAST_SIM
    defparam dut.core.u_vout_timing_gen.H_ACT=PW,dut.core.u_vout_timing_gen.H_SYNC=8,
        dut.core.u_vout_timing_gen.H_BP=16,dut.core.u_vout_timing_gen.H_FP=24,
        dut.core.u_vout_timing_gen.V_ACT=HEIGHT,dut.core.u_vout_timing_gen.V_SYNC=2,
        dut.core.u_vout_timing_gen.V_BP=3,dut.core.u_vout_timing_gen.V_FP=2,
        dut.core.u_osd_overlay.BOTTOM_Y=TOP+CH,
        dut.core.u_eth_udp_tx.HALF_W=HALF_W,dut.core.u_eth_udp_tx.HEIGHT=CH,dut.core.u_eth_udp_tx.RESET_TICKS=8;
`endif
    check_frame_rates #(RATE_TICKS) rates(dut.core.clk_ddr_ui,dut.core.rst_ddr_n,
        dut.core.u_ddr3_frame_hub.wr_bank,dut.core.u_ddr3_frame_hub.rd_bank,
        dut.core.u_ddr3_frame_hub.sequence_id,dut.core.u_ddr3_frame_hub.latest_bank,
        dut.core.u_ddr3_frame_hub.have_latest,dut.core.u_ddr3_frame_hub.switch_page,
        refclk,dut.core.rst_ctrl_n,dut.core.pair_commit,dut.core.disp_new_frame,
        dut.core.pair_fps_val,dut.core.out_fps_val);
    model_ov5640 #(CW,CH,0,CAM_LINE,CAM_FRAME,-1) left(pclk,lrst,lscl,lsda,ls,lv,lh,ld);
    model_ov5640 #(CW,CH,1,CAM_LINE,CAM_FRAME,-1) right(rpclk,rrst,rscl,rsda,rs,rv,rh,rd);
    // Acquisition starts at SCCB completion. Its second full window closes
    // later than the DDR window, which starts at control reset release.
    integer pin_frames_l=0,pin_frames_r=0,first_l=0,first_r=0;
    reg capture_window_closed=0;
    always @(posedge lv) if(dut.core.cam_init_done) pin_frames_l=pin_frames_l+1;
    always @(posedge rv) if(dut.core.cam_init_done) pin_frames_r=pin_frames_r+1;
    initial if(FULL_RATE_WINDOW) begin
        wait(dut.core.cam_init_done);
        repeat(RATE_TICKS) @(posedge refclk);
        @(negedge refclk); first_l=pin_frames_l; first_r=pin_frames_r;
        repeat(RATE_TICKS) @(posedge refclk);
        @(negedge refclk); capture_window_closed=1;
    end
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

    reg [15:0] hdmi_pixels [0:PW*CH-1];
    // Two non-overlap columns map exactly to camera COL_L and COL_R under
    // the power-up homographies. Timestamp the *second byte on the DVP pin*.
    time acquired[0:64*CH-1];
    reg [15:0] captured_rgb[0:64*CH-1];
    wire [1:0] byte_clock={rpclk,pclk},line_valid={rh,lh},frame_sync={rv,lv};
    wire [15:0] pin_data={rd,ld};
    genvar eye;
    generate for(eye=0;eye<2;eye=eye+1) begin : probe
        localparam COL=eye==0 ? COL_L : COL_R;
        integer byte_index=0,line_index=0,sample_index;
        reg was_href=0;
        reg [7:0] high_byte;
        wire [7:0] data=pin_data[8*eye+:8];
        always @(posedge byte_clock[eye]) begin
            if(frame_sync[eye]) begin byte_index=0; line_index=0; end
            else if(line_valid[eye]) begin
                if(byte_index==2*COL) high_byte=data;
                if(byte_index==2*COL+1 && line_index<CH) begin
                    sample_index=(32*eye+high_byte[7:3])*CH+line_index;
                    acquired[sample_index]=$time;
                    captured_rgb[sample_index]={high_byte,data};
                end
                byte_index=byte_index+1;
            end else if(was_href) begin byte_index=0; line_index=line_index+1; end
            was_href=line_valid[eye];
        end
    end endgenerate
    integer timed_l=0,timed_r=0,age_index,unmatched=0;
    time age,min_l=0,max_l=0,min_r=0,max_r=0,prev_start=0,hdmi_period=0;
    integer hx=0,hy=0,hd_frames=0,pan_pixels=0,stamp=-1,torn=0;
    integer previous_stamp=-1,previous_out=0,same_stamp=0,changed_stamp=0;
    reg prev_de=0,prev_vs=0,raster_started=0;
    always @(posedge hc) if(checking) begin
        if(vs && !prev_vs) begin
            if(raster_started && (hy!=HEIGHT || hx!=0)) die("physical HDMI raster height");
            if(prev_start!=0) hdmi_period=$time-prev_start;
            prev_start=$time;
            raster_started=1; hd_frames=hd_frames+1; hx=0;hy=0;stamp=-1;
        end
        if(de && raster_started) begin
            if(^rgb===1'bx || hx>=PW || hy>=HEIGHT) die("unknown pixel or invalid HDMI raster");
            if(hy>=TOP && hy<TOP+CH) begin
                if(hx==HX_L && hy==TOP+16) begin
                    if(previous_stamp>=0) begin
                        if(rgb[23:19]==previous_stamp) same_stamp=same_stamp+1;
                        else changed_stamp=changed_stamp+1;
                        if(rates.ctrl_out-previous_out!=(rgb[23:19]!=previous_stamp))
                            die("new-frame telemetry differs from physical HDMI frame stamp");
                    end
                    previous_stamp=rgb[23:19]; previous_out=rates.ctrl_out;
                end
                hdmi_pixels[(hy-TOP)*PW+hx]={rgb[23:19],rgb[15:10],rgb[7:3]};
                pan_pixels=pan_pixels+1;
                if(hy<TOP+CH-1 && (hx==HX_L || hx==HX_R)) begin
                    age_index=((hx==HX_R ? 32 : 0)+rgb[23:19])*CH+hy-TOP;
                    if((^acquired[age_index])===1'bx || captured_rgb[age_index]!==hdmi_pixels[(hy-TOP)*PW+hx]) begin
                        if(unmatched==0) $display("DVP_HDMI unmatched xy=%0d,%0d stamp=%0d capture=%h output=%h",hx,hy,rgb[23:19],captured_rgb[age_index],hdmi_pixels[(hy-TOP)*PW+hx]);
                        unmatched=unmatched+1;
                    end else if(hx==HX_L) begin
                        age=$time-acquired[age_index];
                        if(timed_l==0 || age<min_l) min_l=age;
                        if(age>max_l) max_l=age;
                        timed_l=timed_l+1;
                    end else begin
                        age=$time-acquired[age_index];
                        if(timed_r==0 || age<min_r) min_r=age;
                        if(age>max_r) max_r=age;
                        timed_r=timed_r+1;
                    end
                end
                // The sensor stamps both eyes in red. Use interior rows/columns
                // to exclude the warp's intentionally invalid image borders.
                if(hy>=TOP+8 && hy<TOP+CH-8 && hx>=16 && hx<PW-16) begin
                    if(stamp<0) stamp=rgb[23:19];
                    if(stamp==0 || rgb[23:19]!=stamp) torn=torn+1;
                end
            end
            hx=hx+1;
        end
        if(prev_de && !de && raster_started) begin
            if(hx!=PW) die("physical HDMI raster width");
            hx=0; hy=hy+1;
        end
        prev_de=de;prev_vs=vs;
    end

    // Decode actual RGMII pins; the Ethernet payload is checked against
    // independently sampled HDMI pixels in the corresponding source line.
    reg [31:0] crc_lut [0:255];
    integer ci,cb;
    reg [31:0] cval;
    initial begin
        for(ci=0;ci<256;ci=ci+1) begin
            cval=ci;
            for(cb=0;cb<8;cb=cb+1) cval=cval[0] ? (cval>>1)^32'hedb88320 : cval>>1;
            crc_lut[ci]=cval;
        end
    end
    reg [3:0] lo;
    reg low_ctl;
    reg [7:0] octet;
    reg [15:0] fid,tag,size,pixel;
    reg [31:0] crc,fcs;
    integer pos=0,packets=0,net_frames=0,expected_half=0,previous_id=-1,idx;
    reg capture_wire=0;
    wire sample_txc;
    assign #1 sample_txc=txc;
    always @(posedge sample_txc) if(checking && raster_started) begin lo=txd;low_ctl=ctl;end
    always @(negedge sample_txc) begin
        if(!checking || !raster_started) capture_wire=0;
        else if(!ctl) capture_wire=1;
        if(capture_wire && ctl) begin
            if(!low_ctl || ^{txd,lo}===1'bx) die("invalid RGMII nibble");
            octet={txd,lo};
            if(pos==0) begin crc=32'hffffffff; fcs=0;end
            if(pos>=8 && pos<PAYLOAD_END)
                crc=(crc>>8)^crc_lut[crc[7:0]^octet];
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
            if(pos>=58 && pos<PAYLOAD_END) begin
                if(tag[14:0]>=CH || size!=HALF_W) die("UDP half-line address/size");
                if(pos[0]==0) pixel[15:8]=octet;
                else begin
                    pixel[7:0]=octet;
                    idx=tag[14:0]*PW+tag[15]*HALF_W+((pos-58)>>1);
                    if(pixel!==hdmi_pixels[idx]) die("wire RGB565 differs from HDMI");
                end
            end
            if(pos>=PAYLOAD_END && pos<PKT_BYTES) fcs[(pos-PAYLOAD_END)*8+:8]=octet;
            pos=pos+1;
        end else if(pos!=0) begin
            if(pos!=PKT_BYTES || fcs!==~crc) die("wire length or CRC32");
            if(tag[14:0]*2+tag[15]!=expected_half) die("missing or reordered UDP half");
            if(expected_half==0) begin
                if(previous_id>=0 && ((fid-previous_id)&65535)!=2) die("missing UDP frame");
                previous_id=fid;
            end else if(fid!=previous_id) die("mixed UDP frame IDs");
            packets=packets+1;
            if(expected_half==HALVES_PER_FRAME-1) begin net_frames=net_frames+1;expected_half=0;end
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
        wait(dut.core.scan_in_pano && dut.core.scan_pano_y==(CH==480 ? 220 : CH/2) && dut.core.scan_pano_x==HX_L);
        @(negedge dut.core.clk_ddr_ui);
        blackout_start=$time;
        level_at_l=dut.core.u_ddr3_frame_hub.level_l;level_at_r=dut.core.u_ddr3_frame_hub.level_r;
        armed=1;
        repeat(3) @(posedge dut.core.scan_frame_sof);
        $display("STRESS stall=%0d fifo_start=%0d,%0d fifo_max=%0d,%0d overflow=%0d,%0d rejected=%0d accepted=%0d cache_miss=%0d,%0d stamp_errors=%0d HDMI_pixels=%0d UDP_packets=%0d UDP_frames=%0d native_write=%0d native_read=%0d",
            stall,level_at_l,level_at_r,max_fifo_l,max_fifo_r,over_l,over_r,rejected,accepted,miss_l,miss_r,torn,pan_pixels,packets,net_frames,write_ops,read_ops);
        $display("SERVICE first_overflow_after_ui=%0d first_miss_after_ui=%0d hdmi_configured=%b",first_over,first_miss,dut.hdmi_configured);
        $display("NATIVE period=%0d measured_ui=%0d blocked_ui=%0d write_beats32B=%0d read_beats32B=%0d",period,ui_clocks,blocked,write_beats,read_beats);
        $display("DVP_HDMI samples_l=%0d samples_r=%0d min_l_ns=%0d max_l_ns=%0d min_r_ns=%0d max_r_ns=%0d hdmi_period_ns=%0d",
            timed_l,timed_r,min_l,max_l,min_r,max_r,hdmi_period);
        if(hd_frames!=3 || pan_pixels!=3*PW*CH || !ls || !rs || !dut.core.cam_sync_ok ||
           net_frames<1 || packets!=net_frames*HALVES_PER_FRAME || expected_half!=0 || accepted<1 ||
           !dut.hdmi_configured || !dut.core.en_dp_seam_vout || !dut.core.en_eth_tx_vout || write_ops==0 || read_ops==0)
            die("coverage or frame delivery");
        if(!FULL_RATE_WINDOW) rates.check_totals;
        if(stall==10811 && period==0 && (rejected==0 || same_stamp==0 || rates.repeats==0))
            die("10811 must repeat a physical HDMI frame after rejection");
        $display("HDMI_RATE_CHECK stall=%0d rejected=%0d same_stamp=%0d changed_stamp=%0d extra_new=0",stall,rejected,same_stamp,changed_stamp);
        if(miss_l || miss_r || torn || rejected || over_l || over_r) die("frame integrity or DDR service deadline");
        if(unmatched || timed_l!=3*(CH-1) || timed_r!=3*(CH-1) || hdmi_period==0) die("DVP to HDMI latency coverage");
        if(min_l==0 || min_r==0 || max_l>100000000 || max_r>100000000) die("DVP to HDMI exceeded 100 ms");
        if(FULL_RATE_WINDOW) begin
            wait(rates.windows==2); @(negedge refclk);
            $display("DDR_WINDOW cap_at_ddr_close=%0d cap_ticks=%0d pair=%0d out=%0d",
                dut.core.cam_fps_val,dut.core.u_cam_sync_mon.cycles,dut.core.pair_fps_val,dut.core.out_fps_val);
            wait(capture_window_closed);
            rates.check_totals;
            $display("CAP_WINDOW pin_left=%0d pin_right=%0d cap=%0d LED=%02h changed=%0d torn=%0d unmatched=%0d",
                pin_frames_l-first_l,pin_frames_r-first_r,dut.core.cam_fps_val,lamps,changed_stamp,torn,unmatched);
            if(pin_frames_l-first_l!=60 || pin_frames_r-first_r!=60) die("physical VSYNC count in capture window");
            if(dut.core.cam_fps_val!=60 || dut.core.pair_fps_val!=60 || dut.core.out_fps_val!=60 ||
               lamps[1]!==1'b1 || lamps[0]!==((rates.ctrl_out/30)%2) || torn || rejected ||
               over_l || over_r || miss_l || miss_r || unmatched || changed_stamp<100)
                die("steady one-second production throughput");
            $display("ONE_SECOND ctrl_ticks=%0d cap=%0d pair=%0d out=%0d HDMI_stamp_changes=%0d repeated=%0d UDP_frames=%0d LED=%02h",
                RATE_TICKS,dut.core.cam_fps_val,dut.core.pair_fps_val,dut.core.out_fps_val,
                changed_stamp,same_stamp,net_frames,lamps);
        end
        $display("tb_production_stress PASS");$finish;
    end
    initial begin
        if(FULL_RATE_WINDOW) #2100000000; else #180000000;
        die("production watchdog");
    end
endmodule
