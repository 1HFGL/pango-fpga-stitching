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
    output wire [559:0] words,
    output wire safe
);
    // Equal isotropic scaling of both images keeps the output pixel aspect ratio.
    // The vertical guard bands at each end provide room for disparity and shear.
    localparam signed [27:0] SCALE = 28'sd61440;  // 15/16
    localparam signed [27:0] CENTER_X = PANO_W >> 1;
    localparam signed [27:0] U_BASE = ((CAM_W >> 1) << 16) - CENTER_X*SCALE;
    localparam signed [27:0] V_BASE = CAM_H << 11; // CAM_H/32 in Q16
    localparam [27:0] MAX_EXCURSION = V_BASE - 28'd32768;
    // 32 slots, rows 0..31 preloaded. Row 30 plus its bilinear neighbor
    // must both have arrived before the first active panorama pixel.
    localparam [27:0] MAX_FIRST = 28'd2031615;   // strictly below 31.0
    localparam [27:0] ROW_EXCURSION_LIMIT = MAX_EXCURSION < MAX_FIRST - V_BASE ?
                                           MAX_EXCURSION : MAX_FIRST - V_BASE;
    wire signed [27:0] half_dx = {{2{dx_q4[12]}}, dx_q4, 13'b0};
    wire signed [27:0] half_dy = {{4{dy_q4[10]}}, dy_q4, 13'b0};
    wire signed [27:0] slope = {{12{tilt_q16[15]}},tilt_q16};
    wire signed [27:0] pivot_term = slope*CENTER_X;
    wire [27:0] dy_mag = half_dy[27] ? -half_dy : half_dy;
    wire [27:0] tilt_mag = pivot_term[27] ? -pivot_term : pivot_term;
    wire [27:0] excursion = dy_mag + tilt_mag;

    // The columns of the overlap are centered by construction: uL/uR at
    // the panorama center are CAM_W/2 +/- dx/2. The true overlap is wider
    // by 16/15; rounding the raw extent inward guarantees bilinear neighbors.
    wire [11:0] dx_ceil = ({1'b0,dx_q4[12:2]} + (|dx_q4[1:0]));
    wire enough_overlap = dx_ceil + 12'd4 < CAM_W;
    wire [10:0] conservative_width = CAM_W - 2 - dx_ceil;
    wire [10:0] width_limit = (PANO_W < 256) ? PANO_W : 256;
    wire [10:0] band = conservative_width < width_limit ? conservative_width : width_limit;
    wire [10:0] start_x = CENTER_X - (band >> 1);
    wire [10:0] end_x = start_x + band - 1'b1;

    // Each output scanline advances by 15/16 source rows. Across a complete
    // eye, |slope| <= 0.025 gives <18 rows of shear for 640 samples; adding
    // the 12-row lookahead stays inside the 32-slot ring. The additional sweep
    // assertion enforces that headroom for other supported parameterizations.
    localparam integer MAX_SWEEP_SLOPE = (18*61440)/CAM_W;
    localparam integer SLOPE_LIMIT = MAX_SWEEP_SLOPE < 1638 ? MAX_SWEEP_SLOPE : 1638;
    wire [15:0] abs_slope = tilt_q16[15] ? -tilt_q16 : tilt_q16;
    assign safe = dx_q4 >= 0 && dx_q4 <= 13'sd1280 &&
                  dy_q4 >= -11'sd96 && dy_q4 <= 11'sd96 &&
                  abs_slope <= SLOPE_LIMIT && enough_overlap &&
                  V_BASE <= MAX_FIRST && excursion <= ROW_EXCURSION_LIMIT;
    wire signed [27:0] left_u = U_BASE + half_dx;
    wire signed [27:0] right_u = U_BASE - half_dx;
    wire signed [27:0] left_v = V_BASE + half_dy;
    wire signed [27:0] right_v = V_BASE - half_dy - pivot_term;
    localparam [27:0] Z=28'd0, ONE=28'd65536;
    // Low word first, identical to calib_param_reg's 20-word bank.
    assign words = {{17'd0,end_x},{17'd0,start_x},
                    ONE,Z,Z,right_v,SCALE,slope,right_u,Z,SCALE,
                    ONE,Z,Z,left_v,SCALE,Z,left_u,Z,SCALE};
endmodule
