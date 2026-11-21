`timescale 1ns/1ps
`include "stitch_params.vh"
module tb_warp_bilinear;
    localparam [9:0] CAM_W=48,CAM_H=48;
    localparam [10:0] PANO_W=72;
    reg clk_vout=0,rst_vout_n=0;
    always #10 clk_vout=~clk_vout;
    reg scan_frame_sof=0,scan_vsync=0,scan_hsync=0,scan_de=0,scan_in_pano=0;
    reg [11:0] scan_x=0,scan_y=0;
    reg [10:0] scan_pano_x=0;
    reg [9:0] scan_pano_y=0;
    reg [1:0] view_mode_vout;
    reg [27:0] coeff [0:125];
    reg [113:0] golden [0:7*PANO_W*CAM_H-1];
    integer scene=0, tilt_min=1023,tilt_max=0,tilt_span=0,tilt_hits=0;
    integer x,y,checked,max_error,valid_eyes,index,c,delta;
    reg [113:0] expected;
    wire        pf_l_req;
    wire [9:0]  pf_l_row_idx;
    wire        pf_l_ack;
    wire        pf_l_pix_valid;
    wire [15:0] pf_l_pix_rgb565;
    wire [9:0]  pf_l_pix_col;
    wire [9:0]  pf_l_pix_row;
    wire        pf_l_row_done;

    wire        pf_r_req;
    wire [9:0]  pf_r_row_idx;
    wire        pf_r_ack;
    wire        pf_r_pix_valid;
    wire [15:0] pf_r_pix_rgb565;
    wire [9:0]  pf_r_pix_col;
    wire [9:0]  pf_r_pix_row;
    wire        pf_r_row_done;
    wire signed [`COORD_W-1:0] coord_u_l, coord_v_l;
    wire signed [`COORD_W-1:0] coord_u_r, coord_v_r;
    wire        coord_valid_l, coord_valid_r;
    wire        coord_vsync, coord_hsync, coord_de;
    wire [11:0] coord_x, coord_y;
    wire        coord_in_pano;
    wire [10:0] coord_pano_x;
    wire [9:0]  coord_pano_y;

    wire [15:0] nbr_l_p00, nbr_l_p10, nbr_l_p01, nbr_l_p11;
    wire [3:0]  nbr_l_u_frac, nbr_l_v_frac;
    wire        nbr_l_valid;
    wire        nbr_vsync, nbr_hsync, nbr_de;
    wire [11:0] nbr_x, nbr_y;
    wire        nbr_in_pano;
    wire [10:0] nbr_pano_x;
    wire [9:0]  nbr_pano_y;

    wire [15:0] nbr_r_p00, nbr_r_p10, nbr_r_p01, nbr_r_p11;
    wire [3:0]  nbr_r_u_frac, nbr_r_v_frac;
    wire        nbr_r_valid;

    wire        warp_vsync, warp_hsync, warp_de;
    wire [11:0] warp_x, warp_y;
    wire        warp_in_pano;
    wire [10:0] warp_pano_x;
    wire [9:0]  warp_pano_y;
    wire [23:0] warp_l_rgb, warp_r_rgb;
    wire        warp_valid_l, warp_valid_r;
    wire        warp_in_ov = warp_in_pano & warp_valid_l & warp_valid_r;

    warp_coord_gen #(
        .PANO_W(PANO_W), .CAM_W(CAM_W),
        .CAM_H         (CAM_H)
    ) u_warp_coord_gen (
        .clk_vout      (clk_vout),
        .rst_vout_n    (rst_vout_n),
        .view_mode     (view_mode_vout),
        .scan_vsync    (scan_vsync),
        .scan_hsync    (scan_hsync),
        .scan_de       (scan_de),
        .scan_x        (scan_x),
        .scan_y        (scan_y),
        .scan_in_pano  (scan_in_pano),
        .scan_pano_x   (scan_pano_x),
        .scan_pano_y   (scan_pano_y),
        .h_l_00 (coeff[scene*18+0]), .h_l_01 (coeff[scene*18+1]), .h_l_02 (coeff[scene*18+2]),
        .h_l_10 (coeff[scene*18+3]), .h_l_11 (coeff[scene*18+4]), .h_l_12 (coeff[scene*18+5]),
        .h_l_20 (coeff[scene*18+6]), .h_l_21 (coeff[scene*18+7]), .h_l_22 (coeff[scene*18+8]),
        .h_r_00 (coeff[scene*18+9]), .h_r_01 (coeff[scene*18+10]), .h_r_02 (coeff[scene*18+11]),
        .h_r_10 (coeff[scene*18+12]), .h_r_11 (coeff[scene*18+13]), .h_r_12 (coeff[scene*18+14]),
        .h_r_20 (coeff[scene*18+15]), .h_r_21 (coeff[scene*18+16]), .h_r_22 (coeff[scene*18+17]),
        .coord_u_l     (coord_u_l),
        .coord_v_l     (coord_v_l),
        .coord_valid_l (coord_valid_l),
        .coord_u_r     (coord_u_r),
        .coord_v_r     (coord_v_r),
        .coord_valid_r (coord_valid_r),
        .coord_vsync   (coord_vsync),
        .coord_hsync   (coord_hsync),
        .coord_de      (coord_de),
        .coord_x       (coord_x),
        .coord_y       (coord_y),
        .coord_in_pano (coord_in_pano),
        .coord_pano_x  (coord_pano_x),
        .coord_pano_y  (coord_pano_y)
    );

    strip_cache_4b #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H)
    ) u_strip_cache_l (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .scan_frame_sof (scan_frame_sof),
        .pf_req         (pf_l_req),
        .pf_row_idx     (pf_l_row_idx),
        .pf_ack         (pf_l_ack),
        .pf_pix_valid   (pf_l_pix_valid),
        .pf_pix_rgb565  (pf_l_pix_rgb565),
        .pf_pix_col     (pf_l_pix_col),
        .pf_pix_row     (pf_l_pix_row),
        .pf_row_done    (pf_l_row_done),
        .coord_u        (coord_u_l),
        .coord_v        (coord_v_l),
        .coord_valid    (coord_valid_l),
        .coord_vsync    (coord_vsync),
        .coord_hsync    (coord_hsync),
        .coord_de       (coord_de),
        .coord_x        (coord_x),
        .coord_y        (coord_y),
        .coord_in_pano  (coord_in_pano),
        .coord_pano_x   (coord_pano_x),
        .coord_pano_y   (coord_pano_y),
        .nbr_p00        (nbr_l_p00),
        .nbr_p10        (nbr_l_p10),
        .nbr_p01        (nbr_l_p01),
        .nbr_p11        (nbr_l_p11),
        .nbr_u_frac     (nbr_l_u_frac),
        .nbr_v_frac     (nbr_l_v_frac),
        .nbr_valid      (nbr_l_valid),
        .nbr_vsync      (nbr_vsync),
        .nbr_hsync      (nbr_hsync),
        .nbr_de         (nbr_de),
        .nbr_x          (nbr_x),
        .nbr_y          (nbr_y),
        .nbr_in_pano    (nbr_in_pano),
        .nbr_pano_x     (nbr_pano_x),
        .nbr_pano_y     (nbr_pano_y)
    );

    bilinear_interp u_bilinear_l (
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .nbr_p00     (nbr_l_p00),
        .nbr_p10     (nbr_l_p10),
        .nbr_p01     (nbr_l_p01),
        .nbr_p11     (nbr_l_p11),
        .nbr_u_frac  (nbr_l_u_frac),
        .nbr_v_frac  (nbr_l_v_frac),
        .nbr_valid   (nbr_l_valid),
        .nbr_vsync   (nbr_vsync),
        .nbr_hsync   (nbr_hsync),
        .nbr_de      (nbr_de),
        .nbr_x       (nbr_x),
        .nbr_y       (nbr_y),
        .nbr_in_pano (nbr_in_pano),
        .nbr_pano_x  (nbr_pano_x),
        .nbr_pano_y  (nbr_pano_y),
        .out_rgb888  (warp_l_rgb),
        .out_valid   (warp_valid_l),
        .out_vsync   (warp_vsync),
        .out_hsync   (warp_hsync),
        .out_de      (warp_de),
        .out_x       (warp_x),
        .out_y       (warp_y),
        .out_in_pano (warp_in_pano),
        .out_pano_x  (warp_pano_x),
        .out_pano_y  (warp_pano_y)
    );
    test_prefetch #(0) memory_l(clk_vout,pf_l_req,pf_l_row_idx,
        pf_l_ack,pf_l_pix_valid,pf_l_pix_rgb565,pf_l_pix_col,pf_l_pix_row,pf_l_row_done);

    strip_cache_4b #(
        .CAM_W          (CAM_W),
        .CAM_H          (CAM_H)
    ) u_strip_cache_r (
        .clk_vout       (clk_vout),
        .rst_vout_n     (rst_vout_n),
        .scan_frame_sof (scan_frame_sof),
        .pf_req         (pf_r_req),
        .pf_row_idx     (pf_r_row_idx),
        .pf_ack         (pf_r_ack),
        .pf_pix_valid   (pf_r_pix_valid),
        .pf_pix_rgb565  (pf_r_pix_rgb565),
        .pf_pix_col     (pf_r_pix_col),
        .pf_pix_row     (pf_r_pix_row),
        .pf_row_done    (pf_r_row_done),
        .coord_u        (coord_u_r),
        .coord_v        (coord_v_r),
        .coord_valid    (coord_valid_r),
        .coord_vsync    (coord_vsync),
        .coord_hsync    (coord_hsync),
        .coord_de       (coord_de),
        .coord_x        (coord_x),
        .coord_y        (coord_y),
        .coord_in_pano  (coord_in_pano),
        .coord_pano_x   (coord_pano_x),
        .coord_pano_y   (coord_pano_y),
        .nbr_p00        (nbr_r_p00),
        .nbr_p10        (nbr_r_p10),
        .nbr_p01        (nbr_r_p01),
        .nbr_p11        (nbr_r_p11),
        .nbr_u_frac     (nbr_r_u_frac),
        .nbr_v_frac     (nbr_r_v_frac),
        .nbr_valid      (nbr_r_valid),
        .nbr_vsync      (),               
        .nbr_hsync      (),
        .nbr_de         (),
        .nbr_x          (),
        .nbr_y          (),
        .nbr_in_pano    (),
        .nbr_pano_x     (),
        .nbr_pano_y     ()
    );

    bilinear_interp u_bilinear_r (
        .clk_vout    (clk_vout),
        .rst_vout_n  (rst_vout_n),
        .nbr_p00     (nbr_r_p00),
        .nbr_p10     (nbr_r_p10),
        .nbr_p01     (nbr_r_p01),
        .nbr_p11     (nbr_r_p11),
        .nbr_u_frac  (nbr_r_u_frac),
        .nbr_v_frac  (nbr_r_v_frac),
        .nbr_valid   (nbr_r_valid),
        .nbr_vsync   (nbr_vsync),
        .nbr_hsync   (nbr_hsync),
        .nbr_de      (nbr_de),
        .nbr_x       (nbr_x),
        .nbr_y       (nbr_y),
        .nbr_in_pano (nbr_in_pano),
        .nbr_pano_x  (nbr_pano_x),
        .nbr_pano_y  (nbr_pano_y),
        .out_rgb888  (warp_r_rgb),
        .out_valid   (warp_valid_r),
        .out_vsync   (),                 
        .out_hsync   (),
        .out_de      (),
        .out_x       (),
        .out_y       (),
        .out_in_pano (),
        .out_pano_x  (),
        .out_pano_y  ()
    );
    test_prefetch #(1) memory_r(clk_vout,pf_r_req,pf_r_row_idx,
        pf_r_ack,pf_r_pix_valid,pf_r_pix_rgb565,pf_r_pix_col,pf_r_pix_row,pf_r_row_done);
    always @(negedge clk_vout) if(scene==6 && coord_in_pano) begin
        if(coord_pano_x==0) begin tilt_min=1023; tilt_max=0; end
        if(coord_valid_l) begin
            if(coord_v_l[13:4]<tilt_min) tilt_min=coord_v_l[13:4];
            if(coord_v_l[13:4]>tilt_max) tilt_max=coord_v_l[13:4];
            if(tilt_max-tilt_min>tilt_span) tilt_span=tilt_max-tilt_min;
            tilt_hits=tilt_hits+1;
        end
    end
    always @(negedge clk_vout) if (rst_vout_n) begin
        if (coord_in_pano) begin
            index=(scene*CAM_H+coord_pano_y)*PANO_W+coord_pano_x;
            if ({coord_valid_l,coord_valid_r,coord_u_l,coord_v_l,coord_u_r,coord_v_r} !== golden[index][113:48]) begin
                $display("tb_warp_bilinear FAIL coord scene=%0d x=%0d y=%0d actual=%h expected=%h",scene,coord_pano_x,coord_pano_y,
                    {coord_valid_l,coord_valid_r,coord_u_l,coord_v_l,coord_u_r,coord_v_r},golden[index][113:48]); $finish;
            end
        end
        if (warp_de) begin
            index=(scene*CAM_H+warp_pano_y)*PANO_W+warp_pano_x;
            expected=golden[index];
            if (index!=checked || {warp_valid_l,warp_valid_r}!==expected[113:112] ||
                warp_x!=={1'b0,warp_pano_x} || warp_y!==warp_pano_y+12'd48 ||
                {warp_in_pano,warp_vsync,warp_hsync}!==3'b100 || (^ {warp_l_rgb,warp_r_rgb})===1'bx) begin
                $display("tb_warp_bilinear FAIL sideband index=%0d checked=%0d mask=%b expected=%b",index,checked,{warp_valid_l,warp_valid_r},expected[113:112]); $finish;
            end
            for(c=0;c<6;c=c+1) begin
                if(c<3) delta=$signed({1'b0,warp_r_rgb[c*8+:8]})-$signed({1'b0,expected[c*8+:8]});
                else delta=$signed({1'b0,warp_l_rgb[(c-3)*8+:8]})-$signed({1'b0,expected[c*8+:8]});
                if(delta<0) delta=-delta;
                if(delta>max_error) max_error=delta;
                if(delta>1) begin $display("tb_warp_bilinear FAIL rgb scene=%0d x=%0d y=%0d channel=%0d error=%0d",scene,warp_pano_x,warp_pano_y,c,delta); $finish; end
            end
            checked=checked+1; valid_eyes=valid_eyes+warp_valid_l+warp_valid_r;
        end
    end
    initial begin
        $readmemh("warp.hex",golden); $readmemh("matrices.hex",coeff);
        checked=0; max_error=0; valid_eyes=0;
        repeat(4) @(negedge clk_vout); rst_vout_n=1;
        for(scene=0;scene<7;scene=scene+1) begin
            view_mode_vout=scene<4 ? scene : 0;
            @(negedge clk_vout); scan_frame_sof=1; scan_vsync=1;
            @(negedge clk_vout); scan_frame_sof=0; scan_vsync=0;
            repeat(2400) @(negedge clk_vout);
            for(y=0;y<CAM_H;y=y+1) begin
                for(x=0;x<PANO_W;x=x+1) begin
                    @(negedge clk_vout); scan_in_pano=1; scan_de=1;
                    scan_pano_x=x; scan_pano_y=y; scan_x=x; scan_y=y+48;
                end
                @(negedge clk_vout); scan_de=0; scan_in_pano=0;
                repeat(28) @(negedge clk_vout);
            end
            repeat(30) @(negedge clk_vout);
        end
        if(tilt_span<26 || tilt_hits<1000 || checked!=7*PANO_W*CAM_H || valid_eyes<10000) $display("tb_warp_bilinear FAIL coverage");
        else $display("tb_warp_bilinear PASS pixels=%0d valid_eye_samples=%0d max_rgb_lsb=%0d tilt_span=%0d tilt_samples=%0d black_holes=0",checked,valid_eyes,max_error,tilt_span,tilt_hits);
        $finish;
    end
endmodule

module test_prefetch #(parameter EYE=0)(input wire clk,req,input wire [9:0] row_idx,
    output reg ack=0,valid=0,output reg [15:0] pixel,output reg [9:0] col,row_num,output reg done=0);
    reg [15:0] memory [0:2303];
    reg [9:0] active_row,cursor;
    reg busy=0;
    integer tick=0;
    initial if (EYE==0) $readmemh("left.hex",memory); else $readmemh("right.hex",memory);
    always @(posedge clk) begin
        tick<=tick+1; ack<=0; valid<=0; done<=0;
        if (!busy && req && !ack) begin ack<=1; active_row<=row_idx; cursor<=0; busy<=1; end
        if (busy && tick%7!=2) begin
            valid<=1; row_num<=active_row; col<=cursor; pixel<=memory[active_row*48+cursor];
            if(cursor==47) begin done<=1; busy<=0; end else cursor<=cursor+1'b1;
        end
    end
endmodule
