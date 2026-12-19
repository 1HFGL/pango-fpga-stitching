`timescale 1ns/1ps
`include "stitch_params.vh"
// Frame-boundary regressions. Real project RTL, accelerated time and synthetic camera sources.
// The camera memories are constant. Green occupies the first 100 columns of the left eye.
// Raw KEY6/KEY7 levels here are already debounced as at the board_hmi_ctrl sw input.
module veg_frame_checks(output reg done);
  task die;
    input [511:0] msg;
    begin
      $display("tb_veg_monitor FAIL veg_frame_checks: %0s", msg);
      $finish;
    end
  endtask
  reg clk=0, rst_n=0, key6=0, key7=0, key0_n=1;
  initial begin
    done=0;
    while(!done) #1 clk=~clk;
  end
  reg vs=0, sof=0, active=0, fresh=0, dark=0;
  reg [10:0] x=0; reg [9:0] y=0;
  wire [1:0] view,mode;
  wire req,armed,preset,osd,changed;
  reg auto_commit=0, busy=0;
  reg [559:0] coeffs=0;
  integer changes=0;
  always @(negedge clk) if (changed) changes=changes+1;
  integer confirms=0;
  always @(negedge clk) if (req) confirms=confirms+1;
  board_hmi_ctrl #(.CLK_FREQ(1000),.OSD_DEFAULT(1'b1)) panel(
    .clk_ctrl(clk),.rst_ctrl_n(rst_n),.clk_vout(clk),.rst_vout_n(rst_n),
    .key_n({3'b111,key0_n}),.sw({key7,key6,2'b11}),.auto_busy_vout(1'b0),
    .veg_base_armed_vout(armed),.veg_base_confirm_vout(req),.view_mode_vout(view),
    .en_eth_tx_vout(preset),.en_osd_vout(osd),.blend_mode_vout(mode),
    .pll_locked(1'b1),.ddr_init_done(1'b1),.cam_init_done(1'b1),.cam_sync_ok(1'b1),
    .cam_drop_err_l(1'b0),.cam_drop_err_r(1'b0),.param_updated_led(1'b0),.hdmi_configured(1'b1),
    .cam_fps_val(8'd60),.cam_sync_line_err(8'd0),.out_fps_val(8'd60),.disp_new_frame(1'b0),.seg_data(),.seg_sel(),.led(),.hdmi_reinit_pulse_ctrl(),.clr_err_pulse_ctrl(),.en_dp_seam_vout(),.en_color_comp_vout(),.auto_cancel_vout(),.auto_start_vout(),
    .opt_clr_err_pulse(1'b0),.opt_hdmi_reinit_pulse(1'b0),.opt_hmi_ovr_en(1'b0),.opt_hmi_view(2'd0),.opt_hmi_blend(2'd0),.opt_hmi_color(1'b0),.opt_hmi_dp(1'b0),.opt_hmi_osd_val(1'b0),.opt_auto_start(1'b0),.opt_auto_cancel(1'b0),.opt_preset_toggle(1'b0),.opt_veg_base_confirm(1'b0));
  wire [10:0] ov0,ov1;
  wire signed [27:0] l00,l01,l02,l10,l11,l12,l20,l21,l22,r00,r01,r02,r10,r11,r12,r20,r21,r22;
  calib_param_reg #(.FLAT_PRESET(1)) bank(
    .clk_ctrl(clk),.rst_ctrl_n(rst_n),.clk_vout(clk),.rst_vout_n(rst_n),
    .uart_rx(1'b1),.scan_frame_sof(sof),.preset_toggle(preset),.auto_commit(auto_commit),.auto_words(coeffs),.geometry_changed(changed),
    .ov_x_start(ov0),.ov_x_end(ov1),
    .h_l_00(l00),.h_l_01(l01),.h_l_02(l02),.h_l_10(l10),.h_l_11(l11),.h_l_12(l12),
    .h_l_20(l20),.h_l_21(l21),.h_l_22(l22),.h_r_00(r00),.h_r_01(r01),.h_r_02(r02),
    .h_r_10(r10),.h_r_11(r11),.h_r_12(r12),.h_r_20(r20),.h_r_21(r21),.h_r_22(r22),.param_updated_led(),.auto_preempt(),
    .opt_cmd_valid(1'b0),.opt_cmd_addr(8'd0),.opt_cmd_data(28'd0),.opt_fifo_full());
  wire [15:0] ul,vl,ur,vr;
  wire gl,gr,wvs,wde,wp;
  wire [10:0] wx; wire [9:0] wy;
  warp_coord_gen warp(.clk_vout(clk),.rst_vout_n(rst_n),.view_mode(view),
    .scan_vsync(vs),.scan_hsync(1'b0),.scan_de(active),.scan_x({1'b0,x}),.scan_y({2'b0,y}),
    .scan_in_pano(active),.scan_pano_x(x),.scan_pano_y(y),
    .h_l_00(l00),.h_l_01(l01),.h_l_02(l02),.h_l_10(l10),.h_l_11(l11),.h_l_12(l12),
    .h_l_20(l20),.h_l_21(l21),.h_l_22(l22),.h_r_00(r00),.h_r_01(r01),.h_r_02(r02),
    .h_r_10(r10),.h_r_11(r11),.h_r_12(r12),.h_r_20(r20),.h_r_21(r21),.h_r_22(r22),
    .coord_u_l(ul),.coord_v_l(vl),.coord_valid_l(gl),.coord_u_r(ur),.coord_v_r(vr),.coord_valid_r(gr),
    .coord_vsync(wvs),.coord_de(wde),.coord_in_pano(wp),.coord_pano_x(wx),.coord_pano_y(wy),.coord_y(),.coord_x(),.coord_hsync());
  wire [15:0] grey=dark ? 16'd0 : 16'h5acb;
  wire [15:0] a=(!dark && ul[15:4]<135) ? 16'h3bc7 : grey;
  wire [15:0] b=(!dark && ul[15:4]<134) ? 16'h3bc7 : grey;
  wire [23:0] lrgb,rrgb,rgb; wire lv,rv,isyn,ide,ip;
  wire [10:0] ix; wire [9:0] iy;
  bilinear_interp left_eye(.clk_vout(clk),.rst_vout_n(rst_n),.nbr_p00(a),.nbr_p01(a),.nbr_p10(b),.nbr_p11(b),
    .nbr_u_frac(ul[3:0]),.nbr_v_frac(vl[3:0]),.nbr_valid(gl),.nbr_vsync(wvs),.nbr_hsync(1'b0),
    .nbr_de(wde),.nbr_x({1'b0,wx}),.nbr_y({2'b0,wy}),.nbr_in_pano(wp),.nbr_pano_x(wx),.nbr_pano_y(wy),
    .out_rgb888(lrgb),.out_valid(lv),.out_vsync(isyn),.out_de(ide),.out_in_pano(ip),.out_pano_x(ix),.out_pano_y(iy),.out_y(),.out_x(),.out_hsync());
  bilinear_interp right_eye(.clk_vout(clk),.rst_vout_n(rst_n),.nbr_p00(grey),.nbr_p01(grey),.nbr_p10(grey),.nbr_p11(grey),
    .nbr_u_frac(ur[3:0]),.nbr_v_frac(vr[3:0]),.nbr_valid(gr),.nbr_vsync(wvs),.nbr_hsync(1'b0),
    .nbr_de(wde),.nbr_x({1'b0,wx}),.nbr_y({2'b0,wy}),.nbr_in_pano(wp),.nbr_pano_x(wx),.nbr_pano_y(wy),
    .out_rgb888(rrgb),.out_valid(rv),.out_pano_y(),.out_pano_x(),.out_in_pano(),.out_y(),.out_x(),.out_de(),.out_hsync(),.out_vsync());
  wire bvs,bde,bp,bv; wire [10:0] bx; wire [9:0] by;
  alpha_blender mix(.clk_vout(clk),.rst_vout_n(rst_n),.blend_mode(mode),
    .ov_x_start(ov0),.ov_x_end(ov1),.seam_x_cur(11'd511),.seam_ready(1'b1),
    .eq_vsync(isyn),.eq_hsync(1'b0),.eq_de(ide),.eq_x({1'b0,ix}),.eq_y({2'b0,iy}),
    .eq_in_pano(ip),.eq_pano_x(ix),.eq_pano_y(iy),.eq_l_rgb(lrgb),.eq_r_rgb(rrgb),
    .eq_valid_l(lv),.eq_valid_r(rv),.eq_in_ov(lv && rv && ix>=ov0 && ix<=ov1),
    .blend_vsync(bvs),.blend_de(bde),.blend_in_pano(bp),.blend_pano_x(bx),.blend_pano_y(by),
    .blend_rgb(rgb),.blend_valid_mask(bv),.blend_dp_used(),.blend_on_seam(),.blend_r_rgb(),.blend_l_rgb(),.blend_y(),.blend_x(),.blend_hsync(),.seam_rd_y());
  wire [35:0] state; wire [125:0] cov; wire [17:0] valid;
  wire [1:0] phase; wire [6:0] period_no; wire [3:0] sample_no;
  wire paused; wire [4:0] red;
  veg_monitor #(.SEC_CYC(1000)) veg(.clk_vout(clk),.rst_vout_n(rst_n),.blend_vsync(bvs),.blend_de(bde),
    .blend_in_pano(bp),.blend_pano_x(bx),.blend_pano_y(by),.blend_rgb(rgb),.blend_valid_mask(bv),
    .view_mode(view),.scan_vsync(vs),.geometry_changed(changed),.auto_busy(busy),.disp_fresh_toggle(fresh),.base_confirm(req),
    .veg_cell_state(state),.veg_cell_cov(cov),.veg_cell_valid(valid),.veg_phase(phase),
    .veg_paused(paused),.veg_period(period_no),.veg_sample_idx(sample_no),.veg_red_cnt(red),.veg_gry_cnt(),.veg_yel_cnt(),
    .opt_veg_ovr_en(1'b0),.opt_veg_exg_thr(8'd36),.opt_veg_y_min(8'd28),.opt_veg_y_max(8'd235));
  task delay_n(input integer n); begin repeat(n) @(negedge clk); end endtask
  task clear_all; begin
    rst_n=0; key6=0; key7=0; key0_n=1; active=0; fresh=0; dark=0; vs=0; sof=0;
    delay_n(25); rst_n=1; confirms=0; changes=0; delay_n(30);
  end endtask
  task next_mode; begin key0_n=0; delay_n(40); key0_n=1; delay_n(40); end endtask
  task baseline; begin
    key6=1; delay_n(1040); key6=0; delay_n(80); key6=1; delay_n(100); key6=0; delay_n(80);
    if (phase!==1 || !veg.sec_armed) die("T0 not armed");
  end endtask
  task blank; begin
    vs=1; sof=1; delay_n(1); sof=0; delay_n(4); fresh=~fresh; delay_n(800);
    vs=0; delay_n(50);
    if(veg.fsm_state!==0 || veg.cur_frame_fresh!==1) die("blank too short or stale");
  end endtask
  integer w,h;
  task pixels; integer j,k; begin
    for (j=0;j<h;j=j+1) begin
      for(k=0;k<w;k=k+1) begin active=1; x=k; y=j; @(negedge clk); end
      active=0; delay_n(3);
    end
    delay_n(65);
  end endtask
  task frame; begin pixels; blank; end endtask
  task result_row; begin
    $display("MAP preset=%0d l00=%0d l02=%0d phase=%0d P=%0d A1_valid=%0d base=%0d coverage=%0d state=%0d red=%0d",
      bank.preset_idx,l00,l02,phase,period_no,valid[0],veg.base_cov[0],cov[6:0],state[1:0],red);
  end endtask
  integer k,raw_v;
  initial begin
    w=$test$plusargs("VEG_FULL") ? 1024 : 288;
    h=$test$plusargs("VEG_FULL") ? 480 : 168;
    $display("MODE x=%0d y=%0d panel_hz=1000 veg_sec_cyc=1000",w,h);
    clear_all;
    key6=1; delay_n(4600);
    $display("HOLD held=4600 since_prompt>3500 armed=%0d remaining=%0d",armed,panel.key6_arm_ticks);
    if (armed!==0) die("held KEY6 extended timeout");
    key6=0; delay_n(80); key6=1; delay_n(100); key6=0; delay_n(40);
    if (confirms!=0 || phase!==0) die("late KEY6 confirmation");
    $display("HOLD late_confirm=%0d phase=%0d",confirms,phase);
    clear_all; key6=1; delay_n(1040); key6=0; delay_n(3300);
    $display("RELEASE control armed=%0d confirms=%0d",armed,confirms);
    if (armed!==0 || confirms!=0) die("released KEY6 timeout");
    clear_all; blank; baseline;
    // Change the preset at the last frame of P1, just before commit.
    repeat(10) frame; result_row;
    if(phase!==2 || valid[0]!==1 || state[1:0]!==0 || cov[6:0]!==63) die("control baseline failed");
    repeat(9) frame; pixels;
    key7=1; delay_n(80); key7=0; delay_n(60); blank; result_row;
    if (period_no!==0 || phase!==3 || valid!==0 || red!==0 || changes!=1 ||
        l00!==28'h000a8c0 || veg.base_valid[0]!==0) die("preset did not invalidate T0");
    repeat(3) begin
      repeat(10) frame; result_row;
      if(phase!==3 || period_no!==0 || cov[6:0]!==22 || valid[0]!==1 ||
         state[1:0]!==0 || red!==0) die("static scene produced an alert");
    end
    baseline; repeat(10) frame; result_row;
    if(phase!==2 || veg.base_cov[0]!==22 || !veg.base_valid[0]) die("new T0 failed");

    // Cancelled probe, identical commit and unused overlap bits keep T0.
    pixels; busy=1; delay_n(4); busy=0; blank;
    if(phase!==2 || sample_no!==0 || changes!=1) die("cancelled probe sampled");
    for(k=0;k<20;k=k+1) coeffs[28*k+:28]=bank.live[k];
    auto_commit=1; frame;
    coeffs[28*19+17]=~coeffs[28*19+17]; frame;
    if(phase!==2 || changes!=1 || sample_no!==2) die("unchanged auto commit lost T0");
    coeffs[28*18]=~coeffs[28*18]; frame;
    if(phase!==3 || changes!=2 || sample_no!==0 || valid!==0) die("auto overlap change ignored");
    auto_commit=0;
    baseline; frame;
    coeffs[28*4+3]=~coeffs[28*4+3]; auto_commit=1; frame; auto_commit=0;
    if(phase!==3 || changes!=3 || sample_no!==0) die("auto matrix change during T0 ignored");
    // During T0, compare two genuinely dark frames + eight good panoramic frames
    // with and without a third, single-eye frame on the right -> debug transition.
    for(k=0;k<2;k=k+1) begin
      clear_all; blank; baseline; dark=1; repeat(2) frame; dark=0;
      if(k==0) begin
        repeat(8) frame;
      end else begin
        pixels; next_mode; blank;
        pixels; next_mode; blank;
        if (view!==2 || warp.frame_view!==2 || sample_no!==2 || veg.sec_armed!==1) die("pause setup");
        pixels; raw_v=veg.acc_v[0];
        next_mode;
        $display("VIEW active_view=%0d live_request=%0d before_slot=%0d A1_pixels=%0d paused=%0d",warp.frame_view,view,sample_no,raw_v,paused);
        blank;
        if(sample_no!==2 || raw_v!=9856 || veg.sec_armed!==1) die("raw frame consumed");
        $display("VIEW after_slot=%0d",sample_no);
        repeat(7) frame;
        if(phase==1) frame;
      end
      $display("VIEW mode_change=%0d phase=%0d A1_valid=%0d A1_cov=%0d A1_state=%0d",k,phase,valid[0],cov[6:0],state[1:0]);
      if(phase!==2 || valid[0]!==1 || cov[6:0]!==63 || state[1:0]!==0) die("T0 contaminated");
      if(k==1) begin repeat(10) frame; $display("VIEW one_good_period_later P=%0d A1_valid=%0d state=%0d",period_no,valid[0],state[1:0]); end
    end
    if(period_no!==1 || valid[0]!==1 || state[1:0]!==0) die("recovery after pause");
    $display("VEG_FRAMES PASS");
    done=1;
  end
endmodule
