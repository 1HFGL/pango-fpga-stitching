`timescale 1ns/1ps
// Closed-loop image regression. Use the production parameter bank, coordinate
// generator, RGB565 bilinear pipelines, calibration geometry and engine.
// Replace only the DDR path by two static images and zero wait-state RAM.
module tb_calib_images;
    reg clk=0, rst_n=0, sof=0, start=0;
    reg raw_valid=0, scan=0;
    reg [9:0] rx=0, ry=0;
    reg [10:0] sx=0;
    reg [9:0] sy=0;
    reg [7:0] left_image[0:307199], right_image[0:307199];
    wire busy, trial, commit, safe, preempt, wb, final_view;
    wire [1:0] status;
    wire signed [12:0] dx4;
    wire signed [10:0] dy4;
    wire signed [15:0] tilt, shear;
    wire [559:0] words, live;
    wire [10:0] ov_l, ov_r;
    wire [503:0] coeff = trial && safe ? words[503:0] : live[503:0];
    wire [15:0] ul,vl,ur,vr;
    wire good_l,good_r,valid_l,valid_r,in_pano;
    wire [10:0] wx,px;
    wire [9:0] wy,py;
    wire [23:0] l_rgb,r_rgb;
    wire [18:0] raw_addr = ry*640+rx;
    function [15:0] rgb565(input [7:0] val);
        rgb565 = {val[7:3],val[7:2],val[7:3]};
    endfunction
    always #5 clk = ~clk;

    auto_calib_engine dut(
        .clk(clk),.rst_n(rst_n),.sof(sof),.start(start),.cancel(preempt),.geometry_ok(safe),
        .raw_l_valid(raw_valid),.raw_r_valid(raw_valid),
        .raw_l_x(rx),.raw_l_y(ry),.raw_r_x(rx),.raw_r_y(ry),
        .raw_l_rgb(rgb565(left_image[raw_addr])),.raw_r_rgb(rgb565(right_image[raw_addr])),
        .pix_valid(valid_l && valid_r),.pix_x(px),.pix_y(py),
        .pix_l_rgb(l_rgb),.pix_r_rgb(r_rgb),.busy(busy),.trial(trial),.commit(commit),
        .raw_capture(),.wb_trigger(wb),.status(status),.dx_q4(dx4),.dy_q4(dy4),.tilt_q16(tilt),.shear_q16(shear),.final_view(final_view));
    auto_calib_geometry geom(
        .dx_q4(dx4),.dy_q4(dy4),.tilt_q16(tilt),.shear_q16(shear),.final_view(final_view),.safe(safe),.words(words));

    calib_param_reg #(.FLAT_PRESET(1)) bank(
        .clk_ctrl(clk),.rst_ctrl_n(rst_n),.clk_vout(clk),.rst_vout_n(rst_n),
        .uart_rx(1'b1),.scan_frame_sof(sof),.preset_toggle(1'b0),
        .auto_commit(commit),.auto_words(words),.auto_preempt(preempt),
        .h_l_00(live[0+:28]),.h_l_01(live[28+:28]),.h_l_02(live[56+:28]),
        .h_l_10(live[84+:28]),.h_l_11(live[112+:28]),.h_l_12(live[140+:28]),
        .h_l_20(live[168+:28]),.h_l_21(live[196+:28]),.h_l_22(live[224+:28]),
        .h_r_00(live[252+:28]),.h_r_01(live[280+:28]),.h_r_02(live[308+:28]),
        .h_r_10(live[336+:28]),.h_r_11(live[364+:28]),.h_r_12(live[392+:28]),
        .h_r_20(live[420+:28]),.h_r_21(live[448+:28]),.h_r_22(live[476+:28]),
        .ov_x_start(ov_l),.ov_x_end(ov_r),.geometry_changed(),.param_updated_led(),
        .opt_cmd_valid(1'b0),.opt_cmd_addr(8'd0),.opt_cmd_data(28'd0),.opt_fifo_full());
    assign live[504+:28]={17'd0,ov_l};
    assign live[532+:28]={17'd0,ov_r};

    warp_coord_gen warp(
        .clk_vout(clk),.rst_vout_n(rst_n),.view_mode(2'd0),.scan_vsync(sof),
        .scan_hsync(1'b0),.scan_de(scan),.scan_x({1'b0,sx}),.scan_y({2'b0,sy}),
        .scan_in_pano(scan),.scan_pano_x(sx),.scan_pano_y(sy),
        .h_l_00(coeff[0+:28]),.h_l_01(coeff[28+:28]),.h_l_02(coeff[56+:28]),
        .h_l_10(coeff[84+:28]),.h_l_11(coeff[112+:28]),.h_l_12(coeff[140+:28]),
        .h_l_20(coeff[168+:28]),.h_l_21(coeff[196+:28]),.h_l_22(coeff[224+:28]),
        .h_r_00(coeff[252+:28]),.h_r_01(coeff[280+:28]),.h_r_02(coeff[308+:28]),
        .h_r_10(coeff[336+:28]),.h_r_11(coeff[364+:28]),.h_r_12(coeff[392+:28]),
        .h_r_20(coeff[420+:28]),.h_r_21(coeff[448+:28]),.h_r_22(coeff[476+:28]),
        .coord_u_l(ul),.coord_v_l(vl),.coord_valid_l(good_l),
        .coord_u_r(ur),.coord_v_r(vr),.coord_valid_r(good_r),
        .coord_vsync(),.coord_hsync(),.coord_de(),.coord_x(),.coord_y(),
        .coord_in_pano(in_pano),.coord_pano_x(wx),.coord_pano_y(wy));

    wire [18:0] idx_l = vl[15:4]*640 + ul[15:4];
    wire [18:0] idx_r = vr[15:4]*640 + ur[15:4];
    bilinear_interp l_pipe(
        .clk_vout(clk),.rst_vout_n(rst_n),
        .nbr_p00(rgb565(left_image[idx_l])),.nbr_p10(rgb565(left_image[idx_l+1])),
        .nbr_p01(rgb565(left_image[idx_l+640])),.nbr_p11(rgb565(left_image[idx_l+641])),
        .nbr_u_frac(ul[3:0]),.nbr_v_frac(vl[3:0]),.nbr_valid(good_l),
        .nbr_vsync(1'b0),.nbr_hsync(1'b0),.nbr_de(good_l),.nbr_x(12'd0),.nbr_y(12'd0),
        .nbr_in_pano(good_l),.nbr_pano_x(wx),.nbr_pano_y(wy),
        .out_valid(valid_l),.out_rgb888(l_rgb),.out_pano_x(px),.out_pano_y(py),
        .out_vsync(),.out_hsync(),.out_de(),.out_x(),.out_y(),.out_in_pano());
    bilinear_interp r_pipe(
        .clk_vout(clk),.rst_vout_n(rst_n),
        .nbr_p00(rgb565(right_image[idx_r])),.nbr_p10(rgb565(right_image[idx_r+1])),
        .nbr_p01(rgb565(right_image[idx_r+640])),.nbr_p11(rgb565(right_image[idx_r+641])),
        .nbr_u_frac(ur[3:0]),.nbr_v_frac(vr[3:0]),.nbr_valid(good_r),
        .nbr_vsync(1'b0),.nbr_hsync(1'b0),.nbr_de(good_r),.nbr_x(12'd0),.nbr_y(12'd0),
        .nbr_in_pano(good_r),.nbr_pano_x(wx),.nbr_pano_y(wy),
        .out_valid(valid_r),.out_rgb888(r_rgb),.out_pano_x(),.out_pano_y(),
        .out_vsync(),.out_hsync(),.out_de(),.out_x(),.out_y(),.out_in_pano());

    integer commits=0, wb_count=0, visited=0, verified=0;
    reg [559:0] original, offered;
    always @(posedge clk) begin
        if (sof && commit) begin
            commits <= commits+1;
            offered <= words;
        end
        if(wb) wb_count <= wb_count+1;
        if(rst_n && dut.state==3) begin
            if(dut.ly<1 || dut.ly>58 || dut.ry<1 || dut.ry>58 ||
               dut.sx<4 || dut.lx>155) $fatal(1,"invalid Census address");
        end
        if(rst_n && dut.state==6) begin
            if(dut.cand_x>384) $fatal(1,"dx out of range");
            visited <= visited+1;
        end
        if(final_view && safe && in_pano && wx>=384 && wx<=639) begin
            if(!good_l || !good_r) $fatal(1,"missing final tap at %0d,%0d",wx,wy);
            if(wx==512 && wy==479 && words[112+:28]==65280 && dy4==0 && tilt==0 &&
               (vl[15:4]!=478 || vr[15:4]!=478))
                $fatal(1,"flat aperture lost last sensor row");
            verified <= verified+1;
        end
    end
    task frame_edge;
        begin
            @(negedge clk);
            sof=1;
            @(negedge clk);
            sof=0;
            repeat(4) @(negedge clk);
        end
    endtask
    // Default to the full 1024x480 panorama. +fast only visits the rows and
    // columns needed for scoring, plus x=0 to advance row accumulators.
    reg fast;
    integer width;
    task score_frame;
        integer x,y;
        begin
            for(y=0;y<480;y=y+1) begin
                width = fast ? ((y>=44 && y<=424 && y%4==0) ? 640 : 1) : 1024;
                for(x=0;x<width;x=x+1) begin
                    @(negedge clk);
                    scan=1;
                    sx=x;
                    sy=y;
                end
                @(negedge clk);
                scan=0;
            end
            repeat(30) @(negedge clk);
            $display("SCORE state=%0d dx4=%0d dy4=%0d tilt=%0d valid=%b anchors=%0d cost=%0d energy=%0d corr=%b better=%b",
                     dut.state,dx4,dy4,tilt,dut.frame_valid,dut.metric.count,dut.frame_cost,
                     dut.frame_energy,dut.correlated,dut.better_now);
        end
    endtask
    string scene;
    integer x,y,n;
    initial begin
        fast=$test$plusargs("fast");
        if ($value$plusargs("scene=%s",scene)==0) $fatal(1,"missing +scene=<prefix>");
        $display("MODE scene=%s fast=%0d",scene,fast);
        $readmemh({scene,"_L.hex"},left_image);
        $readmemh({scene,"_R.hex"},right_image);
        repeat(10) @(negedge clk);
        rst_n=1;
        repeat(10) @(negedge clk);
        original=live;
        start=1;
        @(negedge clk);
        start=0;
        frame_edge;
        for(y=0;y<480;y=y+1) for(x=0;x<640;x=x+1) begin
            @(negedge clk);
            raw_valid=1;
            rx=x;
            ry=y;
        end
        @(negedge clk);
        raw_valid=0;
        frame_edge;
        if (dut.state!=3) $fatal(1,"raw capture failed");
        for(n=0;n<8 && dut.state!=8;n=n+1) begin
            repeat(819990) @(negedge clk);
            if (dut.state!=8) frame_edge;
        end
        if (dut.state!=8) $fatal(1,"coarse search timeout");
        $display("BANDS top=%0d mid=%0d bottom=%0d plane=%b shear=%0d conflict=%b",dut.top_x,dut.mid_x,dut.bot_x,dut.use_plane,shear,dut.center_conflict);
        $display("LOAD scene=%s dx=%0d dy=%0d best=%0d/%0d remote=%0d/%0d lhs=%0d rhs=%0d",
                 scene,dut.best_cx,8*$signed(dut.best_cy),dut.best_sum,dut.best_w,
                 dut.remote_sum,dut.remote_w,dut.load_lhs,dut.load_rhs);
        frame_edge;
        for(n=0;n<48 && busy;n=n+1) begin
            score_frame;
            frame_edge;
        end
        if(busy) $fatal(1,"fine pass timeout");
        if(visited!=2*385*7) $fatal(1,"incomplete phase sweep");
        if(status===2 && commits==1) begin
            if(live!==offered || wb_count!=1) $fatal(1,"non-atomic update");
            if(!fast && verified!=2*256*480) $fatal(1,"incomplete final raster");
        end else if(status===3) begin
            if(live!==original || commits!=0 || wb_count!=0) $fatal(1,"failure published a warp");
        end else $fatal(1,"missing commit or invalid return status");
        $display("LIVE scale=%0d shear=%0d taps=%0d wb=%0d",live[0+:28],$signed(live[28+:28]),verified,wb_count);
        $display("RESULT scene=%s status=%0d commits=%0d dx4=%0d dy4=%0d tilt=%0d live_dx4=%0d live_dy4=%0d winner=%0d win_corr=%b base=%0d base_corr=%b",
                 scene,status,commits,dx4,dy4,tilt,
                 ($signed(live[56+:28])-$signed(live[308+:28])+240*($signed(live[28+:28])-$signed(live[280+:28])))>>>14,
                 ($signed(live[140+:28])-$signed(live[392+:28])-512*$signed(live[336+:28]))>>>14,
                 dut.winning_cost,dut.winning_correlated,dut.baseline_cost,dut.baseline_correlated);
        $finish;
    end
endmodule
