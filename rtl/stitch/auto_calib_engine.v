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
    output wire busy, trial, commit, raw_capture,
    output reg  wb_trigger,
    output reg [1:0] status,
    output reg signed [12:0] dx_q4,
    output reg signed [10:0] dy_q4,
    output reg signed [15:0] tilt_q16
);
    localparam IDLE=0, ARM=1, CAPTURE=2, SEARCH=3, DRAIN=4, EVAL=5, NEXT=6,
               LOAD_PREP=7, LOAD=8, BASE_FRAME=9, CENTRE=10, MINUS=11, PLUS=12,
               CHOOSE=13, SET_NEXT=14, VERIFY=15, PENDING=16;
    reg [4:0] state;
    assign busy = state != IDLE;
    assign trial = state == CENTRE || state == MINUS || state == PLUS ||
                   state == CHOOSE || state == SET_NEXT || state == VERIFY ||
                   state == PENDING;
    assign raw_capture = state == ARM || state == CAPTURE;

    // Full-frame 160x60 coarse search (4-px horizontal stride, 8-px vertical stride,
    // dx = 0..384 px across coarse_dx = 0..96, dy = -24..+24 px across coarse_dy = -3..+3).
    // Evaluates the entire valid horizontal overlap sx = 4..(155-coarse_dx) across
    // 26 vertically strided rows (sy = 5,7,...,55 -> y = 32..471 including top/bottom bars)
    // and compares mean Hamming error via registered cross-multiplication (zero dividers).
    reg [6:0] coarse_dx, best_cx;
    reg [7:0] sx;
    reg [5:0] sy;
    reg signed [3:0] coarse_dy, best_cy;
    wire [7:0] sx_end = 8'd155 - {1'b0, coarse_dx};
    wire [7:0] cur_w  = 8'd152 - {1'b0, coarse_dx};
    wire [7:0] lx = sx + {1'b0, coarse_dx};
    wire [5:0] ly = sy + {{2{coarse_dy[3]}}, coarse_dy};
    wire [3:0] thumb_l, thumb_r;
    wire full_l, full_r;
    wire cap = state == CAPTURE;
    auto_calib_thumb left_thumbnail(clk, rst_n, sof, cap, raw_l_valid, raw_l_x, raw_l_y,
        raw_l_rgb, {ly, lx}, thumb_l, full_l);
    auto_calib_thumb right_thumbnail(clk, rst_n, sof, cap, raw_r_valid, raw_r_x, raw_r_y,
        raw_r_rgb, {sy, sx}, thumb_r, full_r);

    wire [3:0] census_xor = thumb_l ^ thumb_r;
    wire [2:0] coarse_err = {2'b0, census_xor[0]} + {2'b0, census_xor[1]} +
                            {2'b0, census_xor[2]} + {2'b0, census_xor[3]};
    reg rd_valid;
    reg [14:0] coarse_sum, best_sum, remote_sum;
    reg [7:0] best_w, remote_w;
    reg has_best, has_remote, compare_alias;
    reg [11:0] coarse_edges_l, coarse_edges_r;
    reg [22:0] cand_prod, best_prod, rem_cand_prod, rem_best_prod;
    reg [22:0] load_lhs, load_rhs;
    wire [6:0] dx_diff = coarse_dx >= best_cx ? (coarse_dx - best_cx) : (best_cx - coarse_dx);
    wire near_best_x = (dx_diff <= 7'd2);
    wire near_best_y = coarse_dy==best_cy || coarse_dy==best_cy+4'sd1 ||
                       coarse_dy==best_cy-4'sd1;
    wire hyp_textured = (coarse_edges_l >= 12'd64) && (coarse_edges_r >= 12'd64);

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
    // 4-px smoothed 2D gradient ratio stays < 0.50 even under 15 deg screen tilt
    // while uncorrelated random/shifted warps stay > 0.70.
    wire correlated = frame_cost < ((frame_energy >> 1) + (frame_energy >> 3));
    wire better_now = frame_cost < cost_limit ||
                      (!baseline_correlated && frame_cost < baseline_cost);
    wire better_win = winning_cost < cost_limit ||
                      (!baseline_correlated && winning_cost < baseline_cost);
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
            coarse_dx<=0; coarse_dy<=0; best_cx<=0; best_cy<=0;
            sx<=0; sy<=0; rd_valid<=0; coarse_sum<=0; best_sum<=0; remote_sum<=0;
            best_w<=8'd1; remote_w<=8'd1; has_best<=0; has_remote<=0; compare_alias<=0;
            coarse_edges_l<=0; coarse_edges_r<=0;
            cand_prod<=0; best_prod<=0; rem_cand_prod<=0; rem_best_prod<=0;
            load_lhs<=0; load_rhs<=0;
            baseline_cost<=0; baseline_correlated<=0; winning_cost<=0; minus_cost<=0; plus_cost<=0;
            winner_valid<=0; minus_valid<=0; plus_valid<=0;
            winning_correlated<=0; minus_correlated<=0; plus_correlated<=0;
            win_x<=0; win_y<=0; win_t<=0; level<=0; axis<=0;
        end else if(cancel && busy) begin
            state<=IDLE; status<=3; rd_valid<=0; wb_trigger<=0;
        end else begin
            wb_trigger<=0;
            rd_valid <= state == SEARCH;
            if(rd_valid) begin
                coarse_sum<=coarse_sum+{12'd0,coarse_err};
                if(thumb_l != 4'd0) coarse_edges_l<=coarse_edges_l+1'b1;
                if(thumb_r != 4'd0) coarse_edges_r<=coarse_edges_r+1'b1;
            end
            case(state)
            IDLE: if(start) begin state<=ARM; status<=1; end
            ARM: if(sof) state<=CAPTURE;
            CAPTURE: if(sof) begin
                if(full_l && full_r) begin
                    coarse_dx<=7'd0; coarse_dy<=-4'sd3; sx<=8'd4; sy<=6'd5;
                    coarse_sum<=0; coarse_edges_l<=0; coarse_edges_r<=0;
                    best_sum<={15{1'b1}}; best_w<=8'd1; has_best<=0;
                    remote_sum<={15{1'b1}}; remote_w<=8'd1; has_remote<=0;
                    compare_alias<=0;
                    state<=SEARCH;
                end else begin state<=IDLE; status<=3; end
            end
            SEARCH: begin
                if(sx==sx_end) begin
                    sx<=8'd4;
                    if(sy==6'd55) state<=DRAIN;
                    else sy<=sy+6'd2;
                end else sx<=sx+8'd1;
            end
            DRAIN: state<=EVAL;
            EVAL: begin
                cand_prod     <= coarse_sum * best_w;
                best_prod     <= best_sum * cur_w;
                rem_cand_prod <= coarse_sum * remote_w;
                rem_best_prod <= remote_sum * cur_w;
                state         <= NEXT;
            end
            NEXT: begin
                if(!compare_alias && hyp_textured && (!has_best || cand_prod < best_prod)) begin
                    best_cx<=coarse_dx; best_cy<=coarse_dy;
                    best_sum<=coarse_sum; best_w<=cur_w; has_best<=1'b1;
                end
                if(compare_alias && hyp_textured && !(near_best_x && near_best_y) &&
                   (!has_remote || rem_cand_prod < rem_best_prod)) begin
                    remote_sum<=coarse_sum; remote_w<=cur_w; has_remote<=1'b1;
                end
                if(coarse_dx==7'd96 && coarse_dy==4'sd3 && compare_alias) state<=LOAD_PREP;
                else begin
                    sx<=8'd4; sy<=6'd5; coarse_sum<=0; coarse_edges_l<=0; coarse_edges_r<=0;
                    if(coarse_dx==7'd96 && coarse_dy==4'sd3) begin
                        compare_alias<=1'b1; coarse_dx<=7'd0; coarse_dy<=-4'sd3;
                    end else if(coarse_dx==7'd96) begin
                        coarse_dx<=7'd0; coarse_dy<=coarse_dy+4'sd1;
                    end else coarse_dx<=coarse_dx+7'd1;
                    state<=SEARCH;
                end
            end
            LOAD_PREP: begin
                load_lhs <= best_sum * remote_w;
                load_rhs <= remote_sum * best_w;
                state    <= LOAD;
            end
            // Raw capture can temporarily request identity geometry. Measure
            // the pre-existing live warp over a separate complete frame.
            LOAD: if(sof) begin
                // Require >= 3.125% mean-Hamming separation from the best non-adjacent
                // remote dip: rejects periodic aliases while accepting tilted scenes.
                if(has_best && has_remote && (load_lhs < load_rhs - (load_rhs >> 5)))
                    state<=BASE_FRAME;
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
                dx_q4 <= $signed({2'b00,best_cx,4'b0});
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
                   ((better_win && better_now) ||
                    (baseline_correlated && {1'b0,winning_cost} <= keep_limit &&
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

// Full-frame 160x60 thumbnail (4x8 pixel tiles across x=0..639, y=0..479).
// Horizontal [1,2,1]/4 smoothing eliminates 4-px half-tile phase aliasing on
// periodic chessboards, followed by symmetric 4-bit central-difference ternary
// Census (E vs W across +/-8 px, S vs N across +/-8 px, deadband T=3).
// Two 4-bit tiles pack into each byte across three 2048x8 synchronous BRAM
// pages (20 rows x 80 bytes = 1600 bytes/page = 1 GTP_DRM18K per page).
module auto_calib_thumb (
    input wire clk, rst_n, sof, capture, valid,
    input wire [9:0] x, y,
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
    wire first = x==0 && y==0;
    wire active = capture && valid && (started || first) && x<640 && y<480;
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
        else if(active) begin
            started<=1;
            if(x!=next_x || y!=next_y) damaged<=1;
            if(x==639) begin next_x<=0; next_y<=next_y+1'b1; end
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
