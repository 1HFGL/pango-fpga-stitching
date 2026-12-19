`timescale 1ns/1ps
`include "stitch_params.vh"
module tb_full_system;
`ifdef FAST_SIM
    localparam CW=272,CH=16,PW=416,HEIGHT=96,TOP=48,A=PW-CW,B=CW-1,SKIP_F=0,SCCB_FREQ=800000,HDMI_FREQ=400000,RATE_WIN=100000,TEST_FRAMES=4;
`else
    localparam CW=272,CH=40,PW=416,HEIGHT=120,TOP=48,A=PW-CW,B=CW-1,SKIP_F=2,SCCB_FREQ=1600000,HDMI_FREQ=1600000,RATE_WIN=180000,TEST_FRAMES=12;
`endif
    reg clk=0,rst=0,pclk=0,uart=1;
    wire rpclk;
    always #10 clk=~clk;
    always #10.417 pclk=~pclk;
    assign #1.25 rpclk=pclk;
    reg [2:0] keys=7;
    reg [3:0] option_keys=15;
    wire [7:0] led,segments;
    wire [5:0] sel;
    wire tx,cam_reset,cam_r_reset,hd_reset,pwdn,lxc,rxc,lv,rv,lh,rh,lscl,rscl,pixel_clk,vs,hs,de;
    wire [7:0] ld,rd;
    tri1 lsda,rsda;
    wire [23:0] rgb;
    wire er,ec,ectl;
    wire [3:0] edata;
    wire left_stream,right_stream;
    wire mem_rst_n,mem_ck,mem_ck_n,mem_cke,mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n,mem_odt;
    wire [14:0] mem_a;
    wire [2:0] mem_ba;
    wire [3:0] mem_dqs,mem_dqs_n,mem_dm;
    wire [31:0] mem_dq;
    tri1 hd_sda;
    wire hd_scl;
    mes50hp_board_top #(.CAM_W(CW),.CAM_H(CH),.PANO_W(PW),.PANO_H(CH),.SKIP_FRAMES(SKIP_F),.ONE_SEC_CYC(1000),.VOUT_SEC_CYC(1000))
        dut(.clk_50m(clk),.sys_rst_n(rst),.uart_rx(uart),.uart_tx(tx),
            .key_n(keys),.option_key_n(option_keys),.led(led),.hdmi_rst_n(hd_reset),
            .cam_l_rst_n(cam_reset),.cam_r_rst_n(cam_r_reset),
            .cam_l_pclk(pclk),.cam_l_vsync(lv),.cam_l_href(lh),.cam_l_data(ld),.cam_l_scl(lscl),.cam_l_sda(lsda),
            .cam_r_pclk(rpclk),.cam_r_vsync(rv),.cam_r_href(rh),.cam_r_data(rd),.cam_r_scl(rscl),.cam_r_sda(rsda),
            .hdmi_pclk(pixel_clk),.hdmi_vsync(vs),.hdmi_hsync(hs),.hdmi_de(de),.hdmi_rgb(rgb),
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
            .hdmi_i2c_scl(hd_scl),.hdmi_i2c_sda(hd_sda));
    assign rxc=dut.core.cam_r_xclk;
    assign lxc=dut.core.cam_l_xclk;
    assign pwdn=dut.core.cam_pwdn;
    assign {sel,segments}={dut.core.seg_sel,dut.core.seg_data};
    assign {er,ec,ectl,edata}={dut.core.eth_rst_n,dut.core.eth_txc,dut.core.eth_tx_ctl,dut.core.eth_txd};
    defparam dut.hdmi_init.CLK_FREQ=HDMI_FREQ;
    defparam dut.core.u_vout_timing_gen.H_ACT=PW,dut.core.u_vout_timing_gen.H_SYNC=8,
        dut.core.u_vout_timing_gen.H_BP=16,dut.core.u_vout_timing_gen.H_FP=24,
        dut.core.u_vout_timing_gen.V_ACT=HEIGHT,dut.core.u_vout_timing_gen.V_SYNC=2,
        dut.core.u_vout_timing_gen.V_BP=3,dut.core.u_vout_timing_gen.V_FP=2,
        dut.core.u_sccb_dual.CLK_FREQ=SCCB_FREQ,dut.core.u_calib_param_reg.CLK_FREQ=1152000,
        dut.core.u_osd_overlay.BOTTOM_Y=TOP+CH,dut.core.u_ddr3_frame_hub.ONE_SEC_CYC=RATE_WIN,
        dut.core.u_cam_sync_mon.ONE_SEC_CYC=RATE_WIN,
        dut.core.u_eth_udp_tx.HALF_W=PW/2,dut.core.u_eth_udp_tx.HEIGHT=CH,dut.core.u_eth_udp_tx.RESET_TICKS=8;
    model_ov5640 #(CW,CH,0) cam_l(pclk,cam_reset,lscl,lsda,left_stream,lv,lh,ld);
    model_ov5640 #(CW,CH,1) cam_r(rpclk,cam_r_reset,rscl,rsda,right_stream,rv,rh,rd);

    wire burst_sweep_done,bcd_sweep_done,sccb_timing_done;
    check_board_controls board_controls(clk,rst,bcd_sweep_done,sccb_timing_done);
    check_native_bridge burst_sweep(clk,rst,burst_sweep_done);
    check_frame_rates #(RATE_WIN) rates(dut.core.clk_ddr_ui,dut.core.rst_ddr_n,
        dut.core.u_ddr3_frame_hub.wr_bank,dut.core.u_ddr3_frame_hub.rd_bank,
        dut.core.u_ddr3_frame_hub.sequence_id,dut.core.u_ddr3_frame_hub.latest_bank,
        dut.core.u_ddr3_frame_hub.have_latest,dut.core.u_ddr3_frame_hub.switch_page,
        clk,dut.core.rst_ctrl_n,dut.core.pair_commit,dut.core.disp_new_frame,
        dut.core.pair_fps_val,dut.core.out_fps_val);
    wire hmi_done;
    check_run_leds hmi(clk,rst,hmi_done);
    wire [7:0] diagnostic_word={dut.hdmi_configured,dut.core.param_updated_led,
        dut.core.cam_drop_err_r,dut.core.cam_drop_err_l,dut.core.cam_sync_ok,
        dut.core.cam_init_done,dut.core.ddr_init_done,dut.core.pll_locked};
    integer clears=0,diagnostic_samples=0;
    always @(posedge clk) if(dut.core.clr_err_pulse_ctrl) clears=clears+1;
    always @(negedge clk) if(dut.core.rst_ctrl_n && (!dut.core.cam_init_done || !dut.hdmi_configured)) begin
        if(led!==diagnostic_word) die("power-up diagnostic LEDs");
        diagnostic_samples=diagnostic_samples+1;
    end

    task die;
        input [8*76-1:0] reason;
        begin $display("tb_full_system FAIL %0s time=%0t",reason,$time); $finish; end
    endtask
    // Full-size raster runs concurrently with the accelerated integrated frame.
    wire ds,dv,dh,dd,dp;
    wire [11:0] dx,dy;
    wire [10:0] dpx;
    wire [9:0] dpy;
    integer raster_clocks=0,active_count=0,pano_count=0,txi,tyi;
`ifdef FAST_SIM
    reg rclk=0;
    reg raster_done=0;
    always begin
        wait(!raster_done);
        #1 rclk=~rclk;
    end
    wire raster_clk=rclk;
`else
    wire raster_clk=dut.core.clk_vout;
`endif
    vout_timing_gen full_raster(raster_clk,dut.core.rst_vout_n,ds,dv,dh,dd,dx,dy,dp,dpx,dpy);
    reg visible,in_pano;
    initial begin
        @(posedge dut.core.rst_vout_n); @(negedge raster_clk);
        for(tyi=0;tyi<624;tyi=tyi+1) for(txi=0;txi<1312;txi=txi+1) begin
            visible=txi>=248 && txi<1272 && tyi>=21 && tyi<621;
            in_pano=visible && tyi>=69 && tyi<549;
            if(ds!==(txi==0 && tyi==0) || dv!==(tyi<7) || dh!==(txi<104) ||
               dd!==visible || dp!==in_pano) die("default raster sync/blank/DE");
            if(dx!==(visible ? txi-248 : 0) || dy!==(visible ? tyi-21 : 0) ||
               dpx!==(in_pano ? txi-248 : 0) || dpy!==(in_pano ? tyi-69 : 0))
                die("default raster coordinates");
            raster_clocks=raster_clocks+1;
            if(visible) active_count=active_count+1;
            if(in_pano) pano_count=pano_count+1;
            @(negedge raster_clk);
        end
        if(!ds) die("default raster next SOF");
`ifdef FAST_SIM
        raster_done=1;
`endif
    end

    // Decode the board I2C pins and check the entire MS7210 table on the wire.
    wire hd_ready=dut.hdmi_configured;
    reg hd_ack=0;
    assign hd_sda=hd_ack ? 1'b0 : 1'bz;
    reg [31:0] hd_crc=32'hffffffff;
    reg [7:0] hd_byte;
    integer hd_words=0,hi,hj,hk;
    initial forever begin
        @(negedge hd_sda);
        if(hd_scl && rst) begin
            if(hd_reset!==1'b1) die("MS7210 transaction during hardware reset");
            for(hi=0;hi<4;hi=hi+1) begin
                for(hj=7;hj>=0;hj=hj-1) begin @(posedge hd_scl); hd_byte[hj]=hd_sda; end
                if(hi==0 && hd_byte!==8'hb2) die("MS7210 address");
                hd_crc=hd_crc^{24'b0,hd_byte};
                for(hk=0;hk<8;hk=hk+1) hd_crc=hd_crc[0] ? (hd_crc>>1)^32'hedb88320 : hd_crc>>1;
                @(negedge hd_scl); hd_ack=1; @(negedge hd_scl); hd_ack=0;
            end
            hd_words=hd_words+1;
        end
    end
    task key_press;
        input integer which;
        begin
            @(negedge clk); keys[which]=0; repeat(30) @(negedge clk); keys[which]=1;
            repeat(30) @(negedge clk);
        end
    endtask
    task option_press;
        input [3:0] mask,expected;
        begin
            @(negedge clk); option_keys=~mask;
            repeat(65) @(negedge clk);
            if(dut.sw!=={mask[3:2],expected[1:0]}) die("held option button level or latched settings");
            option_keys=15; repeat(40) @(negedge clk);
            if(dut.sw!=={2'b00,expected[1:0]} || dut.core.en_osd_vout!==expected[2] ||
               dut.core.en_eth_tx_vout!==expected[3])
                die("debounced option release or KEY6/KEY7 short toggle");
        end
    endtask
    `include "sim/board_uart_tasks.vh"
    integer sccb_edges=0,network_bursts=0,b64=0,bshort=0,hdmi_checks=0,pair_swaps=0;
    reg ctl_d=0;
    always @(posedge ec) begin
        #1;
        if(ectl && !ctl_d) network_bursts=network_bursts+1;
        ctl_d=ectl;
    end
    always @(posedge lscl) if(cam_reset) begin
        #1; if(lscl!==rscl) die("SCCB clocks out of step"); sccb_edges=sccb_edges+1;
    end
    reg [1:0] last_bank=0;
    reg [2:0] osd_control=0;
    reg [23:0] saved_left,saved_right,saved_pano;
    reg [1:0] saved_view,expected_view=0;
    realtime hdmi_launch;
    always @(posedge dut.core.clk_vout) hdmi_launch=$realtime;
    always @(posedge pixel_clk) if(dut.core.rst_vout_n && hdmi_checks>1) begin
        if(dut.core.clk_vout!==1'b0 || $realtime-hdmi_launch<10.161 ||
           $realtime-hdmi_launch>10.164) die("MS7210 rising sample outside pixel center");
    end
    always @(posedge dut.core.clk_vout) if(dut.core.scan_vsync) expected_view<=dut.core.view_mode_vout;
    always @(negedge dut.core.clk_vout) if(dut.core.rst_vout_n) begin
        if(^{vs,hs,de,rgb,led,segments,sel,er,ectl,edata,tx,pwdn,lxc,rxc,hd_reset,cam_reset,cam_r_reset}===1'bx)
            die("unknown on a driven top-level output");
        if(cam_reset!==cam_r_reset) die("camera header resets disagree");
        if(hdmi_checks>1 && {vs,hs,de}!==osd_control) die("HDMI HS/VS/DE polarity or latency");
        if(hdmi_checks>1 && de && saved_view==1 && rgb!==saved_left) die("HDMI left mux");
        if(hdmi_checks>1 && de && saved_view==2 && rgb!==saved_right) die("HDMI right mux");
        if(hdmi_checks>1 && de && saved_view==0 && rgb!==saved_pano) die("HDMI panorama mux");
        osd_control={dut.core.osd_vsync,!dut.core.osd_hsync,dut.core.osd_de};
        saved_view=expected_view; saved_left=dut.core.osd_l_rgb;
        saved_right=dut.core.osd_r_rgb; saved_pano=dut.core.osd_rgb;
        hdmi_checks=hdmi_checks+1;
    end
    always @(negedge dut.core.clk_ddr_ui) if(dut.core.rst_ddr_n) begin
        if(dut.core.u_ddr3_frame_hub.awvalid && dut.core.u_ddr3_frame_hub.awready) begin
            if(dut.core.u_ddr3_frame_hub.awlen==63) b64=b64+1;
            if(dut.core.u_ddr3_frame_hub.awlen==3) bshort=bshort+1;
            if(dut.core.u_ddr3_frame_hub.have_read &&
               dut.core.u_ddr3_frame_hub.awaddr[24:22]%3==dut.core.u_ddr3_frame_hub.rd_bank)
                die("AXI write into displayed bank");
        end
        if(last_bank!=dut.core.u_ddr3_frame_hub.rd_bank) begin
            if(!dut.core.scan_vsync) die("bank switch outside SOF blanking");
            pair_swaps=pair_swaps+1; last_bank=dut.core.u_ddr3_frame_hub.rd_bank;
        end
    end
    reg diag_ack=0,diag_seen=0,diag_blank;
    reg [32:0] ctrl_sample,published_diag=0,display_diag=0;
    wire [32:0] shown_diag={dut.core.u_osd_overlay.fps,dut.core.u_osd_overlay.pair_fps,
        dut.core.u_osd_overlay.cap_fps,dut.core.u_osd_overlay.lines,dut.core.u_osd_overlay.healthy};
    integer diag_captures=0;
    always @(posedge dut.core.clk_ctrl) if(dut.core.rst_ctrl_n) begin
        ctrl_sample={dut.core.out_fps_val,dut.core.pair_fps_val,dut.core.cam_fps_val,dut.core.cam_sync_line_err,dut.core.cam_sync_ok};
        #0.01;
        if(dut.core.u_osd_overlay.ack!=diag_ack) begin
            published_diag=ctrl_sample; diag_ack=dut.core.u_osd_overlay.ack;
        end
        if(dut.core.u_osd_overlay.mailbox!==published_diag) die("diagnostic source snapshot/hold");
    end
    always @(posedge dut.core.clk_vout) if(dut.core.rst_vout_n) begin
        diag_blank=dut.core.blend_vsync; #0.02;
        if(dut.core.u_osd_overlay.seen_ack!=diag_seen) begin
            if(!diag_blank) die("diagnostics adopted outside blank");
            display_diag=published_diag; diag_seen=dut.core.u_osd_overlay.seen_ack;
            diag_captures=diag_captures+1;
        end
        if(shown_diag!==display_diag) die("torn or unacknowledged OSD diagnostic word");
    end
    function [23:0] sensor_rgb;
        input [4:0] stamp; input integer x,y,eye;
        reg [5:0] g; reg [4:0] b;
        begin
            g=x+3*y+7*eye; b=x/8+y+11*eye;
            if(eye!=0) begin g=g>>1; b=b>>1; end
            sensor_rgb={stamp,stamp[4:2],g,g[5:4],b,b[4:2]};
        end
    endfunction
    function [23:0] interpolate;
        input [23:0] a,b; input integer weight;
        integer c;
        begin
            for(c=0;c<3;c=c+1)
                interpolate[c*8+:8]=(a[c*8+:8]*(256-weight)+b[c*8+:8]*weight+128)>>8;
        end
    endfunction
    // Reference uses integer division on the input pixel pairs, outside the
    // implementation's serial divider, smoothing registers and frame controller.
    integer ref_sum[0:5],ref_gain[0:5];
    integer k,delta,target,step,inliers=0;
    function integer raw_luma;
        input [23:0] rgb;
        begin raw_luma=(rgb[23:16]+2*rgb[15:8]+rgb[7:0])/4; end
    endfunction
    reg ref_vs=0;
    wire [47:0] source_pair={dut.core.warp_r_rgb,dut.core.warp_l_rgb};
    reg usable;
    initial for(k=0;k<6;k=k+1) begin ref_sum[k]=0; ref_gain[k]=512; end
    always @(negedge dut.core.clk_vout) if(dut.core.rst_vout_n) begin
        if(dut.core.warp_vsync && !ref_vs) begin
            for(k=0;k<6;k=k+1) if(inliers>=32) begin
                target=256*(ref_sum[k%3]+ref_sum[k%3+3])/ref_sum[k];
                if(target<128) target=128;
                if(target>2048) target=2048;
                delta=target-ref_gain[k];
                step=((delta>=0 ? delta : -delta)+15)/16;
                if(step>8) step=8;
                ref_gain[k]=ref_gain[k]+(delta>=0 ? step : -step);
            end
            for(k=0;k<6;k=k+1) ref_sum[k]=0;
            inliers=0;
        end else if(dut.core.warp_de && dut.core.warp_valid_l && dut.core.warp_valid_r &&
                    dut.core.warp_pano_x>=A && dut.core.warp_pano_x<=B) begin
            delta=raw_luma(source_pair[23:0])-raw_luma(source_pair[47:24]);
            usable=delta>=-96 && delta<=96;
            for(k=0;k<6;k=k+1)
                if(source_pair[8*k+:8]<10 || source_pair[8*k+:8]>245) usable=0;
            if(usable) begin
                inliers=inliers+1;
                for(k=0;k<6;k=k+1) ref_sum[k]=ref_sum[k]+source_pair[8*k+:8];
            end
        end
        ref_vs=dut.core.warp_vsync;
    end
    function [23:0] corrected;
        input [23:0] color;
        input integer first_gain;
        integer c,value;
        begin
            for(c=0;c<3;c=c+1) begin
                value=(color[c*8+:8]*ref_gain[first_gain+c]+256)/512;
                corrected[c*8+:8]=value>255 ? 255 : value;
            end
        end
    endfunction
    // Evaluate the 3x6 vegetation grid border geometry scaled to PW x CH.
    // MSB [24] is on_border; [23:0] is the border RGB color.
    function [24:0] veg_border_color;
        input integer x,y;
        integer cw,ch_v,gx0,gy0,rx,ry,cc,cr,lx,ly,cidx;
        reg [1:0] st;
        reg [23:0] rgb_v;
        begin
            cw=PW>=1024 ? 128 : PW>=384 ? 48 : PW>=192 ? 24 : 16;
            ch_v=CH>=480 ? 128 : CH>=120 ? 32 : CH>=36 ? 12 : 4;
            gx0=(PW-6*cw)/2; gy0=(CH-3*ch_v)/2;
            veg_border_color=25'd0;
            if(x>=gx0 && x<gx0+6*cw && y>=gy0 && y<gy0+3*ch_v) begin
                rx=x-gx0; ry=y-gy0;
                cc=rx/cw; cr=ry/ch_v;
                lx=rx-cc*cw; ly=ry-cr*ch_v;
                cidx=cr*6+cc;
                st=dut.core.u_osd_overlay.veg_state_r[cidx*2 +: 2];
                if(lx==0 || lx==cw-1 || ly==0 || ly==ch_v-1) begin
                    case(st)
                        2'd1: rgb_v=24'hffce38;
                        2'd2: rgb_v=24'hff3838;
                        2'd3: rgb_v=24'h9098a0;
                        default: rgb_v=24'h38ed88;
                    endcase
                    veg_border_color={1'b1,rgb_v};
                end
            end
        end
    endfunction
    function [7:0] tb_low5;
        input [7:0] a,b,c,d,e;
        reg [10:0] s;
        begin s={3'b0,a}+{2'b0,b,1'b0}+{2'b0,c,1'b0}+{2'b0,d,1'b0}+{3'b0,e}+11'd4; tb_low5=s[10:3]; end
    endfunction
    function [7:0] tb_recon;
        input [7:0] lm,orig,lo,lc,rc;
        reg signed [9:0] tot,lo_lim,hi_lim;
        reg [7:0] lo_u8,hi_u8;
        begin
            tot=$signed({2'b0,lm})+$signed({2'b0,orig})-$signed({2'b0,lo});
            lo_u8=lc<=rc ? lc : rc;
            hi_u8=lc>=rc ? lc : rc;
            lo_lim=$signed({2'b0,lo_u8});
            hi_lim=$signed({2'b0,hi_u8});
            tb_recon=tot<lo_lim ? lo_u8 : tot>hi_lim ? hi_u8 : tot[7:0];
        end
    endfunction
    function [23:0] sensor_clamped;
        input integer st,c,y,eye,lo_c,hi_c;
        integer cc;
        begin
            cc=c<lo_c ? lo_c : c>hi_c ? hi_c : c;
            sensor_clamped=sensor_rgb(st,cc-lo_c,y,eye);
        end
    endfunction
    function [23:0] two_band_rgb;
        input integer st,c,y,w,s_x;
        reg [23:0] lm2,lm1,l0,lp1,lp2,rm2,rm1,r0,rp1,rp2,low_l,low_r,bm,ho,hl;
        begin
            lm2=sensor_clamped(st,c-2,y,0,0,CW-2); lm1=sensor_clamped(st,c-1,y,0,0,CW-2);
            l0=sensor_clamped(st,c,y,0,0,CW-2); lp1=sensor_clamped(st,c+1,y,0,0,CW-2); lp2=sensor_clamped(st,c+2,y,0,0,CW-2);
            rm2=sensor_clamped(st,c-2,y,1,A,A+CW-2); rm1=sensor_clamped(st,c-1,y,1,A,A+CW-2);
            r0=sensor_clamped(st,c,y,1,A,A+CW-2); rp1=sensor_clamped(st,c+1,y,1,A,A+CW-2); rp2=sensor_clamped(st,c+2,y,1,A,A+CW-2);
            low_l={tb_low5(lm2[23:16],lm1[23:16],l0[23:16],lp1[23:16],lp2[23:16]),
                   tb_low5(lm2[15:8],lm1[15:8],l0[15:8],lp1[15:8],lp2[15:8]),
                   tb_low5(lm2[7:0],lm1[7:0],l0[7:0],lp1[7:0],lp2[7:0])};
            low_r={tb_low5(rm2[23:16],rm1[23:16],r0[23:16],rp1[23:16],rp2[23:16]),
                   tb_low5(rm2[15:8],rm1[15:8],r0[15:8],rp1[15:8],rp2[15:8]),
                   tb_low5(rm2[7:0],rm1[7:0],r0[7:0],rp1[7:0],rp2[7:0])};
            bm=interpolate(low_l,low_r,w);
            ho=(c>=s_x) ? r0 : l0;
            hl=(c>=s_x) ? low_r : low_l;
            two_band_rgb={tb_recon(bm[23:16],ho[23:16],hl[23:16],l0[23:16],r0[23:16]),
                          tb_recon(bm[15:8],ho[15:8],hl[15:8],l0[15:8],r0[15:8]),
                          tb_recon(bm[7:0],ho[7:0],hl[7:0],l0[7:0],r0[7:0])};
        end
    endfunction
    integer veg_border_pixels=0,comp_pixels=0;
    reg [23:0] before_gain;
    reg [24:0] veg_mark;
    integer frame_no,view_sel,mode,fd,col,row,py,seam,weight,stamp,last_stamp=-1;
    integer checked=0,bar_samples=0,ink_samples=0,advances=0,dp_pixels=0;
    reg [8*32-1:0] name;
    reg lvalid,rvalid,valid,prior,debug_line,got_stamp;
    reg [23:0] l,r,expected;
    event mid_frame;
    integer mode_requests=0;
    initial forever begin
        @mid_frame; key_press(1);
`ifdef FAST_SIM
        key_press(0);
`else
        if(frame_no%3==2) key_press(0);
`endif
        mode_requests=mode_requests+1;
    end
    task check_frame;
        reg dump_ppm;
        begin
            @(posedge vs); @(negedge vs);
            stamp=-1; got_stamp=0; prior=0;
`ifdef FAST_SIM
            dump_ppm=1'b1;
`else
            dump_ppm=(frame_no%3==0);
`endif
            if(dump_ppm) begin
                if(frame_no==TEST_FRAMES) name="view0_osd.ppm";
                else $sformat(name,"view%0d.ppm",view_sel);
                fd=$fopen(name,"w");
                if(!fd) die("cannot open PPM");
                $fdisplay(fd,"P3\n%0d %0d\n255",PW,HEIGHT);
            end
            for(row=0;row<HEIGHT;row=row+1) begin
                prior=0;
                for(col=0;col<PW;col=col+1) begin
                    @(posedge pixel_clk); while(!de) @(posedge pixel_clk);
                    if(row==TOP+CH/2 && col==PW/2 && frame_no<TEST_FRAMES-1) -> mid_frame;
                    if (vs || !hs) die("active pixel inside sync");
                    if(dump_ppm) $fdisplay(fd,"%0d %0d %0d",rgb[23:16],rgb[15:8],rgb[7:0]);
                    if(row<TOP || row>=TOP+CH) begin
                        if(dut.core.osd_l_rgb!==dut.core.osd_r_rgb || dut.core.osd_l_rgb!==dut.core.osd_rgb) begin
                            // The OSD tap leads HDMI by one pixel; skip the transition to blank.
                            if(col!=PW-1) die("OSD bars differ across outputs");
                        end
                        if(rgb!=24'h153148 && rgb!=24'h203948 && rgb!=24'hffffff) die("bar color");
                        if(rgb==24'hffffff) ink_samples=ink_samples+1;
                        bar_samples=bar_samples+1;
                    end else begin
                        py=row-TOP;
                        if(view_sel==1 || view_sel==2) begin
                            valid=col>=A/2 && col<A/2+CW; lvalid=valid && view_sel==1; rvalid=valid && view_sel==2;
                        end else begin
                            lvalid=col<CW-1 && py<CH-1;
                            rvalid=col>=A && col<A+CW-1 && py<CH-1;
                            valid=lvalid || rvalid;
                        end
                        seam=(A+B)/2;
                        if((mode==2 || mode==3) && dut.core.seam_ready) seam=dut.core.u_dp_seam_finder.seam[py/2];
                        debug_line=view_sel==3 && ((prior!=valid) || (lvalid && rvalid && col==seam));
                        if(valid && !debug_line && !got_stamp) begin stamp=rgb[23:19]; got_stamp=1; end
                        if(view_sel==1 || view_sel==2) begin
                            l=sensor_rgb(stamp,col-A/2,py,0); r=sensor_rgb(stamp,col-A/2,py,1);
                        end else begin l=sensor_rgb(stamp,col,py,0); r=sensor_rgb(stamp,col-A,py,1); end
                        if(mode==0) weight=col<seam ? 0 : 256;
                        else if((mode==2 || mode==3) && dut.core.seam_ready) begin
                            weight=(col-seam+16)*8;
                            if(lvalid && rvalid) dp_pixels=dp_pixels+1;
                        end else weight=(col-A)*256/(B-A);
                        if(weight<0) weight=0; if(weight>256) weight=256;
                        expected=lvalid && rvalid ? (mode==3 ? two_band_rgb(stamp,col,py,weight,seam) : interpolate(l,r,weight))
                                                  : lvalid ? l : rvalid ? r : `BG_FILL_RGB;
                        if(frame_no==TEST_FRAMES) begin
                            before_gain=expected;
                            l=corrected(l,0); r=corrected(r,3);
                            expected=lvalid && rvalid ? interpolate(l,r,weight) : lvalid ? l : rvalid ? r : `BG_FILL_RGB;
                            veg_mark=veg_border_color(col,py);
                            if(!veg_mark[24] && expected!=before_gain) comp_pixels=comp_pixels+1;
                            if(veg_mark[24]) begin expected=veg_mark[23:0]; veg_border_pixels=veg_border_pixels+1; end
                        end
                        if(debug_line) expected=(lvalid && rvalid && col==seam) ? 24'hff3030 : 24'h00ffc0;
                        if(rgb!==expected) begin
                            $display("tb_full_system FAIL HDMI pixel frame=%0d view=%0d mode=%0d xy=%0d,%0d stamp=%0d actual=%h expected=%h seam=%d",frame_no,view_sel,mode,col,row,stamp,rgb,expected,seam); $finish;
                        end
                        prior=valid; checked=checked+1;
                    end
                end
            end
            if(dump_ppm) $fclose(fd);
            if(stamp==17) die("incomplete right frame published as a stereo pair");
            if(!got_stamp) die("no camera pixels in output frame");
            if(stamp!=last_stamp) advances=advances+1;
            last_stamp=stamp;
        end
    endtask
    initial begin
        #120; rst=1; wait(dut.core.rst_ctrl_n); @(negedge clk);
        if(dut.sw!==0) die("option reset default");
        option_keys=0; repeat(3) @(negedge clk); option_keys=15;
        repeat(32) @(negedge clk);
        if(dut.sw!==0) die("short button bounce changed options");
        option_press(4'b0001,4'b0001);
        option_press(4'b0001,4'b0000);
        option_press(4'b0010,4'b0010);
        option_press(4'b0100,4'b0110);
        option_press(4'b0100,4'b0010);
        option_press(4'b1000,4'b1010);
        wait(dut.core.cam_init_done);
        if(!left_stream || !right_stream || sccb_edges<1000) die("camera register sequence incomplete");
        wait(dut.core.u_ddr3_frame_hub.have_read);
        @(posedge dut.core.scan_vsync); @(negedge clk);
        command(1,65536,1); command(255,0,0);
        @(posedge dut.core.scan_vsync); repeat(5) @(negedge clk);
        if(dut.core.h_l_01!==0) die("bad UART checksum accepted");
        command(1,65536,0); command(255,0,0);
        command(1,0,0); command(255,0,0);
        if(dut.core.h_l_01!==0) die("premature matrix commit");
        @(posedge dut.core.scan_vsync); repeat(5) @(negedge clk);
        if(dut.core.h_l_01!==28'sd65536) die("first queued UART commit missing");
        @(posedge dut.core.scan_vsync); repeat(5) @(negedge clk);
        if(dut.core.h_l_01!==0) die("UART restore failed");
        wait(hd_ready); repeat(4) @(negedge clk);
`ifdef FAST_SIM
        key_press(1);
`endif
        for(frame_no=0;frame_no<TEST_FRAMES;frame_no=frame_no+1) begin
`ifdef FAST_SIM
            view_sel=frame_no; mode=(frame_no+3)%4;
`else
            view_sel=frame_no/3; mode=(frame_no+2)%4;
`endif
            if(dut.core.view_mode_vout!=view_sel || dut.core.blend_mode_vout!=mode) die("key debounce or mode CDC");
            if(led[5:2]!=={mode[1:0],view_sel[1:0]} || led[6]!==dut.core.cam_sync_ok)
                die("board run-mode LEDs");
            check_frame;
        end
`ifdef FAST_SIM
        key_press(1); key_press(1); key_press(1);
`endif
        option_press(4'b0101,4'b1111); key_press(0);
        view_sel=0; mode=1; check_frame;
        if(!dut.core.en_color_comp_vout || !dut.core.en_osd_vout || comp_pixels<1000 ||
           veg_border_pixels==0)
            die("color compensation and vegetation grid frame coverage");
        if(!bcd_sweep_done || !sccb_timing_done || diag_captures<TEST_FRAMES+1) die("board control coverage");
        if(!burst_sweep_done) die("native burst sweep did not finish");
        if(!hd_ready || hd_words!=49 || ~hd_crc!==32'hc92f08fa) die("MS7210 complete bus table");
        if(raster_clocks!=818688 || active_count!=614400 || pano_count!=491520)
            die("insufficient default raster coverage");
        if(mode_requests!=TEST_FRAMES-1 || checked!=(TEST_FRAMES+1)*PW*CH || advances<TEST_FRAMES-2 || b64==0 || bshort==0 || pair_swaps<2 ||
           network_bursts<4 || ink_samples<100 || dp_pixels<100 || !dut.core.cam_sync_ok) die("insufficient system coverage");
        if({dut.core.cam_drop_err_l,dut.core.cam_drop_err_r}!==2'b01) die("damaged pair alarm");
        if(led[7]!==1'b1 || !hmi_done || diagnostic_samples<20) die("board LED coverage");
        @(negedge clk); keys[2]=0; repeat(560) @(negedge clk);
        if(led!==diagnostic_word || led[5]!==1'b1 || clears!=0) die("KEY3 held diagnostic page");
        keys[2]=1; repeat(40) @(negedge clk);
        if(led[7]!==1'b1 || !dut.core.cam_drop_err_r || clears!=0) die("long release cleared alarm");
        key_press(2);
        if(dut.core.cam_drop_err_r!==0 || led[7]!==0 || clears!=1) die("board error clear key");
        rates.check_totals;
        if(rates.ctrl_pairs<TEST_FRAMES-2 || rates.ctrl_out<TEST_FRAMES-2) die("insufficient frame event coverage");
        @(posedge lh); #1; cam_l.polarity[1]=1; #1;
        if(lh!==0) die("HREF polarity bit did not invert active data");
        repeat(2*CW) @(negedge pclk); #1;
        if(lh!==1) die("HREF polarity bit did not invert blanking");
        cam_l.polarity[1]=0;
        $display("BOARD_LED startup_samples=%0d short_clears=%0d long_clears=0 heartbeat_div=30 grade_boundaries=24,25,59,60",diagnostic_samples,clears);
        $display("tb_full_system PASS frames=13 views=4 blends=4 pano_pixels=%0d bar_pixels=%0d glyph_pixels=%0d distinct_changes=%0d bank_changes=%0d bursts64=%0d bursts4=%0d UDP_packets=%0d dp_pixels=%0d UART_crc_commit=1 queued_commits=2 rejected_bad_pair=1 midframe_switches=11 default_raster_clocks=818688 MS7210_writes=49 burst_lengths=64 BCD_values=256 SCCB_kHz=200 diag_snapshots=%0d veg_borders=%0d balanced_pixels=%0d",
            checked,bar_samples,ink_samples,advances,pair_swaps,b64,bshort,network_bursts,dp_pixels,
            diag_captures,veg_border_pixels,comp_pixels);
        $finish;
    end
    initial begin #50000000; die("watchdog"); end
endmodule

// Reconstruct per-bank identities from the sensor sequence on accepted writes.
// At each display boundary use the bank actually latched by the reader.
module check_frame_rates #(parameter WINDOW=1000)(
    input wire ui,ui_reset_n,input wire [1:0] writer,reader,
    input wire [15:0] sensor_id,input wire [1:0] latest,
    input wire valid_latest,page,input wire ctrl,ctrl_reset_n,pair_pulse,out_pulse,
    input wire [7:0] pair_rate,out_rate);
    integer bank_generation[0:2];
    reg [15:0] bank_stamp[0:2];
    integer commits=0,displays=0,repeats=0,last_generation=0;
    integer ctrl_pairs=0,ctrl_out=0,windows=0,pair_windows=0,out_windows=0;
    integer ticks=0,start_pairs=0,start_out=0;
    integer expected_pairs=0,expected_out=0,peak_pairs=0,peak_out=0;
    reg [1:0] before_write,before_read;
    reg [15:0] displayed_id;
    task fail;
        input [8*64-1:0] reason;
        begin $display("%m FAIL %0s t=%0t",reason,$time); $finish; end
    endtask
    always @(writer) if(ui_reset_n) begin
        if(latest!==before_write) fail("published bank differs from completed writer");
        commits=commits+1;
        bank_generation[latest]=commits;
        bank_stamp[latest]=sensor_id;
    end
    always @(posedge ui) begin
        before_write=writer;
        if(ui_reset_n && page && valid_latest) begin
            before_read=latest;
            if(bank_generation[latest]!=last_generation) begin
                displayed_id=bank_stamp[latest];
                last_generation=bank_generation[latest]; displays=displays+1;
            end else begin
                if(bank_stamp[latest]!==displayed_id) fail("repeat changed sensor ID");
                repeats=repeats+1;
            end
            #1; if(reader!==before_read) fail("display boundary did not latch expected bank");
        end
    end
    always @(posedge ctrl) if(ctrl_reset_n) begin
        if(^{pair_pulse,out_pulse,pair_rate,out_rate}===1'bx) fail("unknown frame telemetry");
        if(pair_pulse) ctrl_pairs=ctrl_pairs+1;
        if(out_pulse) ctrl_out=ctrl_out+1;
        if(ctrl_pairs>commits || ctrl_out>displays) fail("control pulse without source generation");
        ticks=ticks+1;
        if(ticks==WINDOW) begin
            expected_pairs=ctrl_pairs-start_pairs; expected_out=ctrl_out-start_out;
            start_pairs=ctrl_pairs; start_out=ctrl_out; ticks=0; windows=windows+1;
            if(expected_pairs!=0) pair_windows=pair_windows+1;
            if(expected_out!=0) out_windows=out_windows+1;
            if(expected_pairs>255) expected_pairs=255;
            if(expected_out>255) expected_out=255;
            if(expected_pairs>peak_pairs) peak_pairs=expected_pairs;
            if(expected_out>peak_out) peak_out=expected_out;
        end
        if(ticks==0) begin
            #1;
            if(pair_rate!==expected_pairs[7:0] || out_rate!==expected_out[7:0])
                fail("published rate differs from window event count");
        end else if(pair_rate!==expected_pairs[7:0] || out_rate!==expected_out[7:0])
            fail("published rate differs from window event count");
    end
    task check_totals;
        begin
            if(commits!=ctrl_pairs || displays!=ctrl_out || peak_pairs<2 || peak_out<2)
                fail("event lost or rate windows empty");
            $display("FRAME_RATE committed=%0d pair_pulses=%0d distinct_display=%0d out_pulses=%0d repeated_old=%0d window_cycles=%0d windows=%0d peak_pair=%0d peak_out=%0d",
                commits,ctrl_pairs,displays,ctrl_out,repeats,WINDOW,windows,peak_pairs,peak_out);
        end
    endtask
endmodule

module check_run_leds(input wire clk,reset_n,output reg done=0);
    reg pulse=0,ready=0;
    reg key7=0,key6=0,cal_busy=0,key2_n=1;
    wire cal_start,cal_cancel,key7_toggle,hdmi_reinit,veg_armed,veg_confirm,osd_en;
    integer starts=0,cancels=0,hdmi_reinits=0,veg_confirms=0;
    always @(negedge clk) begin
        if(cal_start) starts=starts+1;
        if(cal_cancel) cancels=cancels+1;
        if(hdmi_reinit) hdmi_reinits=hdmi_reinits+1;
        if(veg_confirm) veg_confirms=veg_confirms+1;
    end
    reg [7:0] fps=0;
    wire [7:0] lamps;
    board_hmi_ctrl #(.CLK_FREQ(1000)) panel(.clk_ctrl(clk),.rst_ctrl_n(reset_n),
        .clk_vout(clk),.rst_vout_n(reset_n),.key_n({1'b1,key2_n,2'b11}),.sw({key7,key6,2'b0}),
        .pll_locked(1'b1),.ddr_init_done(ready),.cam_init_done(1'b1),.cam_sync_ok(1'b1),
        .cam_drop_err_l(1'b1),.cam_drop_err_r(1'b0),.param_updated_led(1'b1),.hdmi_configured(1'b1),
        .cam_fps_val(8'd60),.cam_sync_line_err(8'd0),.out_fps_val(fps),.disp_new_frame(pulse),
        .view_mode_vout(),.blend_mode_vout(),.en_color_comp_vout(),.en_dp_seam_vout(),
        .auto_busy_vout(cal_busy),.auto_start_vout(cal_start),.auto_cancel_vout(cal_cancel),
        .veg_base_armed_vout(veg_armed),.veg_base_confirm_vout(veg_confirm),
        .en_osd_vout(osd_en),.en_eth_tx_vout(key7_toggle),.clr_err_pulse_ctrl(),
        .hdmi_reinit_pulse_ctrl(hdmi_reinit),.led(lamps),.seg_sel(),.seg_data(),
        .opt_clr_err_pulse(1'b0),.opt_hdmi_reinit_pulse(1'b0),.opt_hmi_ovr_en(1'b0),
        .opt_hmi_view(2'd0),.opt_hmi_blend(2'd0),.opt_hmi_color(1'b0),.opt_hmi_dp(1'b0),
        .opt_hmi_osd_val(1'b0),.opt_auto_start(1'b0),.opt_auto_cancel(1'b0),
        .opt_preset_toggle(1'b0),.opt_veg_base_confirm(1'b0));
    integer i;
    reg expected_heartbeat,expected_grade;
    initial begin
        wait(reset_n); repeat(4) @(negedge clk);
        if(lamps!==8'hdd) begin $display("tb_full_system FAIL startup LED mapping"); $finish; end
        ready=1; repeat(4) @(negedge clk);
        for(i=0;i<=90;i=i+1) begin
            if(i!=0) begin pulse=1; @(negedge clk); pulse=0; @(negedge clk); end
            case(i%4)
                0: fps=24; 1: fps=25; 2: fps=59; default: fps=60;
            endcase
            expected_heartbeat=(i/30)%2;
            expected_grade=fps>=60 || (fps>=25 && expected_heartbeat);
            repeat(3) @(negedge clk);
            if(lamps!=={6'b111000,expected_grade,expected_heartbeat}) begin
                $display("tb_full_system FAIL heartbeat/rate event=%0d fps=%0d LED=%h",i,fps,lamps); $finish;
            end
        end
        repeat(1200) @(negedge clk);
        if(lamps[0]!==expected_heartbeat) begin $display("tb_full_system FAIL heartbeat on stale page"); $finish; end
        key7=1; repeat(480) @(negedge clk);
        if(starts!=0 || key7_toggle!==0) begin $display("tb_full_system FAIL early KEY7 start/preset"); $finish; end
        repeat(60) @(negedge clk); cal_busy=1;
        repeat(600) @(negedge clk); key7=0; repeat(16) @(negedge clk);
        if(starts!=1 || cancels!=0 || key7_toggle!==0) begin $display("tb_full_system FAIL held KEY7"); $finish; end
        key7=1; repeat(16) @(negedge clk); cal_busy=0; repeat(600) @(negedge clk);
        key7=0; repeat(16) @(negedge clk);
        if(starts!=1 || cancels!=1 || key7_toggle!==0) begin $display("tb_full_system FAIL KEY7 cancel retrigger"); $finish; end
        key7=1; repeat(64) @(negedge clk);
        if(key7_toggle!==0) begin $display("tb_full_system FAIL KEY7 preset before release"); $finish; end
        key7=0; repeat(16) @(negedge clk);
        if(starts!=1 || cancels!=1 || key7_toggle!==1) begin $display("tb_full_system FAIL KEY7 preset"); $finish; end
        // Verify 2.5-second KEY2 hold + release triggers HDMI hot-reinit once (not at 0.5s diag or mid-hold).
        key2_n=0; repeat(600) @(negedge clk);
        if(hdmi_reinits!=0) begin $display("tb_full_system FAIL early HDMI reinit"); $finish; end
        repeat(2100) @(negedge clk);
        if(hdmi_reinits!=0) begin $display("tb_full_system FAIL mid-hold HDMI reinit"); $finish; end
        key2_n=1; repeat(64) @(negedge clk);
        if(hdmi_reinits!=1) begin $display("tb_full_system FAIL KEY2 HDMI reinit count=%0d",hdmi_reinits); $finish; end
        // Verify KEY6 gestures: short toggle OSD, >=1s hold arm + 3s timeout auto-cancel, hold + press confirm.
        if(osd_en!==0 || veg_armed!==0) begin $display("tb_full_system FAIL KEY6 reset state"); $finish; end
        key6=1; repeat(64) @(negedge clk); key6=0; repeat(16) @(negedge clk);
        if(osd_en!==1 || veg_armed!==0 || veg_confirms!=0) begin $display("tb_full_system FAIL KEY6 short toggle"); $finish; end
        key6=1; repeat(950) @(negedge clk);
        if(veg_armed!==0) begin $display("tb_full_system FAIL early KEY6 arm"); $finish; end
        repeat(100) @(negedge clk);
        if(veg_armed!==1) begin $display("tb_full_system FAIL held KEY6 arm"); $finish; end
        key6=0; repeat(16) @(negedge clk);
        if(veg_armed!==1 || veg_confirms!=0 || osd_en!==1) begin $display("tb_full_system FAIL KEY6 arm release"); $finish; end
        repeat(3050) @(negedge clk);
        if(veg_armed!==0 || veg_confirms!=0) begin $display("tb_full_system FAIL KEY6 arm timeout"); $finish; end
        // Turn OSD off first, then hold >=1s -> confirm within 3s must force OSD on and pulse veg_confirm once
        key6=1; repeat(64) @(negedge clk); key6=0; repeat(16) @(negedge clk);
        if(osd_en!==0) begin $display("tb_full_system FAIL KEY6 toggle off"); $finish; end
        key6=1; repeat(1050) @(negedge clk); key6=0; repeat(20) @(negedge clk);
        if(veg_armed!==1) begin $display("tb_full_system FAIL KEY6 re-arm"); $finish; end
        key6=1; repeat(64) @(negedge clk); key6=0; repeat(16) @(negedge clk);
        if(veg_confirms!=1 || veg_armed!==0 || osd_en!==1) begin $display("tb_full_system FAIL KEY6 confirm"); $finish; end
        $display("KEY7 gestures, KEY6 arm/timeout/confirm, and KEY2 2.5s HDMI hot-reinit PASS");
        done=1;
    end
endmodule

module model_ov5640 #(parameter W=272,H=40,EYE=0,
    LINE_TICKS=2*W+10, FRAME_TICKS=H*LINE_TICKS+39, BAD_STAMP=17)(
    input wire pc,reset_n,scl,inout wire sda,output reg streaming=0,
    output wire vs,href,output reg [7:0] data=0
);
    reg pull_low=0;
    assign sda=pull_low ? 1'b0 : 1'bz;
    reg [31:0] word_data;
    reg [15:0] dim_x=0,dim_y=0,hts=0,vts=0;
    reg [7:0] format_reg=0,aec=8'hff,awb=8'hff,aec_ctrl00=8'hff,polarity=0,pll_sys=0,pll_mul=0,pll_pre=0;
    reg [7:0] window[0:21];
    reg [7:0] wb_gain[0:5];
    reg [7:0] isp0,isp1,mux,sde,misc,step_mode,fast_high,fast_low,timing20,timing21;
    reg [61:0] lens_seen=0;
    integer pre_width,pre_height;
    reg blank_pulse=0,line_active=0;
    // The normal model follows Linux's observed polarity. The board test also drives
    // the opposite interpretation independently on each eye.
    assign vs=streaming && (blank_pulse ^ polarity[0]);
    // OV5640 App Note / MES50HP pin capture: 0x4740[1]=0 drives HREF high during data.
    assign href=streaming && (line_active ^ polarity[1]);
    integer byte_no,bit_no,n=0,frame=0,x,y;
    reg [15:0] pixel;
    reg [4:0] stamp,b; reg [5:0] g;
    initial forever begin
        @(negedge sda);
        if(scl && reset_n) begin
            for(byte_no=0;byte_no<4;byte_no=byte_no+1) begin
                for(bit_no=7;bit_no>=0;bit_no=bit_no-1) begin
                    @(posedge scl); word_data={word_data[30:0],sda};
                end
                @(negedge scl); pull_low=!(EYE && n==0 && byte_no==0);
                @(negedge scl); pull_low=0;
            end
            n=n+1;
            if(word_data[31:24]!==8'h78) begin $display("tb_full_system FAIL SCCB address"); $finish; end
            if(word_data[23:8]>=16'h3800 && word_data[23:8]<=16'h3815) window[word_data[23:8]-16'h3800]=word_data[7:0];
            if(word_data[23:8]>=16'h5800 && word_data[23:8]<=16'h583d) lens_seen[word_data[23:8]-16'h5800]=1;
            if(word_data[23:8]>=16'h3400 && word_data[23:8]<=16'h3405) begin
                if(awb!==8'h01 || streaming) begin $display("tb_full_system FAIL WB gain outside manual standby eye=%0d",EYE); $finish; end
                wb_gain[word_data[23:8]-16'h3400]=word_data[7:0];
            end
            case(word_data[23:8])
                16'h5000: isp0=word_data[7:0]; 16'h5001: isp1=word_data[7:0]; 16'h501f: mux=word_data[7:0];
                16'h5580: sde=word_data[7:0]; 16'h501d: misc=word_data[7:0];
                16'h3a05: step_mode=word_data[7:0]; 16'h3a11: fast_high=word_data[7:0]; 16'h3a1f: fast_low=word_data[7:0];
                16'h3820: timing20=word_data[7:0]; 16'h3821: timing21=word_data[7:0];
                16'h3808: dim_x[15:8]=word_data[7:0]; 16'h3809: dim_x[7:0]=word_data[7:0];
                16'h380a: dim_y[15:8]=word_data[7:0]; 16'h380b: dim_y[7:0]=word_data[7:0];
                16'h380c: hts[15:8]=word_data[7:0]; 16'h380d: hts[7:0]=word_data[7:0];
                16'h380e: vts[15:8]=word_data[7:0]; 16'h380f: vts[7:0]=word_data[7:0];
                16'h4740: polarity=word_data[7:0];
                16'h3035: pll_sys=word_data[7:0];
                16'h3036: pll_mul=word_data[7:0];
                16'h3037: pll_pre=word_data[7:0];
                16'h4300: format_reg=word_data[7:0]; 16'h3503: aec=word_data[7:0]; 16'h3406: awb=word_data[7:0]; 16'h3a00: aec_ctrl00=word_data[7:0];
                16'h3008: if(word_data[7:0]==2) begin
                    pre_width=({window[4],window[5]}-{window[0],window[1]}+1)/2-2*{window[16],window[17]};
                    pre_height=({window[6],window[7]}-{window[2],window[3]}+1)/2-2*{window[18],window[19]};
                    if(pre_width!==640 || pre_height!==480 || {window[20],window[21],timing20,timing21}!==32'h31314701 ||
                       dim_x!=640 || dim_y!=480 || hts*vts!=800000 || {format_reg,mux,isp0,isp1,sde,misc}!==48'h6101a7a70440 ||
                       awb!==8'h01 || {wb_gain[0],wb_gain[1],wb_gain[2],wb_gain[3],wb_gain[4],wb_gain[5]}!==48'h052804000485 ||
                       lens_seen!=={62{1'b1}} || aec[1:0]!=0 || aec_ctrl00[2] ||
                       {step_mode[5],fast_high,fast_low}!==17'h0ff00) begin
                        $display("tb_full_system FAIL camera profile: pre-scale=%0dx%0d out=%0dx%0d WBmanual=%h ISP=%h/%h LENC=%h",pre_width,pre_height,dim_x,dim_y,awb,isp0,isp1,lens_seen); $finish;
                    end
                    if (polarity[5:1]!=5'b10000 || pll_pre[3:0]==0 || pll_sys[7:4]==0 ||
                        24*pll_mul < 500*pll_pre[3:0] || 24*pll_mul > 800*pll_pre[3:0] ||
                        24*pll_mul*2 != 48*pll_pre[3:0]*pll_sys[7:4]*(1+pll_pre[4])*5*2) begin
                        $display("tb_full_system FAIL SCCB polarity pins or PLL clock ratios"); $finish;
                    end
                    streaming=1;
                end
                default: begin end
            endcase
        end
    end
    initial begin
        wait(streaming); repeat(32) @(negedge pc);
        forever begin
            stamp=frame%30+1;
            blank_pulse=1; repeat(4) @(negedge pc); blank_pulse=0; repeat(5) @(negedge pc);
            for(y=0;y<H;y=y+1) begin
                for(x=0;x<W;x=x+1) begin
                    g=x+3*y+7*EYE; b=(x>>3)+y+11*EYE;
                    if(EYE!=0) begin g=g>>1; b=b>>1; end
                    pixel={stamp,g,b};
                    line_active=!(EYE && stamp==BAD_STAMP && y==H-1 && x==W-1); data=pixel[15:8]; @(negedge pc); data=pixel[7:0]; @(negedge pc);
                end
                line_active=0; repeat(LINE_TICKS-2*W) @(negedge pc);
            end
            repeat(FRAME_TICKS-H*LINE_TICKS-9) @(negedge pc); frame=frame+1;
        end
    end
endmodule

module check_native_bridge(input wire clk,rst_n,output reg done=0);
    reg aw=0,wv=0,br=0,ar=0,rr=0,wl=0;
    reg [7:0] len=0,ws=0;
    reg [63:0] wd=0;
    wire init,awr,wr,bv,arr,rv,rl;
    wire [1:0] bp,rp;
    wire [63:0] rd;
    wire na,nr;
    wire [27:0] wa,ra;
    wire [3:0] al,rlength;
    wire [255:0] out_data;
    wire [31:0] out_mask;
    reg take_aw=0,take_w=0,last_w=0,take_ar=0,provide_r=0,last_r=0;
    reg [255:0] in_data=0;
    pgl50h_hmss_axi64 bridge(.aclk(clk),.aresetn(rst_n),.calibrated(1'b1),.init_done(init),
        .ui_awaddr(wa),.ui_awlen(al),.ui_awvalid(na),.ui_awready(take_aw),
        .ui_wdata(out_data),.ui_wstrb(out_mask),.ui_wready(take_w),.ui_wlast(last_w),
        .ui_araddr(ra),.ui_arlen(rlength),.ui_arvalid(nr),.ui_arready(take_ar),
        .ui_rdata(in_data),.ui_rvalid(provide_r),.ui_rlast(last_r),
        .awvalid(aw),.awready(awr),.awaddr(28'h400),.awlen(len),.awsize(3'd3),.awburst(2'd1),
        .wvalid(wv),.wready(wr),.wdata(wd),.wstrb(ws),.wlast(wl),.bvalid(bv),.bready(br),.bresp(bp),
        .arvalid(ar),.arready(arr),.araddr(28'h800),.arlen(len),.arsize(3'd3),.arburst(2'd1),
        .rvalid(rv),.rready(rr),.rdata(rd),.rlast(rl),.rresp(rp));
    task tick; begin @(negedge clk); #0.1; end endtask
    function [63:0] pattern;
        input integer n,index;
        begin pattern={n[15:0],~index[15:0],~n[15:0],index[15:0]}; end
    endfunction
    function [7:0] mask;
        input integer index;
        begin mask=8'hff^(1<<index[2:0]); end
    endfunction
    integer size,word_no,beat,j,idx;
    task bad;
        input [8*48-1:0] reason;
        begin $display("tb_full_system FAIL native bridge %0s length=%0d beat=%0d",reason,size,beat); $finish; end
    endtask
    initial begin
        wait(init); tick;
        for(size=1;size<=64;size=size+1) begin
            len=size-1; aw=1; if(!awr) bad("AW blocked");
            tick; aw=0;
            for(word_no=0;word_no<size;word_no=word_no+1) begin
                wv=1; wl=(word_no==size-1); wd=pattern(size,word_no); ws=mask(word_no);
                if(!wr) bad("W blocked"); tick;
            end
            wv=0; wl=0;
            while(!na) tick;
            if(wa!==28'h100 || al!==(size-1)/4) bad("AW address/len");
            for(beat=0;beat<=(size-1)/4;beat=beat+1) begin
                if(beat%3==1) begin take_w=0; tick; end
                for(j=0;j<4;j=j+1) begin
                    idx=beat*4+j;
                    if(out_mask[j*8+:8] !== (idx<size ? mask(idx) : 8'h0)) bad("write strobe/padding");
                    if(idx<size && out_data[j*64+:64]!==pattern(size,idx)) bad("write data/lookahead");
                end
                take_aw=(beat==0); take_w=1; last_w=(beat==(size-1)/4); tick;
                take_aw=0;
            end
            take_w=0; last_w=0; tick;
            if(!bv || bp!==0) bad("B response");
            br=1; tick; br=0; ar=1;
            if(!arr) bad("AR blocked"); tick; ar=0;
            while(!nr) tick;
            if(ra!==28'h200 || rlength!==(size-1)/4) bad("AR address/len");
            for(beat=0;beat<=(size-1)/4;beat=beat+1) begin
                if(beat%2==1) begin provide_r=0; tick; end
                for(j=0;j<4;j=j+1) in_data[j*64+:64]=~pattern(size,beat*4+j);
                take_ar=(beat==0); provide_r=1; last_r=(beat==(size-1)/4); tick; take_ar=0;
            end
            provide_r=0; last_r=0;
            while(!rv) tick;
            for(word_no=0;word_no<size;word_no=word_no+1) begin
                if(word_no%3==0) begin rr=0; tick; end
                if(!rv || rp!==0 || rd!==~pattern(size,word_no) || rl!==(word_no==size-1))
                    bad("read data/last under stalls");
                rr=1; tick;
            end
            rr=0;
            if(rv) bad("duplicate read");
        end
        done=1;
    end
endmodule

module check_board_controls(input wire clk,rst_n,output reg bcd_done=0,bus_done=0);
    reg start_digits=0,start_bus=0,servo_done=0;
    reg [7:0] value=0;
    wire [11:0] digits;
    wire scl,finished,acknowledged;
    tri1 sda;
    stitch_bcd8 decimal_digits(clk,rst_n,start_digits,value,digits);
    stitch_sccb_writer camera_bus(clk,rst_n,start_bus,32'hff000000,scl,sda,finished,acknowledged);
    integer v,bit_no;
    realtime fall_time,rise_time;
    initial begin
        @(posedge rst_n);
        for(v=0;v<256;v=v+1) begin
            @(negedge clk); value=v; start_digits=1;
            @(negedge clk); start_digits=0; repeat(8) @(negedge clk);
            if(digits[11:8]!==v/100 || digits[7:4]!==(v/10)%10 || digits[3:0]!==v%10) begin
                $display("tb_full_system FAIL decimal digits value=%0d",v); $finish;
            end
        end
        bcd_done=1;
    end
    initial begin
        @(posedge rst_n); @(negedge clk); start_bus=1; @(negedge clk); start_bus=0;
        @(negedge sda); @(negedge scl); fall_time=$realtime;
        if(sda!==0) begin $display("tb_full_system FAIL SCCB START hold"); $finish; end
        @(posedge sda);
        if(scl!==0 || $realtime-fall_time<1240 || $realtime-fall_time>1260) begin
            $display("tb_full_system FAIL SCCB data setup after START"); $finish;
        end
        @(posedge scl); rise_time=$realtime;
        for(bit_no=1;bit_no<=8;bit_no=bit_no+1) begin
            @(posedge scl);
            if($realtime-rise_time!=5000) begin $display("tb_full_system FAIL SCCB 200 kHz"); $finish; end
            rise_time=$realtime;
        end
        @(posedge finished);
        if(acknowledged!==0) begin $display("tb_full_system FAIL SCCB open-bus NACK"); $finish; end
        wait(servo_done);
        bus_done=1;
    end
    // Direct runtime check: strict dual-eye boot ACK + OV5640 0x3212 Group 0 atomic WB +
    // NACK retry & clean abort without 0x3212=0xA0 launch + unconditional MS7210 hard-reset recovery.
    reg wb_tog_t=0, hd_rst_t=0, sc_r_en=0, sc_r_nack_3401=0;
    reg [11:0] wb_r_t=12'h770;
    reg [10:0] wb_b_t=11'h37d;
    wire sc_l_scl, sc_r_scl, sc_done, hd_t_scl, hd_t_cfg;
    tri1 sc_l_sda, sc_r_sda, hd_t_sda;
    sccb_dual_master #(.CLK_FREQ(800000)) sc_dut(
        .clk_ctrl(clk),.rst_ctrl_n(rst_n),.cam_rst_n_sync(rst_n),
        .cam_l_scl(sc_l_scl),.cam_l_sda(sc_l_sda),
        .cam_r_scl(sc_r_scl),.cam_r_sda(sc_r_sda),
        .wb_req_toggle(wb_tog_t),.wb_r_gain(wb_r_t),.wb_b_gain(wb_b_t),
        .cam_init_done(sc_done),
        .opt_sccb_raw_req(1'b0),.opt_sccb_target(2'd0),.opt_sccb_word(24'd0),
        .opt_wb_req(1'b0),.opt_wb_r_gain(12'd0),.opt_wb_b_gain(11'd0),
        .opt_sccb_busy(),.opt_sccb_done_pulse(),.opt_sccb_l_ok(),.opt_sccb_r_ok(),.opt_sccb_last_word());
    mes50hp_ms7210_init #(.CLK_FREQ(400000)) hd_dut(
        .clk(clk),.rst_n(rst_n && hd_rst_t),
        .scl(hd_t_scl),.sda(hd_t_sda),.configured(hd_t_cfg));
    reg sc_l_ack=0, sc_r_ack=0, hd_ack_t=0;
    assign sc_l_sda = sc_l_ack ? 1'b0 : 1'bz;
    assign sc_r_sda = sc_r_ack ? 1'b0 : 1'bz;
    assign hd_t_sda = hd_ack_t ? 1'b0 : 1'bz;
    integer sc_l_writes=0, sc_r_writes=0, wb_lock_hits=0, wb_reg_hits=0, wb_grp_hits=0, hd_writes_t=0;
    reg [31:0] sc_l_word, sc_r_word, hd_word_t;
    integer sb_l, sb_r, hb;
    always begin
        @(negedge sc_l_sda);
        if(sc_l_scl) begin
            sc_l_word=0;
            for(sb_l=0;sb_l<32;sb_l=sb_l+1) begin
                @(posedge sc_l_scl); sc_l_word={sc_l_word[30:0],sc_l_sda};
                if((sb_l&7)==7) begin @(negedge sc_l_scl); sc_l_ack=1; @(negedge sc_l_scl); sc_l_ack=0; end
            end
            sc_l_writes=sc_l_writes+1;
            if(sc_done) begin
                if(sc_l_word[23:0]==24'h340601) wb_lock_hits=wb_lock_hits+1;
                if(sc_l_word[23:16]==8'h34 && sc_l_word[15:8]<=8'h05) wb_reg_hits=wb_reg_hits+1;
                if(sc_l_word[23:8]==16'h3212) wb_grp_hits=wb_grp_hits+1;
            end
        end
    end
    always begin
        @(negedge sc_r_sda);
        if(sc_r_scl) begin
            sc_r_word=0;
            for(sb_r=0;sb_r<32;sb_r=sb_r+1) begin
                @(posedge sc_r_scl); sc_r_word={sc_r_word[30:0],sc_r_sda};
                if((sb_r&7)==7) begin
                    @(negedge sc_r_scl);
                    sc_r_ack = sc_r_en && !(sc_r_nack_3401 && sb_r==31 && sc_r_word[23:8]==16'h3401);
                    @(negedge sc_r_scl); sc_r_ack=0;
                end
            end
            if(sc_r_en && !(sc_r_nack_3401 && sc_r_word[23:8]==16'h3401)) sc_r_writes=sc_r_writes+1;
        end
    end
    always begin
        @(negedge hd_t_sda);
        if(hd_t_scl) begin
            hd_word_t=0;
            for(hb=0;hb<32;hb=hb+1) begin
                @(posedge hd_t_scl); hd_word_t={hd_word_t[30:0],hd_t_sda};
                if((hb&7)==7) begin @(negedge hd_t_scl); hd_ack_t=1; @(negedge hd_t_scl); hd_ack_t=0; end
            end
            hd_writes_t=hd_writes_t+1;
        end
    end
    initial begin
        @(posedge rst_n);
        hd_rst_t=1'b1;
        // 1. P0-2: With right eye disconnected (sc_r_en=0), boot MUST hold on index 0 and never falsely set cam_init_done.
        wait(sc_l_writes>=6);
        if(sc_done!==1'b0 || sc_dut.index!==8'd0) begin
            $display("tb_full_system FAIL single-eye NACK bypassed boot done=%b idx=%0d",sc_done,sc_dut.index); $finish;
        end
        sc_r_en=1'b1;
        wait(sc_done);
        if(sc_r_writes!=247) begin $display("tb_full_system FAIL dual boot writes=%0d",sc_r_writes); $finish; end
        // 2. Direct 7-register manual WB write (0x3406=01, 0x3400..0x3405, ZERO 0x3212 Group RAM writes).
        @(negedge clk); wb_tog_t=1'b1;
        wait(sc_dut.wb_active);
        wait(!sc_dut.wb_active);
        if(wb_lock_hits!=1 || wb_reg_hits!=6 || wb_grp_hits!=0) begin
            $display("tb_full_system FAIL direct WB writes lock=%0d reg=%0d grp=%0d",wb_lock_hits,wb_reg_hits,wb_grp_hits); $finish;
        end
        // 3. Persistent NACK on 0x3401 retries 3x and exits cleanly without hanging or touching 0x3212.
        sc_r_nack_3401=1'b1;
        @(negedge clk); wb_r_t=12'h800; wb_b_t=11'h300;
        @(negedge clk); wb_tog_t=1'b0;
        wait(sc_dut.wb_active);
        wait(!sc_dut.wb_active);
        if(wb_lock_hits!=2 || wb_grp_hits!=0) begin
            $display("tb_full_system FAIL NACK abort lock=%0d grp=%0d",wb_lock_hits,wb_grp_hits); $finish;
        end
        // 4. Recovery after NACK abort succeeds cleanly on next toggle.
        sc_r_nack_3401=1'b0;
        @(negedge clk); wb_tog_t=1'b1;
        wait(sc_dut.wb_active);
        wait(!sc_dut.wb_active);
        if(wb_lock_hits!=3 || wb_grp_hits!=0) begin
            $display("tb_full_system FAIL WB recovery lock=%0d grp=%0d",wb_lock_hits,wb_grp_hits); $finish;
        end
        // 5. P1-3: Unconditional MS7210 hard-reset recovery works BOTH mid-boot (configured==0) AND post-boot (configured==1).
        wait(hd_writes_t>=5);
        if(hd_t_cfg!==1'b0) begin $display("tb_full_system FAIL expected mid-boot MS7210"); $finish; end
        @(negedge clk); hd_rst_t=1'b0; repeat(20) @(negedge clk); hd_rst_t=1'b1;
        hd_writes_t=0;
        wait(hd_t_cfg);
        if(hd_writes_t!=49) begin $display("tb_full_system FAIL MS7210 mid-boot reset writes=%0d",hd_writes_t); $finish; end
        @(negedge clk); hd_rst_t=1'b0; repeat(20) @(negedge clk); hd_rst_t=1'b1;
        wait(!hd_t_cfg); wait(hd_t_cfg);
        if(hd_writes_t!=98) begin $display("tb_full_system FAIL MS7210 post-boot reset writes=%0d",hd_writes_t); $finish; end
        $display("RUNTIME_SERVO strict_dual_boot=1 direct_wb_runs=%0d group0_writes=0 nack_clean_aborts=1 ms7210_hard_reinit=98 PASS",wb_lock_hits);
        servo_done=1;
    end
endmodule
