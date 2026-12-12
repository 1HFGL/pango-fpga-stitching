// Safe affine subset of the normal Q12.16 inverse-homography register bank.
`timescale 1ns / 1ps
module auto_calib_geometry #(
    parameter integer CAM_W=640,
    parameter integer PANO_W=1024,
    parameter integer CAM_H=480
) (
    input wire signed [12:0] dx_q4,   // uL-uR, quarter-pixel units
    input wire signed [10:0] dy_q4,   // vL-vR at x=PANO_W/2, quarter-pixel units
    input wire signed [15:0] tilt_q16,
    input wire final_view,
    input wire signed [15:0] shear_q16, // left H01; right H01 is its negative
    output wire [559:0] words,
    output wire safe
);
    localparam signed [27:0] CENTER_X = PANO_W >> 1;
    localparam signed [27:0] CENTER_Y = CAM_H >> 1;
    wire signed [27:0] half_dx = {{2{dx_q4[12]}}, dx_q4, 13'b0};
    wire signed [27:0] half_dy = {{4{dy_q4[10]}}, dy_q4, 13'b0};
    wire signed [27:0] slope = {{12{tilt_q16[15]}},tilt_q16};
    wire signed [27:0] pivot_term = slope*CENTER_X;
    wire [27:0] dy_mag = half_dy[27] ? -half_dy : half_dy;
    wire [27:0] tilt_mag = pivot_term[27] ? -pivot_term : pivot_term;
    wire [27:0] excursion = dy_mag + tilt_mag;

    // Preserve the pixel aspect ratio. A flat rig need not throw away 15
    // rows at each end: choose the largest guarded 640x480 aperture. Keep
    // the 15/16 pitch scale used to convert the measured band difference.
    wire wide = final_view && shear_q16==0 && CAM_H==480 && CAM_W==640 && PANO_W==1024;
    wire signed [27:0] scale = !wide ? 28'sd61440 :
                    excursion <= 28'd28672  ? 28'sd65280 :  // 255/256
                    excursion <= 28'd212992 ? 28'sd64512 :  // 63/64
                    excursion <= 28'd458752 ? 28'sd63488 :  // 31/32
                                              28'sd61440;   // 15/16
    wire signed [27:0] u_base = ((CAM_W >> 1) << 16) - CENTER_X*scale;
    wire signed [27:0] v_base = CENTER_Y*(28'sd65536-scale);
    wire signed [27:0] shear = {{12{shear_q16[15]}},shear_q16};
    wire signed [27:0] shear_pivot = shear*CENTER_Y;
    wire [27:0] shear_mag = shear_pivot[27] ? -shear_pivot : shear_pivot;
    wire [15:0] abs_shear = shear_q16[15] ? -shear_q16 : shear_q16;
    // At x=384 and 639 the complete 256-column scoring band must have
    // bilinear neighbours in both eyes for every row, even under shear.
    wire [28:0] u_extent = {1'b0,half_dx} + {1'b0,shear_mag};
    // Right edge is tighter: 320 + 127*(15/16) + extent must
    // stay strictly below 639. At that bound x=384 also stays >=0.
    localparam integer U_LIMIT = ((CAM_W - 1 - (CAM_W >> 1)) << 16) - 127*61440;
    wire horiz_safe = abs_shear<=16'd4800 && u_extent<U_LIMIT;
    // With zero shear even the widest view has a spare half-pixel at
    // dx=384. Otherwise the scale is fixed at 15/16 (U_LIMIT above).
    // At most row 30 plus one neighbour may be needed before the first
    // active pixel. Reserve at least half a row at the bottom.
    localparam integer MAX_V_BASE = (CAM_H >> 1)*4096;
    wire rows_safe = MAX_V_BASE+excursion < 28'd2031616 &&
                     excursion + 28'd32768 <= MAX_V_BASE;

    // The columns of the overlap are centered by construction: uL/uR at
    // the panorama centre are CAM_W/2 +/- dx/2. The horizontal safety
    // check protects the entire seam interval, including the end rows.
    wire [11:0] dx_ceil = ({1'b0,dx_q4[12:2]} + (|dx_q4[1:0]));
    wire enough_overlap = dx_ceil + 12'd4 < CAM_W;
    wire [10:0] conservative_width = CAM_W - 2 - dx_ceil;
    wire [10:0] width_limit = (PANO_W < 256) ? PANO_W : 256;
    wire [10:0] band = conservative_width < width_limit ? conservative_width : width_limit;
    wire [10:0] start_x = CENTER_X - (band >> 1);
    wire [10:0] end_x = start_x + band - 1'b1;

    // Each output scanline advances by at most one row. Across a complete
    // eye, |slope| <= 0.025 gives <18 rows of shear for 640 samples; adding
    // the 12-row lookahead stays inside the 32-slot ring. The additional sweep
    // assertion enforces that headroom for other supported parameterizations.
    localparam integer MAX_SWEEP_SLOPE = (18*61440)/CAM_W;
    localparam integer SLOPE_LIMIT = MAX_SWEEP_SLOPE < 1638 ? MAX_SWEEP_SLOPE : 1638;
    wire [15:0] abs_slope = tilt_q16[15] ? -tilt_q16 : tilt_q16;
    assign safe = dx_q4 >= 0 && dx_q4 <= 13'sd1536 &&
                  dy_q4 >= -11'sd96 && dy_q4 <= 11'sd96 &&
                  abs_slope <= SLOPE_LIMIT && enough_overlap &&
                  rows_safe && horiz_safe;
    wire signed [27:0] left_u = u_base + half_dx - shear_pivot;
    wire signed [27:0] right_u = u_base - half_dx + shear_pivot;
    wire signed [27:0] left_v = v_base + half_dy;
    wire signed [27:0] right_v = v_base - half_dy - pivot_term;
    wire signed [27:0] right_shear = -shear;
    localparam [27:0] Z=28'd0, ONE=28'd65536;
    // Low word first, identical to calib_param_reg's 20-word bank.
    assign words = {{17'd0,end_x},{17'd0,start_x},
                    ONE,Z,Z,right_v,scale,slope,right_u,right_shear,scale,
                    ONE,Z,Z,left_v,scale,Z,left_u,shear,scale};
endmodule
