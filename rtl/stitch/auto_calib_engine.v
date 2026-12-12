`timescale 1ns / 1ps

// Both DDR return streams and the pre-blend warped pair are in clk_vout.
// dx_q4 and dy_q4 count quarter pixels. dy is specified at panorama centre.
module auto_calib_engine (
    input wire clk, rst_n, sof, start, cancel, geometry_ok,
    input wire raw_l_valid, raw_r_valid,
    input wire [9:0] raw_l_x, raw_l_y, raw_r_x, raw_r_y,
    input wire [15:0] raw_l_rgb, raw_r_rgb,
    input wire pix_valid,
    input wire [10:0] pix_x,
    input wire [9:0] pix_y,
    input wire [23:0] pix_l_rgb, pix_r_rgb,
    output wire busy, trial, commit, raw_capture, final_view,
    output reg  wb_trigger,
    output reg [1:0] status,
    output reg signed [12:0] dx_q4,
    output reg signed [10:0] dy_q4,
    output reg signed [15:0] tilt_q16, shear_q16
);
    localparam IDLE=0, ARM=1, CAPTURE=2, SEARCH=3, DRAIN=4, EVAL=5, NEXT=6,
               LOAD_PREP=7, LOAD=8, BASE_FRAME=9, CENTRE=10, MINUS=11, PLUS=12,
               CHOOSE=13, SET_NEXT=14, VERIFY=15, PENDING=16, ADVANCE=17, RESOLVE=18;
    reg [4:0] state;
    assign busy = state != IDLE;
    assign trial = state == CENTRE || state == MINUS || state == PLUS ||
                   state == CHOOSE || state == SET_NEXT || state == VERIFY ||
                   state == PENDING;
    // Keep every search probe on exactly the same anchor footprint.
    // Only the two final verification frames use the published aperture.
    assign final_view = state==VERIFY || state==PENDING;
    assign raw_capture = state == ARM || state == CAPTURE;

    // Every 4x8 thumbnail is generated from the SAME raw frame. The four
    // left origins x=0,1,2,3 turn one pair of reads into four integer shifts.
    // The last valid centre (155) needs raw x<=638 even on the last phase.
    reg [6:0] coarse_dx;
    reg [1:0] phase;
    reg [7:0] sx;
    reg [5:0] sy;
    reg signed [3:0] coarse_dy;
    wire [8:0] cand_x = {coarse_dx,phase};
    wire [7:0] sx_end = 8'd155 - {1'b0, coarse_dx};
    wire [7:0] cur_w  = 8'd152 - {1'b0, coarse_dx};
    wire [7:0] lx = sx + {1'b0, coarse_dx};
    // Anchor the lower edge in the eye that ends first. For every dy both
    // indices stay in 2..58. Row 58 uses source rows 456..479, including the
    // last available nonperiodic strip. All hypotheses use exactly 28 rows.
    wire [5:0] yoff = {{2{coarse_dy[3]}},coarse_dy};
    wire [5:0] ly = coarse_dy[3] ? sy + yoff : sy;
    wire [5:0] ry = coarse_dy[3] ? sy : sy - yoff;
    wire [15:0] thumb_l;
    wire [3:0] thumb_r;
    wire full_l, full_r;
    wire cap = state == CAPTURE;
    auto_calib_thumb left_thumbnail(clk, rst_n, sof, cap, raw_l_valid, raw_l_x, raw_l_y,
        raw_l_rgb, {ly, lx}, thumb_l[3:0], full_l);
    auto_calib_thumb #(.PHASE(1)) left1_thumbnail(clk, rst_n, sof, cap, raw_l_valid, raw_l_x, raw_l_y,
        raw_l_rgb, {ly, lx}, thumb_l[7:4], );
    auto_calib_thumb #(.PHASE(2)) left2_thumbnail(clk, rst_n, sof, cap, raw_l_valid, raw_l_x, raw_l_y,
        raw_l_rgb, {ly, lx}, thumb_l[11:8], );
    auto_calib_thumb #(.PHASE(3)) left3_thumbnail(clk, rst_n, sof, cap, raw_l_valid, raw_l_x, raw_l_y,
        raw_l_rgb, {ly, lx}, thumb_l[15:12], );
    auto_calib_thumb right_thumbnail(clk, rst_n, sof, cap, raw_r_valid, raw_r_x, raw_r_y,
        raw_r_rgb, {ry, sx}, thumb_r, full_r);

    reg rd_valid, rd_top, rd_mid, rd_bot, compare_alias;
    wire clear_sums = state == CAPTURE || state == ADVANCE;
    wire [14:0] coarse_sum, top_sum, mid_sum, bot_sum;
    wire hyp_textured;
    auto_calib_scores scores(clk, clear_sums, rd_valid, rd_top, rd_mid, rd_bot,
        thumb_l, thumb_r, phase, coarse_sum, top_sum, mid_sum, bot_sum, hyp_textured);

    // First sweep: independently rank the complete overlap and three bands
    // with centres 128 source rows apart. A plane needs a common dy and a
    // middle peak within 4 pixels of the line through both outer peaks.
    wire [8:0] whole_x, top_x, mid_x, bot_x;
    wire signed [3:0] whole_y, top_y, mid_y, bot_y;
    wire [14:0] whole_sum, mid_best_sum;
    wire [7:0] whole_w, mid_best_w;
    wire whole_valid, top_valid, mid_valid, bot_valid;
    reg [8:0] best_cx;
    reg signed [3:0] best_cy;
    reg [7:0] best_w;
    reg [14:0] best_sum;
    reg has_best, use_plane;
    wire [8:0] dx_diff = cand_x >= best_cx ? cand_x-best_cx : best_cx-cand_x;
    wire near_best_y = coarse_dy==best_cy || coarse_dy==best_cy+4'sd1 ||
                       coarse_dy==best_cy-4'sd1;
    wire take = state==NEXT && hyp_textured;
    wire first_take = take && !compare_alias;
    wire clear_peaks = state==CAPTURE;
    wire remote_take = take && compare_alias && !(dx_diff<=9'd8 && near_best_y);
    wire [8:0] from_mid = cand_x>=mid_x ? cand_x-mid_x : mid_x-cand_x;
    wire near_mid_y = coarse_dy==mid_y || coarse_dy==mid_y+4'sd1 || coarse_dy==mid_y-4'sd1;
    wire remote_mid_take = take && compare_alias && !(from_mid<=9'd8 && near_mid_y);
    wire [14:0] far_sum, far_mid_sum;
    wire [7:0] far_w, far_mid_w;
    wire has_far, has_far_mid;
    wire [14:0] remote_sum = use_plane ? far_mid_sum : far_sum;
    wire [7:0] remote_w = use_plane ? far_mid_w : far_w;
    auto_calib_peak whole_peak(clk, clear_peaks, first_take, cand_x, coarse_dy, coarse_sum, cur_w,
        whole_valid, whole_x, whole_y, whole_sum, whole_w);
    auto_calib_peak upper_peak(clk, clear_peaks, first_take, cand_x, coarse_dy, top_sum, cur_w,
        top_valid, top_x, top_y, , );
    auto_calib_peak middle_peak(clk, clear_peaks, first_take, cand_x, coarse_dy, mid_sum, cur_w,
        mid_valid, mid_x, mid_y, mid_best_sum, mid_best_w);
    auto_calib_peak lower_peak(clk, clear_peaks, first_take, cand_x, coarse_dy, bot_sum, cur_w,
        bot_valid, bot_x, bot_y, , );
    // In the second sweep test uniqueness on the same support as the winner.
    auto_calib_peak other_peak(clk, clear_peaks, remote_take, cand_x, coarse_dy,
        coarse_sum, cur_w, has_far, , , far_sum, far_w);
    auto_calib_peak other_middle(clk, clear_peaks, remote_mid_take, cand_x, coarse_dy,
        mid_sum, cur_w, has_far_mid, , , far_mid_sum, far_mid_w);
    wire signed [10:0] band_delta = $signed({2'b0,bot_x}) - $signed({2'b0,top_x});
    wire signed [10:0] bend = $signed({2'b0,top_x}) + $signed({2'b0,bot_x})
                            - $signed({1'b0,mid_x,1'b0});
    wire sloped = top_valid && mid_valid && bot_valid && top_y==mid_y && bot_y==mid_y &&
                  bend>=-11'sd8 && bend<=11'sd8 &&
                  ((band_delta>=11'sd4 && band_delta<=11'sd40) ||
                   (band_delta<=-11'sd4 && band_delta>=-11'sd40));
    reg [22:0] load_lhs, load_rhs, mid_lhs, mid_rhs, plane_lhs, plane_rhs;
    reg [15:0] mid_area;
    // Periodic interiors often tie at several offsets. Only a unique
    // centre may override the full-frame winner and its border evidence.
    wire plane_ok = sloped && has_far_mid &&
                    plane_lhs < plane_rhs - (plane_rhs>>5);
    // Permit ties on periodic texture when a border disambiguates it. Veto
    // an independently better remote centre (1/8 relative + 1/8 per column
    // tolerance for quantisation), even if the fine gradient would be zero.
    wire [8:0] mid_dist = mid_x>=best_cx ? mid_x-best_cx : best_cx-mid_x;
    wire center_conflict = !use_plane && mid_dist>9'd8 &&
         mid_lhs > mid_rhs + (mid_rhs>>3) + {10'd0,mid_area[15:3]};
    wire coarse_unique = has_best && (use_plane ? has_far_mid : has_far) && !center_conflict &&
                         load_lhs < load_rhs - (load_rhs>>5);

    wire [20:0] frame_cost, frame_energy;
    wire frame_valid, frame_anchors_ok;
    auto_calib_metric metric(clk, rst_n, sof, pix_valid, pix_x, pix_y,
                             pix_l_rgb, pix_r_rgb, frame_cost, frame_energy,
                             frame_valid, frame_anchors_ok);
    reg [20:0] baseline_cost, winning_cost, minus_cost;
    reg winner_valid, minus_valid, baseline_correlated;
    reg signed [12:0] win_x;
    reg signed [10:0] win_y;
    reg signed [15:0] win_t;
    reg [1:0] level, axis;
    wire signed [12:0] lin_step = level==0 ? 13'sd16 : level==1 ? 13'sd8 :
                                  level==2 ? 13'sd4 : 13'sd1;
    wire signed [15:0] ang_step = level==0 ? 16'sd656 : level==1 ? 16'sd328 :
                                  level==2 ? 16'sd164 : 16'sd64;
    wire signed [12:0] step_x = axis==0 ? lin_step : 13'sd0;
    wire signed [10:0] step_y = axis==1 ? lin_step[10:0] : 11'sd0;
    wire signed [15:0] step_t = axis==2 ? ang_step : 16'sd0;
    reg plus_valid;
    reg [20:0] plus_cost;
    // Quantities come from the same fixed anchors every time; sum order is
    // exactly mean order. Missing or duplicated anchors reject a frame.
    wire good_score = frame_valid && geometry_ok;
    wire minus_wins = minus_valid && (!winner_valid || minus_cost < winning_cost) &&
                      (!plus_valid || minus_cost <= plus_cost);
    wire plus_wins = plus_valid && (!winner_valid || plus_cost < winning_cost) &&
                     !minus_wins;
    reg winning_correlated, minus_correlated, plus_correlated;
    wire [20:0] cost_limit = baseline_cost - (baseline_cost >> 5);
    wire [21:0] keep_limit = {1'b0, baseline_cost} + {4'd0, baseline_cost[20:3]};
    // A low residual alone cannot distinguish periodic copies.
    wire correlated = frame_cost < ((frame_energy >> 1) + (frame_energy >> 3));
    wire better_now = frame_cost < cost_limit ||
                      (!baseline_correlated && frame_cost < baseline_cost);
    wire keep_ok = state == PENDING && geometry_ok && !cancel &&
                   frame_valid && correlated && baseline_correlated &&
                   {1'b0, frame_cost} <= keep_limit;
    assign commit = state == PENDING && geometry_ok && !cancel &&
                    frame_valid && better_now && correlated;
    wire signed [12:0] chosen_x = minus_wins ? win_x-step_x :
                                  plus_wins ? win_x+step_x : win_x;
    wire signed [10:0] chosen_y = minus_wins ? win_y-step_y :
                                  plus_wins ? win_y+step_y : win_y;
    wire signed [15:0] chosen_t = minus_wins ? win_t-step_t :
                                  plus_wins ? win_t+step_t : win_t;
    // Keep physical representability before handing a candidate to geometry.
    function signed [12:0] limit_x;
        input signed [12:0] x;
        begin limit_x = x < 0 ? 13'sd0 : x > 1536 ? 13'sd1536 : x; end
    endfunction
    function signed [10:0] limit_y;
        input signed [10:0] y;
        begin limit_y = y < -96 ? -11'sd96 : y > 96 ? 11'sd96 : y; end
    endfunction
    function signed [15:0] limit_t;
        input signed [15:0] t;
        begin limit_t = t < -1638 ? -16'sd1638 : t > 1638 ? 16'sd1638 : t; end
    endfunction
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE; status<=0; wb_trigger<=0; dx_q4<=0; dy_q4<=0; tilt_q16<=0;
            coarse_dx<=0; coarse_dy<=0; phase<=0; sx<=0; sy<=0;
            best_cx<=0; best_cy<=0; best_sum<=0; best_w<=1; has_best<=0;
            rd_valid<=0; rd_top<=0; rd_mid<=0; rd_bot<=0;
            compare_alias<=0; use_plane<=0; shear_q16<=0;
            load_lhs<=0; load_rhs<=0; mid_lhs<=0; mid_rhs<=0;
            plane_lhs<=0; plane_rhs<=0; mid_area<=0;
            baseline_cost<=0; baseline_correlated<=0; winning_cost<=0; minus_cost<=0; plus_cost<=0;
            winner_valid<=0; minus_valid<=0; plus_valid<=0;
            winning_correlated<=0; minus_correlated<=0; plus_correlated<=0;
            win_x<=0; win_y<=0; win_t<=0; level<=0; axis<=0;
        end else if(cancel && busy) begin
            state<=IDLE; status<=3; rd_valid<=0; wb_trigger<=0;
        end else begin
            wb_trigger<=0;
            rd_valid <= state == SEARCH;
            // Delay band membership by the synchronous page-read latency.
            rd_top <= sy>=6'd9  && sy<=6'd19;
            rd_mid <= sy>=6'd25 && sy<=6'd35;
            rd_bot <= sy>=6'd41 && sy<=6'd51;
            case(state)
            IDLE: if(start) begin state<=ARM; status<=1; end
            ARM: if(sof) state<=CAPTURE;
            CAPTURE: if(sof) begin
                if(full_l && full_r) begin
                    coarse_dx<=0; coarse_dy<=-4'sd3; sx<=8'd4; sy<=6'd5;
                    phase<=0; compare_alias<=0; mid_lhs<=0; use_plane<=0;
                    shear_q16<=0; state<=SEARCH;
                end else begin state<=IDLE; status<=3; end
            end
            SEARCH: begin
                if(sx==sx_end) begin
                    sx<=8'd4;
                    if(sy==6'd58) state<=DRAIN;
                    else sy<=sy==6'd57 ? 6'd58 : sy+6'd2;
                end else sx<=sx+8'd1;
            end
            DRAIN: state<=EVAL;
            EVAL: begin
                if(compare_alias && cand_x==best_cx && coarse_dy==best_cy)
                    mid_lhs<=mid_sum*mid_best_w;
                state<=NEXT;
            end
            NEXT: begin
                // x=384 is a single phase; never score 385..387.
                if(phase==3 || coarse_dx==7'd96) state<=ADVANCE;
                else begin phase<=phase+1'b1; state<=EVAL; end
            end
            ADVANCE: begin
                sx<=8'd4; sy<=6'd5; phase<=0;
                if(coarse_dx==7'd96 && coarse_dy==4'sd3) begin
                    if(compare_alias) state<=LOAD_PREP;
                    else begin
                        best_cx<=whole_x; best_cy<=whole_y;
                        best_sum<=whole_sum; best_w<=whole_w;
                        has_best<=whole_valid;
                        compare_alias<=1; coarse_dx<=0; coarse_dy<=-4'sd3;
                        state<=SEARCH;
                    end
                end else begin
                    if(coarse_dx==7'd96) begin
                        coarse_dx<=0; coarse_dy<=coarse_dy+4'sd1;
                    end else coarse_dx<=coarse_dx+7'd1;
                    state<=SEARCH;
                end
            end
            LOAD_PREP: begin
                load_lhs<=best_sum*far_w;
                load_rhs<=far_sum*best_w;
                mid_rhs<=mid_best_sum*best_w;
                mid_area<=best_w*mid_best_w;
                plane_lhs<=mid_best_sum*far_mid_w;
                plane_rhs<=far_mid_sum*mid_best_w;
                state<=RESOLVE;
            end
            RESOLVE: begin
                if(plane_ok) begin
                    // Split disparity equally between opposite H01 terms.
                    // 65536 * (15/16) / (2 * 256 source rows) = 120.
                    shear_q16<=band_delta*16'sd120;
                    use_plane<=1; best_cx<=mid_x; best_cy<=mid_y;
                    best_sum<=mid_best_sum; best_w<=mid_best_w;
                    load_lhs<=plane_lhs; load_rhs<=plane_rhs;
                end
                state<=LOAD;
            end
            // A separate frame measures the live warp after raw capture.
            LOAD: if(sof) begin
                if(coarse_unique) state<=BASE_FRAME;
                else begin status<=3; state<=IDLE; end
            end
            BASE_FRAME: if(sof) begin
                if(!frame_anchors_ok) begin status<=3; state<=IDLE; end
                else begin
                // If the stale pre-existing warp misses the target after a large
                // near/far distance jump (frame_valid==0 despite intact anchors),
                // let the new coarse match compete as an unconstrained replacement
                // (still gated by full frame_valid + correlated in VERIFY/PENDING).
                baseline_cost<=frame_valid ? frame_cost : {21{1'b1}};
                baseline_correlated<=frame_valid && correlated;
                dx_q4 <= $signed({2'b00,best_cx,2'b0});
                dy_q4 <= $signed({{2{best_cy[3]}},best_cy,5'b0});
                tilt_q16<=0; axis<=0; level<=0; state<=CENTRE;
                end
            end
            CENTRE: if(sof) begin
                win_x<=dx_q4; win_y<=dy_q4; win_t<=tilt_q16;
                winning_cost<=frame_cost; winner_valid<=good_score;
                winning_correlated<=correlated;
                dx_q4<=limit_x(dx_q4-step_x); state<=MINUS;
            end
            MINUS: if(sof) begin
                minus_valid<=good_score; minus_cost<=frame_cost;
                minus_correlated<=correlated;
                dx_q4<=limit_x(win_x+step_x); dy_q4<=limit_y(win_y+step_y);
                tilt_q16<=limit_t(win_t+step_t); state<=PLUS;
            end
            PLUS: if(sof) begin
                plus_valid<=good_score; plus_cost<=frame_cost;
                plus_correlated<=correlated; state<=CHOOSE;
            end
            CHOOSE: begin
                win_x<=limit_x(chosen_x); win_y<=limit_y(chosen_y);
                win_t<=limit_t(chosen_t);
                if(minus_wins || plus_wins) begin
                    winning_cost<=minus_wins ? minus_cost : plus_cost;
                    winning_correlated<=minus_wins ? minus_correlated : plus_correlated;
                    winner_valid<=1;
                end
                if(axis==2) begin axis<=0; level<=level+1'b1; end
                else axis<=axis+1'b1;
                if(axis==2 && level==3) begin
                    dx_q4<=limit_x(chosen_x); dy_q4<=limit_y(chosen_y);
                    tilt_q16<=limit_t(chosen_t);
                    state<=VERIFY;
                end else state<=SET_NEXT;
            end
            SET_NEXT: if(sof) begin
                dx_q4<=limit_x(win_x-step_x); dy_q4<=limit_y(win_y-step_y);
                tilt_q16<=limit_t(win_t-step_t); state<=MINUS;
            end
            // A texture loss or scene change after a good earlier probe
            // must not publish that stale winner. Re-score the selected
            // coefficients twice, ending at the actual atomic-commit SOF.
            VERIFY: if(sof) begin
                if(winner_valid && winning_correlated && good_score && correlated &&
                   (better_now || (baseline_correlated &&
                    {1'b0,frame_cost} <= keep_limit))) state<=PENDING;
                else begin status<=3; state<=IDLE; end
            end
            PENDING: if(sof) begin
                status <= (commit || keep_ok) ? 2'd2 : 2'd3;
                wb_trigger <= commit || keep_ok;
                state <= IDLE;
            end
            default: begin state<=IDLE; status<=3; end
            endcase
        end
    end
endmodule

// Independent cost per left phase. 28*152*4=17024 fits in 15 bits;
// nonzero descriptors can exceed 4095, so texture counts need 13 bits.
module auto_calib_scores(
    input wire clk, clear, rd_valid, rd_top, rd_mid, rd_bot,
    input wire [15:0] left,
    input wire [3:0] right,
    input wire [1:0] phase,
    output wire [14:0] total, upper, middle, lower,
    output wire textured
);
    reg [14:0] all_err[0:3];
    reg [11:0] top_err[0:3], mid_err[0:3], bot_err[0:3];
    reg [12:0] count_l[0:3], count_r;
    always @(posedge clk) begin
        if(clear) count_r<=0;
        else if(rd_valid && |right) count_r<=count_r+1'b1;
    end
    genvar p;
    generate for(p=0;p<4;p=p+1) begin: lane
        wire [3:0] l = left[4*p+:4];
        wire [3:0] diff = l ^ right;
        wire [2:0] err = {2'b0,diff[0]} + {2'b0,diff[1]} +
                         {2'b0,diff[2]} + {2'b0,diff[3]};
        always @(posedge clk) begin
            if(clear) begin
                all_err[p]<=0; count_l[p]<=0;
                top_err[p]<=0; mid_err[p]<=0; bot_err[p]<=0;
            end else if(rd_valid) begin
                all_err[p]<=all_err[p]+{12'd0,err};
                if(|l) count_l[p]<=count_l[p]+1'b1;
                if(rd_top) top_err[p]<=top_err[p]+{9'd0,err};
                if(rd_mid) mid_err[p]<=mid_err[p]+{9'd0,err};
                if(rd_bot) bot_err[p]<=bot_err[p]+{9'd0,err};
            end
        end
    end endgenerate
    assign total=all_err[phase];
    assign upper={3'b0,top_err[phase]};
    assign middle={3'b0,mid_err[phase]};
    assign lower={3'b0,bot_err[phase]};
    assign textured=count_l[phase]>=13'd64 && count_r>=13'd64;
endmodule

// EVAL registers both cross products; NEXT updates one minimum. The bank
// width varies with the valid overlap, so raw Hamming sums cannot be ranked.
module auto_calib_peak(
    input wire clk, clear, take,
    input wire [8:0] dx,
    input wire signed [3:0] dy,
    input wire [14:0] score,
    input wire [7:0] width,
    output reg valid,
    output reg [8:0] x,
    output reg signed [3:0] y,
    output reg [14:0] best,
    output reg [7:0] best_width
);
    reg [22:0] cand_prod, best_prod;
    always @(posedge clk) begin
        cand_prod<=score*best_width;
        best_prod<=best*width;
        if(clear) begin
            valid<=0; x<=0; y<=0; best<=0; best_width<=1;
        end else if(take && (!valid || cand_prod<best_prod)) begin
            valid<=1; x<=dx; y<=dy; best<=score; best_width<=width;
        end
    end
endmodule

// 4x8 means, [1,2,1]/4 horizontal smoothing and symmetric ternary Census.
// PHASE only changes the horizontal origin. Frame integrity always checks
// raw 640x480 coordinates, including pixels outside the last complete tile.
// Two 4-bit tiles pack into each byte across three 2048x8 synchronous BRAM
// pages (20 rows x 80 bytes = 1600 bytes/page = 1 GTP_DRM18K per page).
module auto_calib_thumb #(parameter [9:0] PHASE=0) (
    input wire clk, rst_n, sof, capture, valid,
    input wire [9:0] raw_x, y,
    input wire [15:0] rgb,
    input wire [13:0] read_addr,
    output wire [3:0] read_gradient,
    output wire complete
);
    wire [7:0] red={rgb[15:11],rgb[15:13]};
    wire [7:0] green={rgb[10:5],rgb[10:9]};
    wire [7:0] blue={rgb[4:0],rgb[4:2]};
    wire [9:0] lum_sum={2'b0,red}+{1'b0,green,1'b0}+{2'b0,blue};
    wire [7:0] lum = lum_sum[9:2];
    // The DDR line reader finishes an outstanding old-page request across
    // SOF. Discard that tail before collecting the new page's first row.
    reg started;
    wire first = raw_x==0 && y==0;
    wire [9:0] x = raw_x - PHASE;
    wire raw_active = capture && valid && (started || first) && raw_x<640 && y<480;
    wire active = raw_active && x<640;
    wire [7:0] col = x[9:2];
    wire [5:0] ty = y[8:3];
    reg [9:0] horiz;
    (* syn_ramstyle="distributed" *) reg [12:0] partial[0:159];
    reg [12:0] old_sum;
    (* syn_ramstyle="distributed" *) reg [7:0] row_m1[0:159];
    (* syn_ramstyle="distributed" *) reg [7:0] row_m2[0:159];
    reg [7:0] raw_m1, raw_m2;
    reg [7:0] r1_read, r2_read;
    reg [7:0] r0_d1, r0_d2;
    reg [7:0] r1_d1, r1_d2, r1_d3, r1_d4;
    reg [7:0] r2_d1, r2_d2;
    reg [3:0] even_nib;

    wire [9:0] row_sum = horiz + {2'b0, lum};
    wire [12:0] tile_sum = (y[2:0]==3'd0 ? 13'd0 : old_sum) + {3'b0, row_sum};
    wire [7:0] tile_avg = tile_sum[12:5];
    wire tile_end = active && x[1:0]==2'd3 && y[2:0]==3'd7;
    wire [9:0] sm_sum = {2'b0, raw_m2} + {1'b0, raw_m1, 1'b0} + {2'b0, tile_avg} + 10'd2;
    wire [7:0] sm_cur = sm_sum[9:2];
    wire [7:0] sc = col - 8'd1;

    // At tile_end with col=7..158 (sc=6..157, cx=col-3=4..155, cy=ty-1=1..58):
    // E=r1_read (sc), W=r1_d4 (sc-4), S=r0_d2 (sc-2), N=r2_d2 (sc-2).
    wire [3:0] census4 = {
        ({1'b0, r1_read} > {1'b0, r1_d4} + 9'd3),
        ({1'b0, r1_d4}   > {1'b0, r1_read} + 9'd3),
        ({1'b0, r0_d2}   > {1'b0, r2_d2} + 9'd3),
        ({1'b0, r2_d2}   > {1'b0, r0_d2} + 9'd3)
    };
    wire census_valid = tile_end && ty >= 6'd2 && col >= 8'd7 && col <= 8'd158;
    wire [5:0] cy = ty - 6'd1;
    wire [7:0] cx = col - 8'd3;
    wire census_wr = census_valid && cx[0];
    wire [1:0] wr_page = (cy >= 6'd40) ? 2'd2 : (cy >= 6'd20) ? 2'd1 : 2'd0;
    wire [5:0] wr_ry   = (cy >= 6'd40) ? (cy - 6'd40) : (cy >= 6'd20) ? (cy - 6'd20) : cy;
    wire [10:0] wr_off = {wr_ry[4:0], 6'd0} + {2'd0, wr_ry[4:0], 4'd0} + {4'd0, cx[7:1]};

    wire [5:0] rd_y = read_addr[13:8];
    wire [7:0] rd_x = read_addr[7:0];
    wire [1:0] rd_page = (rd_y >= 6'd40) ? 2'd2 : (rd_y >= 6'd20) ? 2'd1 : 2'd0;
    wire [5:0] rd_ry   = (rd_y >= 6'd40) ? (rd_y - 6'd40) : (rd_y >= 6'd20) ? (rd_y - 6'd20) : rd_y;
    wire [10:0] rd_off = {rd_ry[4:0], 6'd0} + {2'd0, rd_ry[4:0], 4'd0} + {4'd0, rd_x[7:1]};

    always @(posedge clk) begin
        if(active) begin
            if(x[1:0]==2'd0) horiz <= {2'b0, lum};
            else horiz <= row_sum;
            if(x[1:0]==2'd2) old_sum <= partial[col];
            if(x[1:0]==2'd2 && y[2:0]==3'd7 && col >= 8'd1) begin
                r1_read <= row_m1[sc];
                r2_read <= row_m2[sc];
            end
            if(x[1:0]==2'd3) partial[col] <= tile_sum;
            if(tile_end) begin
                raw_m2 <= raw_m1;
                raw_m1 <= tile_avg;
                if(col >= 8'd2) begin
                    row_m2[sc] <= r1_read;
                    row_m1[sc] <= sm_cur;
                    r0_d2 <= r0_d1; r0_d1 <= sm_cur;
                    r1_d4 <= r1_d3; r1_d3 <= r1_d2; r1_d2 <= r1_d1; r1_d1 <= r1_read;
                    r2_d2 <= r2_d1; r2_d1 <= r2_read;
                end
                if(census_valid && !cx[0]) even_nib <= census4;
            end
        end
    end

    wire [7:0] page_value[0:2];
    reg [1:0] page_sel;
    reg hi_sel;
    always @(posedge clk) begin
        page_sel <= rd_page;
        hi_sel   <= rd_x[0];
    end
    genvar p;
    generate for(p=0;p<3;p=p+1) begin: thumb_page
        (* syn_ramstyle="block_ram" *) reg [7:0] ram[0:2047];
        reg [7:0] q;
        always @(posedge clk) begin
            if(census_wr && wr_page==p)
                ram[wr_off] <= {census4, even_nib};
            q <= ram[rd_off];
        end
        assign page_value[p] = q;
    end endgenerate
    wire [7:0] rd_byte = (page_sel == 2'd2) ? page_value[2] :
                         (page_sel == 2'd1) ? page_value[1] : page_value[0];
    assign read_gradient = hi_sel ? rd_byte[7:4] : rd_byte[3:0];

    reg [9:0] next_x, next_y;
    reg damaged;
    assign complete = next_y==480 && !damaged;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin next_x<=0; next_y<=0; damaged<=0; started<=0; end
        else if(sof) begin next_x<=0; next_y<=0; damaged<=0; started<=0; end
        else if(raw_active) begin
            started<=1;
            if(raw_x!=next_x || y!=next_y) damaged<=1;
            if(raw_x==639) begin next_x<=0; next_y<=next_y+1'b1; end
            else next_x<=next_x+1'b1;
        end
    end
endmodule

// Fixed central anchors common to every supported translation up to dx=384 px.
// Signed 2D 4-px box-averaged luminance gradients (avg4(x)-avg4(x-4) horizontally,
// avg4(y)-avg4(y-4) vertically) suppress sensor noise 4x and widen the fine-search
// capture basin from +/-1 px to +/-4 px so mild screen pitch/yaw tilt still locks.
module auto_calib_metric (
    input wire clk, rst_n, sof, valid,
    input wire [10:0] x,
    input wire [9:0] y,
    input wire [23:0] rgb_l, rgb_r,
    output reg [20:0] cost, energy,
    output wire sufficient,
    output wire anchors_ok
);
    function [7:0] luma;
        input [23:0] rgb;
        reg [9:0] sum;
        begin sum={2'b0,rgb[23:16]}+{1'b0,rgb[15:8],1'b0}+
                  {2'b0,rgb[7:0]};
              luma=sum[9:2];
        end
    endfunction
    function [8:0] magnitude;
        input signed [8:0] n;
        begin magnitude=n[8] ? (~n+1'b1) : n; end
    endfunction
    function [9:0] magnitude10;
        input signed [9:0] n;
        begin magnitude10=n[9] ? (~n+1'b1) : n; end
    endfunction

    reg prev_valid;
    reg [10:0] prev_x;
    reg [9:0] prev_y;
    wire [7:0] now_l = luma(rgb_l), now_r = luma(rgb_r);
    wire cont = prev_valid && (x == prev_x + 11'd1) && (y == prev_y);

    // 4-pixel horizontal box sums inside x[2:0]=0..6 (strictly x in [384..638],
    // never touching x=639 where 1:1 identity warps lack a right bilinear tap):
    // prev4 = avg(x[2:0]=0..3), cur4 = avg(x[2:0]=3..6) -> 3-px horizontal span.
    reg [9:0] sum0_l, sum0_r, sum1_l, sum1_r;
    reg [1:0] h0_cnt, h1_cnt;
    reg [7:0] prev4_l, prev4_r;
    reg half0_ok;
    wire [9:0] sum0_l_n = sum0_l + {2'b0, now_l};
    wire [9:0] sum0_r_n = sum0_r + {2'b0, now_r};
    wire [9:0] sum1_l_n = sum1_l + {2'b0, now_l};
    wire [9:0] sum1_r_n = sum1_r + {2'b0, now_r};
    wire [7:0] cur4_l = sum1_l_n[9:2];
    wire [7:0] cur4_r = sum1_r_n[9:2];
    wire half1_ok = valid && cont && (h1_cnt == 2'd3);

    // 32-column previous-row cache for vertical gradient gy across dy = 4 rows.
    reg [7:0] top_l[0:31], top_r[0:31];
    reg [31:0] top_ok;
    reg [9:0] top_row;
    wire [4:0] col_idx = x[7:3] - 5'd16;
    wire in_x = valid && x >= 11'd384 && x < 11'd640;
    wire above_sample = in_x && half1_ok && y >= 10'd44 && y < 10'd428 &&
                        x[2:0] == 3'd6 && y[2:0] == 3'd4;
    wire anchor = in_x && half1_ok && half0_ok && y >= 10'd48 && y < 10'd432 &&
                  x[2:0] == 3'd6 && y[2:0] == 3'd0;
    wire has_y = top_ok[col_idx] && (top_row + 10'd4 == y);

    reg signed [8:0] gl_x, gr_x, gl_y, gr_y;
    reg a_valid, b_valid;
    wire signed [9:0] delta_x = $signed({gl_x[8],gl_x}) - $signed({gr_x[8],gr_x});
    wire signed [9:0] delta_y = $signed({gl_y[8],gl_y}) - $signed({gr_y[8],gr_y});
    wire [8:0] mag_lx = magnitude(gl_x), mag_rx = magnitude(gr_x);
    wire [8:0] mag_ly = magnitude(gl_y), mag_ry = magnitude(gr_y);
    reg [10:0] residual, texture;
    reg edge_l, edge_r;
    reg [11:0] count, edges_l, edges_r;
    // Check anchor order as well as count: replayed points cannot mask gaps.
    reg bad_order;
    reg [10:0] expect_x;
    reg [9:0] expect_y;
    assign anchors_ok = !bad_order && count == 12'd1536;
    assign sufficient = anchors_ok && edges_l >= 12'd24 && edges_r >= 12'd24;

    always @(posedge clk) begin
        if(above_sample) begin
            top_l[col_idx] <= cur4_l;
            top_r[col_idx] <= cur4_r;
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            prev_valid<=0; prev_x<=0; prev_y<=0;
            sum0_l<=0; sum0_r<=0; sum1_l<=0; sum1_r<=0;
            h0_cnt<=0; h1_cnt<=0; prev4_l<=0; prev4_r<=0; half0_ok<=0;
            top_ok<=0; top_row<=0;
            gl_x<=0; gr_x<=0; gl_y<=0; gr_y<=0; a_valid<=0; b_valid<=0;
            residual<=0; texture<=0; edge_l<=0; edge_r<=0;
            count<=0; edges_l<=0; edges_r<=0;
            cost<=0; energy<=0; bad_order<=0; expect_x<=11'd390; expect_y<=10'd48;
        end else if(sof) begin
            prev_valid<=0; h0_cnt<=0; h1_cnt<=0; half0_ok<=0;
            top_ok<=0; top_row<=0;
            a_valid<=0; b_valid<=0; count<=0; edges_l<=0; edges_r<=0;
            cost<=0; energy<=0; bad_order<=0; expect_x<=11'd390; expect_y<=10'd48;
        end else begin
            prev_valid <= valid;
            if(valid) begin
                prev_x <= x; prev_y <= y;
            end
            if(in_x) begin
                case(x[2:0])
                3'd0: begin
                    sum0_l <= {2'b0, now_l}; sum0_r <= {2'b0, now_r};
                    h0_cnt <= 2'd1; half0_ok <= 1'b0;
                end
                3'd1, 3'd2: begin
                    if(cont && h0_cnt != 2'd0) begin
                        sum0_l <= sum0_l_n; sum0_r <= sum0_r_n;
                        h0_cnt <= h0_cnt + 2'd1;
                    end else h0_cnt <= 2'd0;
                end
                3'd3: begin
                    if(cont && h0_cnt == 2'd3) begin
                        prev4_l <= sum0_l_n[9:2]; prev4_r <= sum0_r_n[9:2];
                        half0_ok <= 1'b1;
                    end else half0_ok <= 1'b0;
                    sum1_l <= {2'b0, now_l}; sum1_r <= {2'b0, now_r};
                    h1_cnt <= 2'd1;
                end
                3'd4, 3'd5: begin
                    if(cont && h1_cnt != 2'd0) begin
                        sum1_l <= sum1_l_n; sum1_r <= sum1_r_n;
                        h1_cnt <= h1_cnt + 2'd1;
                    end else h1_cnt <= 2'd0;
                end
                default: begin end
                endcase
            end else begin
                h0_cnt <= 2'd0; h1_cnt <= 2'd0; half0_ok <= 1'b0;
            end
            if(above_sample) begin
                if(y != top_row) begin
                    top_ok  <= 32'd1 << col_idx;
                    top_row <= y;
                end else begin
                    top_ok[col_idx] <= 1'b1;
                end
            end
            a_valid <= anchor;
            if(anchor) begin
                if(x != expect_x || y != expect_y || !has_y) bad_order <= 1'b1;
                if(x == 11'd638) begin expect_x <= 11'd390; expect_y <= expect_y + 10'd8; end
                else expect_x <= expect_x + 11'd8;
                gl_x <= $signed({1'b0, cur4_l}) - $signed({1'b0, prev4_l});
                gr_x <= $signed({1'b0, cur4_r}) - $signed({1'b0, prev4_r});
                gl_y <= $signed({1'b0, cur4_l}) - $signed({1'b0, top_l[col_idx]});
                gr_y <= $signed({1'b0, cur4_r}) - $signed({1'b0, top_r[col_idx]});
                top_ok[col_idx] <= 1'b0;
            end
            b_valid  <= a_valid;
            residual <= {1'b0, magnitude10(delta_x)} + {1'b0, magnitude10(delta_y)};
            texture  <= {2'b0, mag_lx} + {2'b0, mag_rx} + {2'b0, mag_ly} + {2'b0, mag_ry};
            edge_l   <= (mag_lx >= 9'd3) || (mag_ly >= 9'd3);
            edge_r   <= (mag_rx >= 9'd3) || (mag_ry >= 9'd3);
            if(b_valid) begin
                count <= count + 1'b1;
                cost  <= cost + {10'd0, residual};
                energy <= energy + {10'd0, texture};
                if(edge_l) edges_l <= edges_l + 1'b1;
                if(edge_r) edges_r <= edges_r + 1'b1;
            end
        end
    end
endmodule
