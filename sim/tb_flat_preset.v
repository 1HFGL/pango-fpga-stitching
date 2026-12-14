`timescale 1ns/1ps
module tb_flat_preset;
    reg refclk=0, rst_n=0, uart=1;
    reg [3:0] option_keys=15;
    wire clk=refclk;
    always #10 refclk=~refclk;
    mes50hp_board_top #(.ONE_SEC_CYC(1000),.VOUT_SEC_CYC(1000)) dut(.clk_50m(refclk),.sys_rst_n(rst_n),.uart_rx(uart),
        .key_n(3'b111),.option_key_n(option_keys),.cam_l_pclk(refclk),.cam_r_pclk(refclk),
        .cam_l_href(1'b0),.cam_r_href(1'b0),.cam_l_vsync(1'b0),.cam_r_vsync(1'b0),
        .cam_l_data(8'd0),.cam_r_data(8'd0),.uart_tx(),.led(),.cam_l_rst_n(),.cam_r_rst_n(),
        .cam_l_sda(),.cam_l_scl(),.cam_r_sda(),.cam_r_scl(),.hdmi_rst_n(),.hdmi_pclk(),
        .hdmi_vsync(),.hdmi_hsync(),.hdmi_de(),.hdmi_rgb(),.hdmi_i2c_scl(),.hdmi_i2c_sda(),
        .mem_rst_n(),.mem_ck(),.mem_ck_n(),.mem_cke(),.mem_cs_n(),.mem_ras_n(),.mem_cas_n(),
        .mem_we_n(),.mem_odt(),.mem_a(),.mem_ba(),.mem_dm(),.mem_dqs(),.mem_dqs_n(),.mem_dq());
    defparam dut.core.FLAT_PRESET=1;
    defparam dut.core.u_calib_param_reg.CLK_FREQ=1152000;
    `include "sim/board_uart_tasks.vh"
    task press_options;
        input [3:0] mask;
        begin
            @(negedge clk); option_keys=~mask; repeat(65) @(negedge clk);
            option_keys=15; repeat(32) @(negedge clk);
        end
    endtask
    function [5:0] green;
        input integer column,row,eye;
        begin green=3*column+5*row+11*eye; end
    endfunction
    function integer expanded;
        input integer column,row,eye;
        integer level;
        begin level=green(column,row,eye); expanded=(level<<2)+(level>>4); end
    endfunction
    function [23:0] reference_rgb;
        input integer column,row,eye;
        integer source_x,source_y,frac_x,frac_y,upper,lower,value;
        begin
            // Independent Q12.4 projection for the measured 132px disparity.
            source_x=column*15-(94+132*eye)*16;
            source_y=row*15+(eye==0 ? 20*16 : 5*16+((5*column)>>>5));
            frac_x=source_x&15; frac_y=source_y&15;
            source_x=source_x>>>4; source_y=source_y>>>4;
            upper=expanded(source_x,source_y,eye)*(16-frac_x)+expanded(source_x+1,source_y,eye)*frac_x;
            lower=expanded(source_x,source_y+1,eye)*(16-frac_x)+expanded(source_x+1,source_y+1,eye)*frac_x;
            value=(upper*(16-frac_y)+lower*frac_y+128)>>8;
            reference_rgb={eye==0 ? 8'hff : 8'h00,value[7:0],eye==0 ? 8'h00 : 8'hff};
        end
    endfunction
    integer eye,row,column,lane;
    reg [255:0] beat;
    initial begin
        force dut.core.u_ddr3_frame_hub.have_latest=1'b1;
        for(eye=0;eye<=1;eye=eye+1) for(row=0;row<480;row=row+1)
            for(column=0;column<640;column=column+16) begin
                for(lane=0;lane<16;lane=lane+1)
                    beat[lane*16+:16]={eye==0 ? 5'h1f : 5'd0,green(column+lane,row,eye),eye==1 ? 5'h1f : 5'd0};
                dut.phy_model.memory[(eye*3*480+row)*40+column/16]=beat;
            end
        repeat(6) @(negedge refclk); rst_n=1;
        wait(dut.core.rst_ctrl_n); press_options(4'b0011);
    end
    integer pixels=0,edge_pixels=0,band_pixels=0,cycle=0,frames=0;
    wire [10:0] warp_x=dut.core.warp_pano_x, blend_x=dut.core.blend_pano_x;
    wire [9:0] warp_y=dut.core.warp_pano_y, blend_y=dut.core.blend_pano_y;
    wire in_left=warp_x>=101 && warp_x<=781;
    wire in_right=warp_x>=242 && warp_x<=922;
    reg [23:0] expected,left_rgb,right_rgb;
    integer weight,channel,seam;
    always @(negedge dut.core.clk_vout) begin
        cycle=cycle+1;
        if(frames<2 && dut.core.warp_in_pano) begin
            if({dut.core.warp_valid_l,dut.core.warp_valid_r}!=={in_left,in_right} ||
               (in_left && dut.core.warp_l_rgb!==reference_rgb(warp_x,warp_y,0)) ||
               (in_right && dut.core.warp_r_rgb!==reference_rgb(warp_x,warp_y,1))) begin
                $display("tb_flat_preset FAIL cycle=%0d warp=(%0d,%0d) valid=%b%b rgb=%h/%h expected=%h/%h",cycle,warp_x,warp_y,
                    dut.core.warp_valid_l,dut.core.warp_valid_r,dut.core.warp_l_rgb,dut.core.warp_r_rgb,
                    reference_rgb(warp_x,warp_y,0),reference_rgb(warp_x,warp_y,1)); $finish;
            end
            pixels=pixels+1;
            if(dut.core.warp_in_ov) band_pixels=band_pixels+1;
        end
        if(frames<2 && dut.core.blend_in_pano) begin
            if(frames!=0 && !dut.core.seam_ready) begin $display("tb_flat_preset FAIL lost published seam"); $finish; end
            if(blend_x<384 || blend_x>639) begin
                if(blend_x<101 || blend_x>922) expected=24'h182028;
                else expected=reference_rgb(blend_x,blend_y,blend_x>639);
                edge_pixels=edge_pixels+1;
            end else begin
                left_rgb=reference_rgb(blend_x,blend_y,0); right_rgb=reference_rgb(blend_x,blend_y,1);
                seam=dut.core.u_dp_seam_finder.seam[blend_y/2];
                weight=frames==0 ? (blend_x-384)*256/255 : ($signed({1'b0,blend_x})-seam+16)*8;
                if(weight<0) weight=0;
                if(weight>256) weight=256;
                for(channel=0;channel<3;channel=channel+1)
                    expected[channel*8+:8]=(left_rgb[channel*8+:8]*(256-weight)+right_rgb[channel*8+:8]*weight+128)/256;
            end
            if(dut.core.blend_rgb!==expected) begin
                $display("tb_flat_preset FAIL cycle=%0d blend=(%0d,%0d) rgb=%h expected=%h",cycle,blend_x,blend_y,dut.core.blend_rgb,expected); $finish;
            end
            if(blend_x==1023 && blend_y==479) begin
                frames=frames+1;
                if(frames==2) begin
                    $display("FLAT frames=%0d exact_warp_pixels=%0d exact_outer_pixels=%0d both_valid_x=242..781 statistics_pixels=%0d",frames,pixels,edge_pixels,band_pixels);
                    if(pixels!=2*480*1024 || edge_pixels!=2*480*768 || band_pixels!=2*480*256) begin
                        $display("tb_flat_preset FAIL coverage/window"); $finish;
                    end
                end
            end
        end
        if(cycle>1700000) begin $display("tb_flat_preset FAIL timeout"); $finish; end
    end
    task boundary;
        begin
            @(negedge dut.core.clk_vout); force dut.core.u_calib_param_reg.scan_frame_sof=1'b1;
            @(negedge dut.core.clk_vout); force dut.core.u_calib_param_reg.scan_frame_sof=1'b0;
        end
    endtask
    task check_banks;
        input integer preset;
        integer index;
        reg [27:0] expected_word;
        begin
            for(index=0;index<20;index=index+1) begin
                if(preset==-1) expected_word=28'h1234000+index;
                else if(preset==-2) expected_word=28'h3456000+index;
                else case(index)
                    0,4,9,13: expected_word=preset==1 ? 28'ha8c0 : (preset==2 ? 28'ha4c0 : 28'hb2c0);
                    5: expected_word=28'h0180000;
                    8,17: expected_word=28'h0010000;
                    11: expected_word=preset==1 ? 28'hfdc0000 : (preset==2 ? 28'hfec0000 : 28'hfb40000);
                    14: expected_word=28'h0100000;
                    18: expected_word=384;
                    19: expected_word=639;
                    default: expected_word=0;
                endcase
                if(dut.core.u_calib_param_reg.live[index]!==expected_word || dut.core.u_calib_param_reg.staging[index]!==expected_word) begin
                    $display("tb_flat_preset FAIL preset=%0d word=%0d expected=%h live=%h staging=%h",preset,index,expected_word,
                        dut.core.u_calib_param_reg.live[index],dut.core.u_calib_param_reg.staging[index]); $finish;
                end
            end
        end
    endtask
    integer word_idx;
    initial begin
        wait(frames==2);
        force dut.core.u_calib_param_reg.scan_frame_sof=1'b0;
        for(word_idx=0;word_idx<20;word_idx=word_idx+1)
            command(word_idx<9 ? word_idx : word_idx<18 ? word_idx+7 : word_idx+14,28'h1234000+word_idx,0);
        press_options(4'b1000);
        command(255,0,0);
        wait(!dut.core.u_calib_param_reg.empty && dut.core.u_calib_param_reg.head[32:28]==20);
        if(dut.core.u_calib_param_reg.preset_pending!==1) begin $display("tb_flat_preset FAIL physical KEY7"); $finish; end
        boundary; check_banks(-1);
        boundary; check_banks(1);
        press_options(4'b1000);
        command(5,32'h5678,0);
        fork
            command(6,0,1);
            begin
                wait(!dut.core.u_calib_param_reg.empty && dut.core.u_calib_param_reg.head[32:28]==21);
                if(dut.core.u_calib_param_reg.preset_pending!==1 || dut.core.u_calib_param_reg.staging[5]!==28'h5678) begin
                    $display("tb_flat_preset FAIL missing dirty KEY7/ABORT collision"); $finish;
                end
                boundary; check_banks(1);
            end
        join
        command(255,0,0); repeat(12) @(negedge dut.core.clk_vout);
        boundary; check_banks(2);
        // P1 regression: KEY7 pressed in inter-packet gap mid-UART transaction must never commit a mixed matrix.
        for(word_idx=0;word_idx<10;word_idx=word_idx+1)
            command(word_idx<9 ? word_idx : word_idx+7,28'h2345000+word_idx,0);
        wait(dut.core.u_calib_param_reg.empty);
        repeat(6) @(negedge dut.core.clk_vout);
        if(dut.core.u_calib_param_reg.staging_dirty!==1'b1) begin
            $display("tb_flat_preset FAIL expected dirty staging mid-transaction"); $finish;
        end
        press_options(4'b1000);
        if(dut.core.u_calib_param_reg.preset_pending!==1'b1) begin
            $display("tb_flat_preset FAIL physical KEY7 mid-transaction"); $finish;
        end
        boundary; check_banks(3);
        if(dut.core.u_calib_param_reg.uart_poisoned!==1'b1) begin
            $display("tb_flat_preset FAIL expected poisoned UART transaction after KEY7 preemption"); $finish;
        end
        for(word_idx=10;word_idx<20;word_idx=word_idx+1)
            command(word_idx<18 ? word_idx+7 : word_idx+14,28'h2345000+word_idx,0);
        command(255,0,0);
        wait(!dut.core.u_calib_param_reg.empty && dut.core.u_calib_param_reg.head[32:28]==20);
        boundary; check_banks(3);
        if(dut.core.u_calib_param_reg.uart_poisoned!==1'b0) begin
            $display("tb_flat_preset FAIL poison flag did not clear on discarded COMMIT"); $finish;
        end
        // Subsequent complete UART transaction after poisoned discard must commit cleanly across all 20 words.
        for(word_idx=0;word_idx<20;word_idx=word_idx+1)
            command(word_idx<9 ? word_idx : word_idx<18 ? word_idx+7 : word_idx+14,28'h3456000+word_idx,0);
        command(255,0,0);
        wait(!dut.core.u_calib_param_reg.empty && dut.core.u_calib_param_reg.head[32:28]==20);
        boundary; check_banks(-2);
        release dut.core.u_calib_param_reg.scan_frame_sof;
        $display("tb_flat_preset PASS full banks, physical KEY7, concurrent COMMIT/ABORT, mid-txn preemption"); $finish;
    end
endmodule
