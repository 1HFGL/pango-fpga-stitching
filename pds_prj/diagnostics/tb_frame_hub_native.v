`timescale 1ps/1ps
// Exercise the production capture, FIFO, page allocator and native bus bridge.
module tb_frame_hub_native #(parameter ROW_SWEEP=0);
    localparam W=ROW_SWEEP ? 16 : 640, H=ROW_SWEEP ? 480 : 4;
    localparam LINE_CLOCKS=ROW_SWEEP ? 96 : 1600;
    reg refclk=0, reset_n=0, cam_clock=0;
    always #10000 refclk=~refclk;
    always #10417 cam_clock=~cam_clock;
    wire [1:0] pclk,cam_reset;
    assign pclk[0]=cam_clock;
    assign #1250 pclk[1]=cam_clock;
    wire ref_global,phy_reset,phy_gate,shared_ck,shared_lock,ui_in,ui,video;
    wire ui_reset,video_reset,calibrated,hub_ready;
    sys_clk_rst clocks(.clk_50m(ref_global),.sys_rst_n(reset_n),.cam_l_pclk(pclk[0]),.cam_r_pclk(pclk[1]),
        .clk_ddr_ui_in(ui_in),.ddr_init_done(hub_ready),.phy_pll_reset(phy_reset),.phy_ioclk_gate(phy_gate),
        .shared_ioclk(shared_ck),.shared_locked(shared_lock),.clk_ddr_ui(ui),.clk_vout(video),
        .rst_vout_n(video_reset),.rst_ddr_n(ui_reset),.rst_caml_n(cam_reset[0]),.rst_camr_n(cam_reset[1]),
        .clk_eth_tx(),.clk_eth_tx90(),.clk_ctrl(),.cam_l_xclk(),.cam_r_xclk(),.pll_locked(),.rst_ctrl_n(),
        .cam_rst_n_sync(),.cam_pwdn_sync());
    always @(posedge calibrated) $display("FH_CALIBRATED ps=%0t",$time);

    reg [1:0] vs=0,href=0,req=0;
    reg [7:0] cam_data [0:1];
    reg [9:0] req_row [0:1];
    reg scan=0;
    wire [1:0] valid,sof,eof,drop,ack,pf_valid,done;
    wire [15:0] pixel[0:1],pf_pixel[0:1];
    wire [9:0] column[0:1],row[0:1],pf_col[0:1],pf_row[0:1];
    genvar eye;
    generate for(eye=0;eye<2;eye=eye+1) begin : camera
        dvp_rx_channel #(.CAM_W(W),.CAM_H(H),.SKIP_FRAMES(0)) rx(
            .cam_pclk(pclk[eye]),.rst_cam_n(cam_reset[eye]),.cam_init_done(hub_ready),
            .cam_vsync(vs[eye]),.cam_href(href[eye]),.cam_data(cam_data[eye]),
            .rx_pix_valid(valid[eye]),.rx_pix_rgb565(pixel[eye]),.rx_pix_col(column[eye]),
            .rx_pix_row(row[eye]),.rx_frame_sof(sof[eye]),.rx_frame_eof(eof[eye]),.rx_drop_err(drop[eye]),.frame_vsync());
    end endgenerate
    wire [27:0] wa,ra;
    // A fault here is downstream of the frame hub and its address checker.
    // DDR UI addresses count 32-bit words. Image row bit 8 is UI bit 17.
    reg alias_row=0;
    wire [27:0] memory_wa=alias_row ? (wa & 28'hffdffff) : wa;
    wire [27:0] memory_ra=alias_row ? (ra & 28'hffdffff) : ra;
    wire [3:0] wl,rl;
    wire awv,awr,wr,wlast,arv,arr,rv,rlast;
    wire [255:0] wd,rd;
    wire [31:0] strobes;
    reg corrupt=0,flipped=0,left_read=0;
    always @(posedge ui) if(arv && arr) left_read<=(ra>>20)<3;
    wire returning_left=(arv && arr) ? (ra>>20)<3 : left_read;
    wire inject=corrupt && !flipped && rv && returning_left;
    always @(posedge ui) if(inject) begin
        flipped<=1;
        $display("FH_INJECT native_read_bit=0 ps=%0t",$time);
    end
    ddr3_frame_hub #(.CAM_W(W),.CAM_H(H)) hub(
        .clk_ctrl(ref_global),.rst_ctrl_n(reset_n),.pair_commit(),.disp_new_frame(),.disp_fresh_toggle(),.pair_fps_val(),.out_fps_val(),
        .clk_ddr_ui(ui),.rst_ddr_n(ui_reset),.clk_vout(video),.rst_vout_n(video_reset),
        .cam_l_pclk(pclk[0]),.rst_caml_n(cam_reset[0]),.cam_r_pclk(pclk[1]),.rst_camr_n(cam_reset[1]),
        .rx_l_pix_valid(valid[0]),.rx_l_pix_rgb565(pixel[0]),.rx_l_pix_col(column[0]),.rx_l_pix_row(row[0]),
        .rx_l_frame_sof(sof[0]),.rx_l_frame_eof(eof[0]),.rx_r_pix_valid(valid[1]),.rx_r_pix_rgb565(pixel[1]),
        .rx_r_pix_col(column[1]),.rx_r_pix_row(row[1]),.rx_r_frame_sof(sof[1]),.rx_r_frame_eof(eof[1]),
        .scan_frame_sof(scan),.pf_l_req(req[0]),.pf_l_row_idx(req_row[0]),.pf_l_ack(ack[0]),
        .pf_l_pix_valid(pf_valid[0]),.pf_l_pix_rgb565(pf_pixel[0]),.pf_l_pix_col(pf_col[0]),
        .pf_l_pix_row(pf_row[0]),.pf_l_row_done(done[0]),.pf_r_req(req[1]),.pf_r_row_idx(req_row[1]),
        .pf_r_ack(ack[1]),.pf_r_pix_valid(pf_valid[1]),.pf_r_pix_rgb565(pf_pixel[1]),
        .pf_r_pix_col(pf_col[1]),.pf_r_pix_row(pf_row[1]),.pf_r_row_done(done[1]),.ddr_calibrated(calibrated),
        .ui_awaddr(wa),.ui_awlen(wl),.ui_awvalid(awv),.ui_awready(awr),.ui_wdata(wd),.ui_wstrb(strobes),
        .ui_wready(wr),.ui_wlast(wlast),.ui_araddr(ra),.ui_arlen(rl),.ui_arvalid(arv),.ui_arready(arr),
        .ui_rdata(rd^{255'd0,inject}),.ui_rvalid(rv),.ui_rlast(rlast),.ddr_init_done(hub_ready));
`ifdef SIM
    assign ref_global=refclk;
    assign phy_reset=!reset_n;
    assign phy_gate=reset_n;
    stitch_ddr3_sim #(W,H) memory(.resetn(reset_n),.ddrphy_clkin(ui_in),.calibrated(calibrated),
        .ui_awaddr(memory_wa),.ui_awlen(wl),.ui_awvalid(awv),.ui_awready(awr),.ui_wdata(wd),.ui_wstrb(strobes),
        .ui_wready(wr),.ui_wlast(wlast),.ui_araddr(memory_ra),.ui_arlen(rl),.ui_arvalid(arv),.ui_arready(arr),
        .ui_rdata(rd),.ui_rvalid(rv),.ui_rlast(rlast));
`else
    reg grs_n=0;
    initial #5000 grs_n=1;
    GTP_GRS GRS_INST(.GRS_N(grs_n));
    wire mr,ck,ck_n,cke,cs,ras,cas,we,odt;
    wire [14:0] a;
    wire [2:0] ba;
    wire [3:0] dm,dqs,dqs_n;
    wire [31:0] dq;
    DDR3_50H phy(.ref_clk(refclk),.ref50_global(ref_global),.resetn(reset_n),.ddr_init_done(calibrated),
        .ddrphy_clkin(ui_in),.phy_pll_reset(phy_reset),.phy_ioclk_gate(phy_gate),.shared_ioclk(shared_ck),
        .shared_locked(shared_lock),.axi_awaddr(memory_wa),.axi_awuser_ap(1'b0),.axi_awuser_id(4'd0),.axi_awlen(wl),
        .axi_awready(awr),.axi_awvalid(awv),.axi_wdata(wd),.axi_wstrb(strobes),.axi_wready(wr),
        .axi_wusero_last(wlast),.axi_araddr(memory_ra),.axi_aruser_ap(1'b0),.axi_aruser_id(4'd0),.axi_arlen(rl),
        .axi_arready(arr),.axi_arvalid(arv),.axi_rdata(rd),.axi_rlast(rlast),.axi_rvalid(rv),
        .apb_clk(1'b0),.apb_rst_n(1'b1),.apb_sel(1'b0),.apb_enable(1'b0),.apb_addr(8'd0),
        .apb_write(1'b0),.apb_wdata(16'd0),.force_ck_dly_en(1'b0),.force_ck_dly_set_bin(8'h05),
        .init_read_clk_ctrl(2'b00),.init_slip_step(4'd0),.force_read_clk_ctrl(1'b0),
        .ddrphy_gate_update_en(1'b0),.rd_fake_stop(1'b0),
        .pll_lock(),.axi_wusero_id(),.axi_rid(),.apb_ready(),.apb_rdata(),.apb_int(),.debug_data(),
        .debug_slice_state(),.debug_calib_ctrl(),.ck_dly_set_bin(),.dll_step(),.dll_lock(),.update_com_val_err_flag(),
        .mem_rst_n(mr),.mem_ck(ck),.mem_ck_n(ck_n),.mem_cke(cke),.mem_cs_n(cs),.mem_ras_n(ras),
        .mem_cas_n(cas),.mem_we_n(we),.mem_odt(odt),.mem_a(a),.mem_ba(ba),.mem_dqs(dqs),.mem_dqs_n(dqs_n),
        .mem_dq(dq),.mem_dm(dm));
    generate for(eye=0;eye<2;eye=eye+1) begin : chips
        wire dck,dck_n;
        assign #(50*(eye+1)) dck=ck;
        assign #(50*(eye+1)) dck_n=ck_n;
        ddr3 mem_core(.rst_n(mr),.ck(dck),.ck_n(dck_n),.cke(cke),.cs_n(cs),.ras_n(ras),.cas_n(cas),
            .we_n(we),.dm_tdqs(dm[2*eye+:2]),.ba(ba),.addr({1'b0,a}),.dq(dq[16*eye+:16]),
            .dqs(dqs[2*eye+:2]),.dqs_n(dqs_n[2*eye+:2]),.tdqs_n(),.odt(odt));
        integer writes=0,reads=0,refreshes=0;
        always @(posedge dck) if(hub_ready && mr && cke && !cs)
            case({ras,cas,we})
                3'b100: writes=writes+1;
                3'b101: reads=reads+1;
                3'b001: refreshes=refreshes+1;
                default: begin end
            endcase
    end endgenerate
    initial $display("FH_WAITS cycles_200us=%0d cycles_500us=%0d",phy.T200US,phy.T500US);
`endif

    task fail;
        input [8*72-1:0] reason;
        begin $display("FH_FAIL %0s ps=%0t",reason,$time); $finish; end
    endtask
    function [15:0] pattern;
        input side; input integer tag,y,x;
        begin
            if(ROW_SWEEP) pattern={side,tag[1:0],y[8:0],x[3:0]} ^ 16'h96a5;
            else pattern={side,tag[2:0],y[1:0],x[9:0]} ^ 16'h96a5;
        end
    endfunction

    // The address functions have no frame-height state. Exercise every legal
    // production row, including the high row bits absent from the four-row DVP run.
    task check_vga_addresses;
        integer slot_index,bank_index,row_index,word_index,words,full_bursts,tail_bursts;
        reg [27:0] actual_address,expected_address;
        reg [6:0] actual_beats,expected_beats;
        begin
            words=0; full_bursts=0; tail_bursts=0;
            for(slot_index=0;slot_index<6;slot_index=slot_index+1) begin
                bank_index=slot_index%3;
                for(row_index=0;row_index<480;row_index=row_index+1) begin
                    for(word_index=0;word_index<160;word_index=word_index+1) begin
                        expected_address=slot_index*4194304 + row_index*2048 + word_index*8;
                        actual_address=hub.address(slot_index>=3,bank_index[1:0],row_index[9:0],word_index[8:0]);
                        if(actual_address!==expected_address) begin
                            $display("FH_FAIL map slot=%0d row=%0d word=%0d expected=%h got=%h",
                                     slot_index,row_index,word_index,expected_address,actual_address);
                            $finish;
                        end
                        words=words+1;
                        if(word_index%64==0) begin
                            expected_beats=word_index==128 ? 7'd32 : 7'd64;
                            actual_beats=hub.beats(word_index[8:0]);
                            if(actual_beats!==expected_beats) fail("incorrect VGA burst length");
                            if(actual_beats==64) full_bursts=full_bursts+1;
                            else tail_bursts=tail_bursts+1;
                        end
                    end
                end
            end
            $display("FH_MAP slots=6 rows_per_slot=480 words64=%0d bursts64=%0d bursts32=%0d last_word=%h",
                     words,full_bursts,tail_bursts,actual_address);
        end
    endtask

    task automatic mark;
        input integer side;
        begin
            @(negedge pclk[side]); vs[side]=1;
            repeat(4) @(negedge pclk[side]); vs[side]=0;
            repeat(8) @(negedge pclk[side]);
        end
    endtask
    task automatic drive_eye;
        input integer side,tag;
        input bad_right;
        integer x,y;
        reg [15:0] pix;
        begin
            @(negedge pclk[side]);
            for(y=0;y<H;y=y+1) begin
                for(x=0;x<W;x=x+1) begin
                    pix=pattern(side!=0,tag,y,x);
                    href[side]=!(bad_right && side==1 && y==H-1 && x==W-1);
                    cam_data[side]=pix[15:8]; @(negedge pclk[side]);
                    cam_data[side]=pix[7:0]; @(negedge pclk[side]);
                end
                href[side]=0;
                repeat(LINE_CLOCKS-2*W) @(negedge pclk[side]);
            end
            mark(side);
        end
    endtask
    integer source_tag=0,checked_pixels=0,commits=0,rejects=0;
    reg capturing=0,fetching=0,saw_right_drop=0;
    always @(posedge drop[1]) saw_right_drop=1;
    always @(posedge drop[0]) fail("unexpected left frame drop");
    task send_pair;
        input integer tag; input bad;
        begin
            source_tag=tag; capturing=1;
            fork drive_eye(0,tag,bad); drive_eye(1,tag,bad); join
            capturing=0;
        end
    endtask
    reg [1:0] previous_write_bank,published_bank;
    always @(posedge ui) if(ui_reset && hub.ws==hub.SELECT_WRITE && hub.mark_l && hub.mark_r) begin
        previous_write_bank=hub.wr_bank;
        #1;
        if(previous_write_bank!=hub.wr_bank) begin
            commits=commits+1; published_bank=hub.latest_bank;
            $display("FH_PUBLISH tag=%0d bank=%0d ps=%0t",source_tag,published_bank,$time);
        end else begin
            rejects=rejects+1; $display("FH_REJECT tag=%0d ps=%0t",source_tag,$time);
        end
    end
    task scan_page;
        begin
            @(negedge video); scan=1; @(negedge video); scan=0;
            wait(hub.page_ready && hub.rd_bank==published_bank);
        end
    endtask
    time max_row_ps=0;
    task automatic fetch_row;
        input integer side,tag,y;
        integer x;
        reg [15:0] expected;
        time granted;
        begin
            @(negedge video); req_row[side]=y; req[side]=1;
            @(negedge video); while(ack[side]!==1'b1) @(negedge video);
            granted=$time; req[side]=0; x=0;
            while(x<W) begin
                @(negedge video);
                if(pf_valid[side]) begin
                    expected=pattern(side!=0,tag,y,x);
                    if(pf_pixel[side]!==expected || pf_col[side]!==x[9:0] ||
                       pf_row[side]!==y[9:0] || done[side] !== (x==W-1)) begin
                        $display("FH_FAIL pixel eye=%0d tag=%0d row=%0d col=%0d expected=%h got=%h reported=%0d,%0d done=%b ps=%0t",
                                 side,tag,y,x,expected,pf_pixel[side],pf_row[side],pf_col[side],done[side],$time);
                        $finish;
                    end
                    checked_pixels=checked_pixels+1; x=x+1;
                end else if(done[side]) fail("row done without valid pixel");
            end
            if($time-granted>max_row_ps) max_row_ps=$time-granted;
        end
    endtask
    task fetch_pair;
        input integer tag,first,rows;
        integer y;
        begin
            fetching=1;
            for(y=first;y<first+rows;y=y+1) begin
                fork fetch_row(0,tag,y); fetch_row(1,tag,y); join
            end
            fetching=0;
        end
    endtask

    // Native addresses count 32-bit words. Decode them independently of the hub.
    task automatic check_address;
        input [27:0] addr; input [3:0] len;
        begin
            if ((^{addr,len})===1'bx || (addr>>20)>=6 || addr[19:9]>=H)
                fail("native frame slot or row stride");
            if (ROW_SWEEP) begin
                if(addr[8:0]!=0 || len!=0) fail("row sweep native column or burst length");
            end else if(!((addr[8:0]==0 || addr[8:0]==128) && len==15 || addr[8:0]==256 && len==7))
                fail("native column or burst length");
        end
    endtask
    reg [5:0] write_slots=0,read_slots=0;
    integer aw16=0,aw8=0,ar16=0,ar8=0,wbeats=0,rbeats=0,overlap_aw=0,overlap_ar=0;
    integer aw1=0,ar1=0;
    integer wpending=0,rpending=0,wcursor=0,slot,yaddr,xaddr,lane;
    integer ui_cycle=0,wstart=0,rstart=0,max_wfirst=0,max_rfirst=0,max_wlast=0,max_rlast=0;
    reg first_w,first_r;
    reg [31:0] wanted_strobes;
    always @(posedge ui) if(ui_reset && hub_ready) begin
        ui_cycle=ui_cycle+1;
        if(awv && awr) begin
            check_address(wa,wl); slot=wa>>20;
            if(wpending!=0 || (hub.have_read && slot%3==hub.rd_bank)) fail("overlapping write or write to displayed bank");
            write_slots[slot]=1; wcursor=wa; wpending=wl+1;
            wstart=ui_cycle; first_w=1;
            if(wl==15) aw16=aw16+1; else if(wl==7) aw8=aw8+1; else aw1=aw1+1;
            if(fetching) overlap_aw=overlap_aw+1;
        end
        if(wr && wpending>0) begin
            if(first_w && ui_cycle-wstart>max_wfirst) max_wfirst=ui_cycle-wstart;
            if(wlast && ui_cycle-wstart>max_wlast) max_wlast=ui_cycle-wstart;
            first_w=0;
            slot=wcursor>>20; yaddr=(wcursor>>9)&2047; xaddr=(wcursor&511)*2;
            wanted_strobes=(!ROW_SWEEP && source_tag==3 && slot>=3 && yaddr==H-1 && xaddr==W-16) ? 32'h00ffffff : 32'hffffffff;
            if(wlast!==(wpending==1) || strobes!==wanted_strobes) fail("native WLAST or byte enables");
            for(lane=0;lane<16;lane=lane+1)
                if(strobes[2*lane] && wd[16*lane+:16]!==pattern(slot>=3,source_tag,yaddr,xaddr+lane))
                    fail("native write pixel disagrees with physical slot address");
            wcursor=wcursor+8; wpending=wpending-1; wbeats=wbeats+1;
        end
        if(arv && arr) begin
            check_address(ra,rl); slot=ra>>20;
            if(rpending!=0 || !hub.have_read || slot%3!=hub.rd_bank) fail("read from unpinned bank");
            read_slots[slot]=1; rpending=rl+1;
            rstart=ui_cycle; first_r=1;
            if(rl==15) ar16=ar16+1; else if(rl==7) ar8=ar8+1; else ar1=ar1+1;
            if(capturing) overlap_ar=overlap_ar+1;
        end
        if(rv) begin
            if(rpending<1 || rlast!==(rpending==1) || (^rd)===1'bx) fail("native RLAST or unknown read data");
            if(first_r && ui_cycle-rstart>max_rfirst) max_rfirst=ui_cycle-rstart;
            if(rlast && ui_cycle-rstart>max_rlast) max_rlast=ui_cycle-rstart;
            first_r=0;
            rpending=rpending-1; rbeats=rbeats+1;
        end
    end

    initial begin
        if(ROW_SWEEP) begin
            alias_row=$test$plusargs("FH_ALIAS_ROW8");
            $display("FH_SWEEP rows=%0d columns=%0d line_clocks=%0d alias=%0d",H,W,LINE_CLOCKS,alias_row);
        end else check_vga_addresses;
        corrupt=$test$plusargs("FH_FLIP_READ");
        cam_data[0]=0;cam_data[1]=0;req_row[0]=0;req_row[1]=0;
        #120000;reset_n=1;
        wait(hub_ready && (&cam_reset)); repeat(12) @(negedge pclk[0]);
        $display("FH_READY ps=%0t",$time);
        fork mark(0); mark(1); join
        send_pair(1,0); wait(commits==1); scan_page;
        fork send_pair(2,0); fetch_pair(1,0,H); join
        wait(commits==2);
        if(ROW_SWEEP) begin
            scan_page;
            fork send_pair(3,0); fetch_pair(2,0,H); join
            wait(commits==3); scan_page; fetch_pair(3,0,H);
            if(commits!=3 || rejects!=0 || saw_right_drop || checked_pixels!=6*H*W ||
               aw1!=6*H || ar1!=6*H || aw16+aw8+ar16+ar8!=0) fail("incomplete 480-row sweep");
        end else begin
            fetch_pair(1,H-1,1); scan_page;
            fork send_pair(3,1); fetch_pair(2,0,H); join
            wait(rejects==1); scan_page; fetch_pair(2,0,1);
            fork send_pair(4,0); fetch_pair(2,0,H); join
            wait(commits==3); scan_page;
            fork send_pair(5,0); fetch_pair(4,0,H); join
            wait(commits==4); scan_page; fetch_pair(5,0,H);
            if(commits!=4 || rejects!=1 || !saw_right_drop || checked_pixels!=2*W*(5*H+2) ||
               aw16!=5*2*H*2 || aw8!=5*2*H || ar16!=2*(5*H+2)*2 || ar8!=2*(5*H+2) || aw1+ar1!=0)
                fail("incomplete VGA burst or bad-pair coverage");
        end
        repeat(80) @(posedge ui);
        if(write_slots!=6'h3f || read_slots!=6'h3f || overlap_aw==0 || overlap_ar==0 ||
           wbeats!=16*aw16+8*aw8+aw1 || rbeats!=16*ar16+8*ar8+ar1 || wpending!=0 || rpending!=0)
            fail("incomplete slot, burst, data or concurrency coverage");
`ifndef SIM
        if(chips[0].writes==0 || chips[0].reads==0 || chips[0].refreshes==0 ||
           chips[1].writes!=chips[0].writes || chips[1].reads!=chips[0].reads ||
           chips[1].refreshes!=chips[0].refreshes) fail("DDR3 pin command coverage");
        $display("FH_PINS per_chip_write=%0d per_chip_read=%0d per_chip_ref=%0d",chips[0].writes,chips[0].reads,chips[0].refreshes);
`endif
        $display("FH_LATENCY max_aw_first=%0d max_aw_last=%0d max_ar_first=%0d max_ar_last=%0d max_line_ps=%0d",
                 max_wfirst,max_wlast,max_rfirst,max_rlast,max_row_ps);
        $display("FH_PASS pixels=%0d commits=%0d rejected=%0d write_slots=%h read_slots=%h aw16=%0d aw8=%0d ar16=%0d ar8=%0d wbeats=%0d rbeats=%0d overlap_aw=%0d overlap_ar=%0d",
                 checked_pixels,commits,rejects,write_slots,read_slots,aw16,aw8,ar16,ar8,wbeats,rbeats,overlap_aw,overlap_ar);
        $finish;
    end
    initial begin
        #(ROW_SWEEP ? 64'd12000000000 : 64'd4000000000);
        $display("FH_FAIL watchdog tag=%0d calibrated=%b ready=%b commits=%0d rejected=%0d pixels=%0d ws=%0d rs=%0d",
                 source_tag,calibrated,hub_ready,commits,rejects,checked_pixels,hub.ws,hub.rs); $finish;
    end
endmodule
