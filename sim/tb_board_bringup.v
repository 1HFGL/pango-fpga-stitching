`timescale 1ns/1ps
`include "stitch_params.vh"
module tb_board_bringup #(parameter CW=272, CH=40);
`ifdef FAST_SIM
    localparam PW=CW+144,HEIGHT=CH+80,TOP=48,A=PW-CW,B=CW-1,SKIP_F=0,SCCB_FREQ=800000,HDMI_FREQ=400000,WARMUP_F=2,OBS_F=2,PRE_CAP_VS=2;
`else
    localparam PW=CW+144,HEIGHT=CH+80,TOP=48,A=PW-CW,B=CW-1,SKIP_F=2,SCCB_FREQ=1600000,HDMI_FREQ=1600000,WARMUP_F=6,OBS_F=4,PRE_CAP_VS=4;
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
        dut.core.u_osd_overlay.BOTTOM_Y=TOP+CH,dut.core.u_ddr3_frame_hub.ONE_SEC_CYC=180000,
        dut.core.u_cam_sync_mon.ONE_SEC_CYC=(CW==272 && CH==40 ? 180000 : ((2*CW+10)*CH+39)*4),
        dut.core.u_eth_udp_tx.HALF_W=PW/2,dut.core.u_eth_udp_tx.HEIGHT=CH,dut.core.u_eth_udp_tx.RESET_TICKS=8;

    // Exercise both OV5640 polarity interpretations independently on each eye.
    wire model_l,model_r,raw_l,raw_r;
    integer test_case;
    reg run_veg_osd=0;
    wire veg_osd_done;
    audit_veg_osd veg_osd_audit(run_veg_osd,veg_osd_done);
    reg extra_l=0,extra_r=0;
    reg [1:0] masked_eye=0,expected_drop;
    wire [1:0] drops={dut.core.cam_drop_err_r,dut.core.cam_drop_err_l};
    // Until HDMI configuration completes, the front panel displays the
    // per-eye diagnostic bits. The normal page combines them on LED7.
    wire diagnostic_page=!dut.core.u_board_hmi_ctrl.ready_pipe[1] ||
                         dut.core.u_board_hmi_ctrl.diagnostic_hold;
    wire panel_alarm_matches=diagnostic_page ? led[5:4]==drops : led[7]==(|drops);
    wire [7:0] pol_l,pol_r,mul_l,mul_r,div_l,div_r,sys_l,sys_r;
    audit_snoop sl(lscl,lsda,cam_reset,pol_l,mul_l,div_l,sys_l);
    audit_snoop sr(rscl,rsda,cam_reset,pol_r,mul_r,div_r,sys_r);
    model_ov5640 #(.W(CW),.H(CH),.EYE(0),.BAD_STAMP(-1))
        sensor_l(pclk,cam_reset,lscl,lsda,left_stream,model_l,lh,ld);
    model_ov5640 #(.W(CW),.H(CH),.EYE(1),.BAD_STAMP(-1))
        sensor_r(rpclk,cam_r_reset,rscl,rsda,right_stream,model_r,rh,rd);
    assign raw_l=left_stream && (model_l ^ pol_l[0]);
    assign raw_r=right_stream && (model_r ^ pol_r[0]);
    assign lv=extra_l | (!masked_eye[0] && left_stream && (raw_l ^ ((test_case==1 || test_case==12) ? !pol_l[0] : pol_l[0])));
    assign rv=extra_r | (!masked_eye[1] && right_stream && (raw_r ^ ((test_case==1 || test_case==13) ? !pol_r[0] : pol_r[0])));

    reg hd_enable=1,hd_ack=0,accept_word;
    integer i,j,hd_good=0,hd_bad=0;
    reg [31:0] hd_word;
    assign hd_sda=hd_ack ? 1'b0 : 1'bz;
    initial forever begin
        @(negedge hd_sda);
        if(hd_scl && hd_reset) begin
            accept_word=hd_enable;
            for(i=0;i<4;i=i+1) begin
                for(j=0;j<8;j=j+1) begin @(posedge hd_scl); hd_word={hd_word[30:0],hd_sda}; end
                @(negedge hd_scl); hd_ack=accept_word;
                @(negedge hd_scl); hd_ack=0;
            end
            if(hd_word[31:24]!==8'hb2) begin $display("tb_board_bringup FAIL MS7210 address"); $finish; end
            if(accept_word) hd_good=hd_good+1; else hd_bad=hd_bad+1;
        end
    end

    wire capture_pins=(test_case>=5 && test_case<=10) || test_case==14;
    reg count_it=0;
    integer lpx=0,rpx=0,lb=0,rb=0,commits=0,clears=0,unhealthy=0;
    integer fault_commits,key_commits,bank_row,bank_eye,bank_base;
    localparam LINE_BEATS=(CW+15)/16;
    reg [4:0] bank_stamp;
    reg watch_stall=0;
    integer eof_l=0,eof_r=0;
    always @(posedge pclk) if(dut.core.rx_l_frame_eof) eof_l=eof_l+1;
    always @(posedge rpclk) if(dut.core.rx_r_frame_eof) eof_r=eof_r+1;
    always @(posedge pclk) if(count_it) begin
        if(lh) lb=lb+1;
        if(dut.core.rx_l_pix_valid) lpx=lpx+1;
    end
    always @(posedge rpclk) if(count_it) begin
        if(rh) rb=rb+1;
        if(dut.core.rx_r_pix_valid) rpx=rpx+1;
    end
    always @(posedge clk) begin
        if(dut.core.pair_commit) commits=commits+1;
        if(dut.core.pair_commit && (test_case==2 || test_case==3)) begin
            bank_stamp=sensor_l.stamp==1 ? 5'd30 : sensor_l.stamp-1'b1;
            for(bank_eye=0;bank_eye<2;bank_eye=bank_eye+1) for(bank_row=0;bank_row<CH;bank_row=bank_row+1) begin
                bank_base=((3*bank_eye+dut.core.u_ddr3_frame_hub.latest_bank)*CH+bank_row)*LINE_BEATS;
                if(dut.phy_model.memory[bank_base][15:11]!==bank_stamp ||
                   dut.phy_model.memory[bank_base+LINE_BEATS-1][16*((CW-1)%16)+11+:5]!==bank_stamp) begin
                    $display("tb_board_bringup FAIL exposure stamp commit=%0d eye=%0d row=%0d expected=%0d",commits,bank_eye,bank_row,bank_stamp); $finish;
                end
            end
        end
        if(watch_stall && {dut.core.rx_l_drop_err,dut.core.rx_r_drop_err,dut.core.cam_sync_ok}!==3'b001) begin
            $display("tb_board_bringup FAIL invalid DVP during DDR stall"); $finish;
        end
        if(dut.core.clr_err_pulse_ctrl) clears=clears+1;
    end
    task button;
        input integer which;
        begin
            @(negedge clk); keys[which]=0; repeat(30) @(negedge clk);
            keys[which]=1; repeat(30) @(negedge clk);
        end
    endtask
    task skew_boundary;
        input [1:0] early_eye;
        input late;
        integer before_pairs,before_l,before_r;
        begin
            @(posedge raw_l); repeat(CH) @(negedge lh); repeat(3) @(negedge clk);
            before_pairs=commits; before_l=eof_l; before_r=eof_r;
            masked_eye=early_eye; {extra_r,extra_l}=early_eye;
            repeat(5) @(negedge pclk); {extra_r,extra_l}=0;
            if(late) begin
                @(negedge pclk); force pclk=1'b0;
                repeat(2*(2*CW+10)) @(negedge clk); release pclk;
            end
            @(posedge raw_l); repeat(12) @(negedge clk); masked_eye=0;
            repeat(52) @(negedge clk);
            if(eof_l!=before_l+1 || eof_r!=before_r+1 || commits!=before_pairs+!late) begin
                $display("tb_board_bringup FAIL skew close late=%b eye=%b EOF=%0d/%0d commits=%0d",late,early_eye,eof_l-before_l,eof_r-before_r,commits-before_pairs); $finish;
            end
            if(late) begin
                @(posedge raw_l); repeat(64) @(negedge clk);
                if(commits!=before_pairs) begin $display("tb_board_bringup FAIL published skewed start"); $finish; end
                @(posedge raw_l); repeat(64) @(negedge clk);
                if(commits!=before_pairs+1) begin $display("tb_board_bringup FAIL skew recovery"); $finish; end
            end
        end
    endtask
    task options;
        input [3:0] mask;
        begin
            @(negedge clk); option_keys=~mask; repeat(65) @(negedge clk);
            option_keys=15; repeat(32) @(negedge clk);
        end
    endtask
    `include "sim/board_uart_tasks.vh"
    reg [7:0] before_led;
    reg [3:0] lo;
    reg ct,prior_ct=0,dump_wire=0;
    wire sample_clock;
    assign #2 sample_clock=ec;
    integer wf,hf;
    always @(posedge sample_clock) begin lo=edata; ct=ectl; end
    always @(negedge sample_clock) begin
        if(dump_wire) begin
            if(ct) begin
                if(ectl!==1'b1) begin $display("tb_board_bringup FAIL tx_ctl DDR"); $finish; end
                $fwrite(wf,"%02h",{edata,lo});
            end
            if(!ct && prior_ct) $fwrite(wf,"\n");
        end
        prior_ct=ct;
    end
    integer row,col,idx,view,coverage=0,blue=0,requested=0,ready_count=0,used_dp=0;
    task capture_hdmi;
        begin
            for(row=0;row<HEIGHT;row=row+1) begin
                for(col=0;col<PW;col=col+1) begin
                    @(posedge pixel_clk); #0.1;
                    while(!de) begin @(posedge pixel_clk); #0.1; end
                    if((^rgb)===1'bx) begin $display("tb_board_bringup FAIL unknown HDMI pixel"); $finish; end
                    if(capture_pins) $fwrite(hf,"%06h",rgb);
                    if(row>=TOP && row<TOP+CH) begin
                        coverage=coverage+1;
                        if(rgb==24'h182028) blue=blue+1;
                        if(dut.core.en_dp_seam_vout) requested=requested+1;
                        if(dut.core.seam_ready) ready_count=ready_count+1;
                        if(dut.core.u_alpha_blender.dp) used_dp=used_dp+1;
                    end
                end
                if(capture_pins) $fwrite(hf,"\n");
            end
        end
    endtask
    initial begin
        if(!$value$plusargs("AUDIT=%d",test_case)) test_case=0;
        run_veg_osd=(test_case==0 && !$test$plusargs("NO_VEG_OSD"));
        hd_enable=(test_case!=4);
        repeat(8) @(negedge clk); rst=1;
        wait(cam_reset && dut.core.rst_ctrl_n);
        if(test_case==2 || test_case==3) begin
            if(dut.core.cam_init_done!==0) begin $display("tb_board_bringup FAIL injection after init"); $finish; end
            @(negedge clk); extra_l=test_case==2; extra_r=test_case==3;
            repeat(8) @(negedge clk); extra_l=0; extra_r=0;
            repeat(8) @(negedge clk);
            if (dut.core.u_cam_sync_mon.frames_l!=0 || dut.core.u_cam_sync_mon.frames_r!=0) begin $display("tb_board_bringup FAIL preinit counts"); $finish; end
            $display("PREINIT case=%0d frames=%0d,%0d init=%b",test_case,
                dut.core.u_cam_sync_mon.frames_l,dut.core.u_cam_sync_mon.frames_r,dut.core.cam_init_done);
        end
        wait(dut.core.cam_init_done && left_stream && right_stream);
        $display("SCCB both 4740=%h 3035=%h 3036=%h 3037=%h",pol_l,sys_l,mul_l,div_l);
        repeat(WARMUP_F) @(posedge raw_l); repeat(4) @(negedge clk);
        count_it=1;
        repeat(OBS_F) @(posedge raw_l); repeat(4) @(negedge clk);
        count_it=0;
        $display("DVP case=%0d href_bytes=%0d,%0d pixels=%0d,%0d commits=%0d sync=%b delta=%0d",
            test_case,lb,rb,lpx,rpx,commits,dut.core.cam_sync_ok,dut.core.cam_sync_line_err);
        if(lb!=2*OBS_F*CW*CH || rb!=lb || lpx!=(OBS_F*CW*CH) || rpx!=lpx) begin
            $display("tb_board_bringup FAIL DVP observation"); $finish;
        end
        if(test_case==0 || test_case==1 || test_case==12 || test_case==13) begin
            @(posedge vs); capture_hdmi;
            $display("HDMI_PANO case=%0d background=%0d active=%0d latest=%b",test_case,blue,coverage,dut.core.u_ddr3_frame_hub.have_latest);
            if(coverage!=PW*CH || commits==0 || blue==coverage || dut.core.cam_sync_ok!==1 || !dut.core.u_ddr3_frame_hub.have_latest) begin $display("tb_board_bringup FAIL panorama control"); $finish; end
        end
        if(test_case==2 || test_case==3) begin
            if(dut.core.cam_sync_ok!==1 || dut.core.cam_sync_line_err!==0) begin $display("tb_board_bringup FAIL preinit edge poisoned sync"); $finish; end
            // Remove one physical VSYNC. The other eye produces a genuine
            // unmatched frame boundary before regular stereo input resumes.
            @(posedge raw_l);
            if(CW*CH<=512) begin @(posedge lh); force dut.phy_model.ui_awready=1'b0; end
            repeat(CH) @(negedge lh);
            repeat(3) @(negedge clk);
            if(lh || rh || raw_l || raw_r) begin $display("tb_board_bringup FAIL injection outside vertical blank"); $finish; end
            if(drops!==0 || clears!=0) begin $display("tb_board_bringup FAIL unexpected pre-fault alarm"); $finish; end
            expected_drop=test_case==2 ? 2'b10 : 2'b01;
            fault_commits=commits;
            masked_eye=expected_drop;
            @(posedge raw_l); repeat(12) @(negedge clk);
            if(raw_l || raw_r || dut.core.u_cam_sync_mon.waiting!==expected_drop) begin
                $display("tb_board_bringup FAIL unmatched stimulus waiting=%b expected=%b",dut.core.u_cam_sync_mon.waiting,expected_drop); $finish;
            end
            masked_eye=0;
            repeat(dut.core.u_cam_sync_mon.TIMEOUT+4) @(negedge clk);
            $display("UNMATCHED case=%0d sync=%b drops[RL]=%b diagnostic=%b LEDs=%h",test_case,dut.core.cam_sync_ok,drops,diagnostic_page,led);
            if(dut.core.cam_sync_ok!==0 || drops!==expected_drop || panel_alarm_matches!==1) begin $display("tb_board_bringup FAIL live unmatched frame or alarm"); $finish; end
            if(commits!=fault_commits) begin $display("tb_board_bringup FAIL published unmatched boundary"); $finish; end
            @(posedge raw_l); repeat(64) @(negedge clk);
            if(commits!=fault_commits) begin $display("tb_board_bringup FAIL published damaged exposure"); $finish; end
            if(CW*CH<=512) release dut.phy_model.ui_awready;
            repeat(2) @(posedge raw_l); repeat(64) @(negedge clk);
            $display("AUTO_RECOVER case=%0d sync=%b drops[RL]=%b clears=%0d new_stamped_pairs=%0d",test_case,dut.core.cam_sync_ok,drops,clears,commits-fault_commits);
            if(commits<fault_commits+2 || dut.core.cam_sync_ok!==1 || dut.core.cam_sync_line_err!==0 || drops!==expected_drop || panel_alarm_matches!==1 || clears!=0) begin
                $display("tb_board_bringup FAIL automatic recovery or sticky alarm"); $finish;
            end
            key_commits=commits; button(2);
            if(drops!==0 || panel_alarm_matches!==1 || clears!=1) begin $display("tb_board_bringup FAIL KEY3 sticky alarm clear"); $finish; end
            for(idx=0;idx<8;idx=idx+1) begin
                @(posedge raw_l); repeat(12) @(negedge clk);
                if(dut.core.cam_sync_ok!==1 || dut.core.cam_sync_line_err!==0 || drops!==0 || panel_alarm_matches!==1) unhealthy=unhealthy+1;
            end
            $display("AFTER_KEY3 case=%0d clears=%0d bad_zero_line_pairs=%0d commits=%0d",test_case,clears,unhealthy,commits);
            if(clears!=1 || unhealthy!=0 || commits<key_commits+7) begin $display("tb_board_bringup FAIL KEY3 resync"); $finish; end
            skew_boundary(expected_drop,0); skew_boundary(expected_drop,1);
        end
        if(test_case==0) begin
            @(posedge raw_l); @(negedge clk);
            if(drops!==0) begin $display("tb_board_bringup FAIL pre-stall alarm"); $finish; end
            watch_stall=1;
            force dut.phy_model.ui_awready=1'b0;
            wait(dut.core.u_ddr3_frame_hub.capture_l.overflow && dut.core.u_ddr3_frame_hub.capture_r.overflow);
            repeat(10) @(negedge clk);
            if(drops!==3 || panel_alarm_matches!==1) begin $display("tb_board_bringup FAIL FIFO overflow not on panel"); $finish; end
            release dut.phy_model.ui_awready;
            repeat(3) @(posedge raw_l); repeat(32) @(negedge clk);
            if({dut.core.u_ddr3_frame_hub.capture_l.overflow,dut.core.u_ddr3_frame_hub.capture_r.overflow}!==0 ||
               drops!==3 || panel_alarm_matches!==1) begin $display("tb_board_bringup FAIL overflow alarm not sticky"); $finish; end
            watch_stall=0; button(2);
            if(drops!==0 || panel_alarm_matches!==1 || clears!=1) begin $display("tb_board_bringup FAIL overflow KEY3 clear"); $finish; end
        end
        if(test_case==4) begin
            wait(hd_bad>=2 && dut.core.cam_sync_ok);
            @(negedge clk); keys[2]=0; repeat(650) @(negedge clk);
            if(!dut.core.u_board_hmi_ctrl.diagnostic_hold || dut.hdmi_configured!==0) begin $display("tb_board_bringup FAIL diagnostic mode"); $finish; end
            before_led=led;
            $display("HDMI_NACK attempts=%0d configured=%b leds=%h",hd_bad,dut.hdmi_configured,led);
            hd_enable=1; wait(dut.hdmi_configured); repeat(8) @(negedge clk);
            $display("HDMI_ACK writes=%0d configured=%b leds=%h",hd_good,dut.hdmi_configured,led);
            if(hd_good!=49 || before_led[7]!==0 || led[7]!==1 || before_led[6:0]!==led[6:0] || (^led)===1'bx) begin $display("tb_board_bringup FAIL diagnostic comparison"); $finish; end
            // Releasing KEY2 after >= 2.5 s hold must unconditionally pull hdmi_rst_n low and re-run all 49 MS7210 writes.
            @(negedge clk); keys[2]=1;
            wait(hd_reset===0); wait(hd_reset===1);
            wait(dut.hdmi_configured); repeat(8) @(negedge clk);
            if(hd_good!=98) begin $display("tb_board_bringup FAIL HDMI hot-reinit writes=%0d",hd_good); $finish; end
        end
        if(capture_pins) begin
            view=test_case>=9 ? 0 : test_case>=7 ? 2 : 1;
            if(view!=0) button(0); if(view==2) button(0);
            options((test_case==10 || test_case==14) ? 4'b1010 : test_case==6 || test_case==8 ? 4'b1100 : 4'b1000);
            if(test_case==14) begin
                command(8'h20,0,0); command(8'hff,0,0);
                wait(dut.core.ov_x_start==0);
                if(dut.core.ov_x_end!==CW-1 || CW<=256) begin
                    $display("tb_board_bringup FAIL wide-overlap calibration"); $finish;
                end
            end
            repeat(PRE_CAP_VS) @(posedge vs);
            wf=$fopen("bringup_wire.hex","w"); hf=$fopen("bringup_screen.hex","w");
            if(!wf || !hf) begin $display("tb_board_bringup FAIL output file"); $finish; end
            dump_wire=1; capture_hdmi; repeat(4) @(posedge vs); dump_wire=0;
            $fclose(hf); $fclose(wf);
            $display("RAW case=%0d view=%0d key7=%b blend=%0d key6_samples=%0d seam_ready_samples=%0d narrow_samples=%0d active=%0d",
                test_case,view,dut.core.en_osd_vout,dut.core.blend_mode_vout,requested,ready_count,used_dp,coverage);
            if(dut.core.view_mode_vout!==view[1:0] || coverage!=PW*CH ||
               requested!=((test_case==10 || test_case==14) ? coverage : 0) ||
               ready_count!=(test_case==10 ? coverage : 0) ||
               used_dp!=(test_case==10 ? coverage : 0)) begin
                $display("tb_board_bringup FAIL DP request, readiness or use"); $finish;
            end
        end
        if({pol_l,pol_r,mul_l,mul_r,div_l,div_r,sys_l,sys_r}!==64'h20205a5a03033131) begin
            $display("tb_board_bringup FAIL unexpected SCCB registers %h %h %h %h %h %h",pol_l,pol_r,mul_l,mul_r,div_l,div_r); $finish;
        end
        if(run_veg_osd) wait(veg_osd_done);
        $display("tb_board_bringup PASS case=%0d",test_case); $finish;
    end
    initial begin #(CW==640 ? 400000000 : 45000000); $display("tb_board_bringup FAIL watchdog"); $finish; end
endmodule

module audit_veg_osd(input wire start,output reg done=0);
`ifdef FAST_SIM
    localparam integer PW_B=256, PH_B=120;
`else
    localparam integer PW_B=1024, PH_B=480;
`endif
    localparam integer CELL_WB=(PW_B>=1024) ? 112 : ((PW_B>=384) ? 48 : ((PW_B>=192) ? 24 : 16));
    localparam integer CELL_HB=(PH_B>=480)  ? 128 : ((PH_B>=120) ? 32 : ((PH_B>=36)  ? 12 : 4));
    localparam integer GX0_B=(PW_B-6*CELL_WB)/2, GY0_B=(PH_B-3*CELL_HB)/2;
    localparam integer BADGE_B=(CELL_WB>=64) && (CELL_HB>=32);
    reg clk=0,rst_n=0,vs=0,de=0,pano=0,en_osd=0;
    reg [1:0] view_mode=`VIEW_PANO;
    reg [1:0] cal_status=0;
    reg [35:0] veg_state=0;
    reg [125:0] veg_cov=0;
    reg [17:0] veg_valid=18'h3ffff;
    reg [1:0] veg_phase=0;
    reg veg_paused=0, veg_armed=0;
    reg [6:0] veg_period=0;
    reg [3:0] veg_samp=0;
    reg [4:0] veg_rc=0, veg_yc=0, veg_gc=0;
    reg [11:0] x=0,y=0;
    reg [9:0] py=0;
    reg [7:0] luma=0;
    wire [23:0] rgb;
    localparam [23:0] LEFT_RGB=24'h123456, RIGHT_RGB=24'habcdef;
    always begin
        wait(start && !done);
        #0.5 clk=~clk;
    end
    osd_overlay #(.PANO_W(PW_B),.PANO_H(PH_B)) dut(.clk_ctrl(clk),.rst_ctrl_n(rst_n),.clk_vout(clk),.rst_vout_n(rst_n),
        .en_osd(en_osd),.view_mode(view_mode),.blend_mode(2'd0),.en_color_comp(1'b0),.auto_status_vout(cal_status),
        .eth_link_up(1'b0),.cam_fps_val(8'd0),.pair_fps_val(8'd0),.out_fps_val(8'd0),
        .cam_sync_line_err(8'd0),.cam_sync_ok(1'b0),.stat_luma_diff(8'd0),
        .veg_cell_state(veg_state),.veg_cell_cov(veg_cov),.veg_cell_valid(veg_valid),
        .veg_phase(veg_phase),.veg_paused(veg_paused),.veg_base_armed(veg_armed),
        .veg_period(veg_period),.veg_sample_idx(veg_samp),
        .veg_red_cnt(veg_rc),.veg_yel_cnt(veg_yc),.veg_gry_cnt(veg_gc),
        .blend_vsync(vs),.blend_hsync(1'b0),.blend_de(de),.blend_x(x),.blend_y(y),
        .blend_in_pano(pano),.blend_pano_x(x[10:0]),.blend_pano_y(py),
        .blend_rgb({luma,luma,luma}),.blend_l_rgb(LEFT_RGB),.blend_r_rgb(RIGHT_RGB),
        .blend_valid_mask(1'b1),.blend_on_seam(1'b0),.blend_dp_used(1'b0),
        .osd_vsync(),.osd_hsync(),.osd_de(),.osd_rgb(rgb),.osd_l_rgb(),.osd_r_rgb(),
        .osd_valid_mask(),.osd_on_seam(),
        .opt_osd_seq(6'd0),.opt_osd_state(2'd0),.opt_telem_frame(64'd0));

    integer blanks=0;
    task blank;
        input [1:0] next_view;
        input next_osd;
        begin
            de=0; pano=0; view_mode=next_view; en_osd=next_osd;
            repeat(24) @(negedge clk);
            vs=1; blanks=blanks+1;
            repeat(24) @(negedge clk);
            vs=0;
        end
    endtask
    function [34:0] badge_face;
        input [7:0] letter;
        begin
            case(letter)
                "0": badge_face=35'h3a33ae62e;
                "1": badge_face=35'h11842108e;
                "2": badge_face=35'h3a211111f;
                "3": badge_face=35'h78217043e;
                "4": badge_face=35'h8ca97c42;
                "6": badge_face=35'h3a10f462e;
                "9": badge_face=35'h3a317842e;
                "A": badge_face=35'h3a31fc631;
                "B": badge_face=35'h7a31f463e;
                "C": badge_face=35'h3e108420f;
                "D": badge_face=35'h7a318c63e;
                "E": badge_face=35'h7e10f421f;
                "F": badge_face=35'h7e10f4210;
                "G": badge_face=35'h3e10bc62f;
                "I": badge_face=35'h38842108e;
                "K": badge_face=35'h4654c5251;
                "L": badge_face=35'h42108421f;
                "M": badge_face=35'h4775ac631;
                "N": badge_face=35'h4739ace71;
                "O": badge_face=35'h3a318c62e;
                "P": badge_face=35'h7a31f4210;
                "R": badge_face=35'h7a31f5251;
                "S": badge_face=35'h3e107043e;
                "U": badge_face=35'h46318c62e;
                "V": badge_face=35'h46318c544;
                "Y": badge_face=35'h462a21084;
                "?": badge_face=35'h3a2221004;
                default: badge_face=0;
            endcase
        end
    endfunction
    task check_text;
        input [8*12-1:0] badge;
        input integer cell0,y0,chars;
        input [23:0] background;
        integer cell_num,glyph_x,glyph_y;
        reg [34:0] face;
        reg [23:0] expected;
        begin
            de=1; pano=0;
            for(cell_num=0;cell_num<chars;cell_num=cell_num+1) begin
                face=badge_face(badge[(chars-1-cell_num)*8+:8]);
                for(glyph_y=0;glyph_y<16;glyph_y=glyph_y+1) begin
                    y=y0+glyph_y;
                    for(glyph_x=0;glyph_x<8;glyph_x=glyph_x+1) begin
                        x=(cell0+cell_num)*8+glyph_x;
                        expected=background;
                        if(glyph_x>=1 && glyph_x<=5 && glyph_y<14)
                            if(face[(6-glyph_y/2)*5+5-glyph_x]) expected=24'hffffff;
                        @(negedge clk);
                        if(rgb!==expected) begin
                            $display("tb_board_bringup FAIL badge '%s' blank=%0d x=%0d y=%0d got=%h expected=%h",
                                badge,blanks,x,y,rgb,expected); $finish;
                        end
                    end
                end
            end
            de=0;
        end
    endtask
    task check_cal;
        input [63:0] badge;
        begin check_text(badge,60,528+16,8,24'h203948); end
    endtask
    // The pixel mux now reads precomputed frame digits. Cover every legal
    // percentage on all 18 cells, including the special 100% encoding.
    task check_coverage_digits;
        integer first, id, value;
        reg [7:0] expected;
        begin
            for(first=0;first<=100;first=first+1) begin
                for(id=0;id<18;id=id+1)
                    veg_cov[7*id+:7]=(first+id)%101;
                blank(`VIEW_PANO,1);
                veg_cov=0;
                @(negedge clk);
                for(id=0;id<18;id=id+1) begin
                    value=(first+id)%101;
                    expected=(value/10)*16+(value%10);
                    if(dut.veg_digits_r[8*id+:8]!==expected) begin
                        $display("tb_board_bringup FAIL coverage digit cell=%0d percent=%0d",id,value);
                        $finish;
                    end
                end
            end
        end
    endtask
    task check_top_demo;
        input [8*12-1:0] text12;
        begin check_text(text12,70,16,12,24'h153148); end
    endtask
    task check_bot_veg;
        input [8*11-1:0] text11;
        begin check_text(text11,70,528+16,11,24'h203948); end
    endtask
    task sweep_grid;
        input [7:0] base_luma;
        integer row,col,cc,cr,lx,ly,cidx,bw;
        reg [1:0] st;
        reg [23:0] expected;
        reg check_pixel;
        begin
            luma=base_luma;
            de=1; pano=1;
            for(row=0;row<PH_B;row=row+1) begin
                py=row; y=48+row;
                for(col=0;col<PW_B;col=col+1) begin
                    x=col;
                    check_pixel=1;
                    if(view_mode==`VIEW_LEFT) expected=LEFT_RGB;
                    else if(view_mode==`VIEW_RIGHT) expected=RIGHT_RGB;
                    else if(!en_osd) expected={base_luma,base_luma,base_luma};
                    else if(col>=GX0_B && col<GX0_B+6*CELL_WB && row>=GY0_B && row<GY0_B+3*CELL_HB) begin
                        cc=(col-GX0_B)/CELL_WB; cr=(row-GY0_B)/CELL_HB;
                        lx=(col-GX0_B)-cc*CELL_WB; ly=(row-GY0_B)-cr*CELL_HB;
                        cidx=cr*6+cc;
                        st=veg_state[cidx*2 +: 2];
                        bw=(st==2'd0) ? 1 : (CELL_WB>=64 ? 3 : 1);
                        if(lx<bw || lx>=CELL_WB-bw || ly<bw || ly>=CELL_HB-bw) begin
                            case(st)
                                2'd1: expected=24'hffce38;
                                2'd2: expected=24'hff3838;
                                2'd3: expected=24'h9098a0;
                                default: expected=24'h38ed88;
                            endcase
                        end else if(BADGE_B && lx>=4 && lx<=59 && ly>=4 && ly<=19) begin
                            check_pixel=0;
                        end else begin
                            expected={base_luma,base_luma,base_luma};
                        end
                    end else begin
                        expected={base_luma,base_luma,base_luma};
                    end
                    @(negedge clk);
                    if(check_pixel && rgb!==expected) begin
                        $display("tb_board_bringup FAIL veg_osd blank=%0d view=%0d osd=%b x=%0d py=%0d got=%h expected=%h",
                            blanks,view_mode,en_osd,x,py,rgb,expected); $finish;
                    end
                end
            end
            de=0; pano=0;
        end
    endtask
    initial begin
        wait(start); repeat(4) @(negedge clk); rst_n=1;
        blank(`VIEW_LEFT,0); check_cal("        ");
        cal_status=1; check_cal("        "); blank(`VIEW_LEFT,0); check_cal("CAL RUN ");
        cal_status=2; check_cal("CAL RUN "); blank(`VIEW_LEFT,0); check_cal("CAL OK  ");
        cal_status=3; blank(`VIEW_PANO,0); check_cal("CAL FAIL");
        cal_status=0; blank(`VIEW_PANO,0); check_cal("        ");
        $display("CAL OSD idle/run/ok/err, bottom-bar pixels and frame boundary PASS");

        // Top DEMO + bottom VEG / BASE? KEY6 + 4 cell states
        veg_phase=2'd0; veg_paused=0; veg_armed=0;
        blank(`VIEW_PANO,1); check_top_demo("DEMO LIVE   "); check_bot_veg("R00 Y00 G00"); sweep_grid(8'd70);

        veg_phase=2'd3;
        blank(`VIEW_PANO,1); check_top_demo("DEMO REBASE ");
        check_coverage_digits;

        veg_phase=2'd1; veg_samp=4'd4; veg_armed=1;
        blank(`VIEW_PANO,1); check_top_demo("DEMO BASE S4"); check_bot_veg("BASE? KEY6 ");

        // Period 03, sample 9, B4(9)=RED(2), C5(16)=YEL(1), C2(13)=GRY(3), others=GRN(0)
        veg_phase=2'd2; veg_period=7'd3; veg_samp=4'd9; veg_armed=0;
        veg_state[19:18]=2'd2; veg_state[33:32]=2'd1; veg_state[27:26]=2'd3;
        veg_valid[13]=1'b0; veg_cov[9*7 +: 7]=7'd22; veg_cov[16*7 +: 7]=7'd42;
        veg_rc=5'd1; veg_yc=5'd1; veg_gc=5'd1;
        blank(`VIEW_PANO,1); check_top_demo("DEMO P03 9S "); check_bot_veg("R01 Y01 G01"); sweep_grid(8'd64);

        veg_paused=1;
        blank(`VIEW_LEFT,1);  check_top_demo("DEMO PAUSE  "); sweep_grid(8'd64);
        blank(`VIEW_RIGHT,1); check_top_demo("DEMO PAUSE  "); sweep_grid(8'd64);
        blank(`VIEW_PANO,0);  sweep_grid(8'd80);
        $display("VEG_OSD DEMO states, bottom counts, 3x6 grid borders and raw-eye bypass PASS");
        done=1;
    end
endmodule

// Passive decoder of the on-wire SCCB device address, sub-address and data.
module audit_snoop(input wire scl,sda,reset_n,output reg [7:0] polarity,multiplier,prediv,sysdiv);
    integer byte_no,bit_no;
    reg [31:0] data;
    reg all_ack;
    initial forever begin
        @(negedge sda);
        if(scl && reset_n) begin
            all_ack=1;
            for(byte_no=0;byte_no<4;byte_no=byte_no+1) begin
                for(bit_no=0;bit_no<8;bit_no=bit_no+1) begin @(posedge scl); data={data[30:0],sda}; end
                @(posedge scl); if(sda!==0) all_ack=0;
            end
            if(all_ack && data[31:24]==8'h78) case(data[23:8])
                16'h4740:polarity=data[7:0];
                16'h3035:sysdiv=data[7:0];
                16'h3036:multiplier=data[7:0];
                16'h3037:prediv=data[7:0];
                default: begin end
            endcase
        end
    end
endmodule

`timescale 1ns/1ps
module tb_veg_osd;
    wire done;
    audit_veg_osd dut(1'b1,done);
    initial begin
        wait(done);
        $display("tb_veg_osd PASS");
        $finish;
    end
endmodule

`timescale 1ns/1ps
module tb_vga_polarity;
`ifdef FAST_SIM
    localparam [3:0] SKIP_F=4'd1;
    localparam integer TOTAL_F=3, OBS_F=2;
`else
    localparam [3:0] SKIP_F=4'd8;
    localparam integer TOTAL_F=10, OBS_F=9;
`endif
    reg pc=0,rst_n=0,init_done=0,blank_sync=0,href=0;
    reg [7:0] data=0;
    always #10.417 pc=~pc;
    wire good_v,bad_v,good_eof,bad_eof,gd,bd;
    wire [15:0] good_rgb,bad_rgb;
    wire [9:0] good_x,good_y,bad_x,bad_y;
    dvp_rx_channel #(.SKIP_FRAMES(SKIP_F)) good(.cam_pclk(pc),.rst_cam_n(rst_n),.cam_init_done(init_done),
        .cam_vsync(blank_sync),.cam_href(href),.cam_data(data),.rx_pix_valid(good_v),
        .rx_pix_rgb565(good_rgb),.rx_pix_col(good_x),.rx_pix_row(good_y),
        .rx_frame_sof(),.rx_frame_eof(good_eof),.rx_drop_err(gd),.frame_vsync());
    dvp_rx_channel #(.SKIP_FRAMES(SKIP_F)) inverted(.cam_pclk(pc),.rst_cam_n(rst_n),.cam_init_done(init_done),
        .cam_vsync(!blank_sync),.cam_href(href),.cam_data(data),.rx_pix_valid(bad_v),
        .rx_pix_rgb565(bad_rgb),.rx_pix_col(bad_x),.rx_pix_row(bad_y),
        .rx_frame_sof(),.rx_frame_eof(bad_eof),.rx_drop_err(bd),.frame_vsync());
    integer frame,row,col,passed=0,reversed=0,valid_bytes=0,eof_a=0,eof_b=0;
    reg observing=0;
    always @(posedge pc) if(observing) begin
        if(href) valid_bytes=valid_bytes+1;
        if(good_v) begin
            if((good_y*640+good_x)!=passed || good_rgb!=={good_y[7:0],good_x[7:0]}) begin
                $display("tb_board_bringup FAIL VGA coordinate or RGB565"); $finish;
            end
            passed=passed+1;
        end
        if(bad_v) begin
            if ((bad_y*640+bad_x)!=reversed || bad_rgb!=={bad_y[7:0],bad_x[7:0]}) begin
                $display("tb_vga_polarity FAIL inverted coordinate or RGB565"); $finish;
            end
            reversed=reversed+1;
        end
        if(good_eof) eof_a=eof_a+1;
        if(bad_eof) eof_b=eof_b+1;
    end
    initial begin
        repeat(5) @(negedge pc); rst_n=1; init_done=1; repeat(5) @(negedge pc);
        // 500 physical lines of 1,600 byte clocks. VSYNC lies in vertical blank.
        for(frame=0;frame<TOTAL_F;frame=frame+1) begin
            blank_sync=1; repeat(1600) @(negedge pc); blank_sync=0;
            if(frame==OBS_F) observing=1;
            repeat(19*1600) @(negedge pc);
            for(row=0;row<480;row=row+1) begin
                for(col=0;col<640;col=col+1) begin
                    href=1; data=row[7:0]; @(negedge pc); data=col[7:0]; @(negedge pc);
                end
                href=0; repeat(320) @(negedge pc);
            end
        end
        blank_sync=1; repeat(5) @(negedge pc);
        $display("FULL_VGA bytes=%0d high_pixels=%0d inverted_pixels=%0d high_EOF=%0d inverted_EOF=%0d",valid_bytes,passed,reversed,eof_a,eof_b);
        if(valid_bytes!=614400 || passed!=307200 || reversed!=307200 || eof_a!=1 || eof_b!=1) begin
            $display("tb_board_bringup FAIL full VGA result"); $finish;
        end
        $display("tb_vga_polarity PASS"); $finish;
    end
endmodule
