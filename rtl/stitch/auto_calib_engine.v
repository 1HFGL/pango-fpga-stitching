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
    output reg [1:0] status,
    output reg signed [12:0] dx_q4,
    output reg signed [10:0] dy_q4,
    output reg signed [15:0] tilt_q16
);
    localparam IDLE=0, ARM=1, CAPTURE=2, SEARCH=3, DRAIN=4, NEXT=5,
               LOAD=6, CENTRE=7, MINUS=8, PLUS=9, CHOOSE=10, SET_NEXT=11,
               PENDING=12, BASE_FRAME=13, VERIFY=14;
    reg [3:0] state;
    assign busy = state != IDLE;
    assign trial = state == CENTRE || state == MINUS || state == PLUS ||
                   state == CHOOSE || state == SET_NEXT || state == VERIFY ||
                   state == PENDING;
    assign raw_capture = state == ARM || state == CAPTURE;

    reg [5:0] coarse_dx, best_cx, sx, sy;
    reg signed [3:0] coarse_dy, best_cy;
    wire [5:0] lx = sx + coarse_dx;
    wire [5:0] ly = sy + {{2{coarse_dy[3]}},coarse_dy};
    wire [7:0] thumb_l,thumb_r;
    wire full_l,full_r;
    wire cap = state == CAPTURE;
    auto_calib_thumb left_thumbnail(clk,rst_n,sof,cap,raw_l_valid,raw_l_x,raw_l_y,
        raw_l_rgb,{ly,lx},thumb_l,full_l);
    auto_calib_thumb right_thumbnail(clk,rst_n,sof,cap,raw_r_valid,raw_r_x,raw_r_y,
        raw_r_rgb,{sy,sx},thumb_r,full_r);

    // All hypotheses sample the same stationary right-hand rectangle. Its
    // texture mask and sample count are therefore independent of disparity.
    wire [7:0] rg_abs = thumb_r[7] ? (~thumb_r + 1'b1) : thumb_r;
    wire textured = rg_abs >= 2;
    wire signed [8:0] gd = $signed({thumb_l[7],thumb_l}) -
                            $signed({thumb_r[7],thumb_r});
    wire [8:0] coarse_err = gd[8] ? (~gd + 1'b1) : gd;
    reg rd_valid;
    reg [18:0] coarse_sum, best_sum, remote_sum;
    reg compare_alias;
    wire near_best_x = coarse_dx==best_cx ||
                       {1'b0,coarse_dx}+7'd1=={1'b0,best_cx} ||
                       {1'b0,best_cx}+7'd1=={1'b0,coarse_dx};
    wire near_best_y = coarse_dy==best_cy || coarse_dy==best_cy+4'sd1 ||
                       coarse_dy==best_cy-4'sd1;
    reg [10:0] coarse_edges;
    wire [19:0] frame_cost, frame_energy;
    wire frame_valid;
    auto_calib_metric metric(clk,rst_n,sof,pix_valid,pix_x,pix_y,
                             pix_l_rgb,pix_r_rgb,frame_cost,frame_energy,frame_valid);
    reg [19:0] baseline_cost, winning_cost, minus_cost;
    reg winner_valid, minus_valid;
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
    reg [19:0] plus_cost;
    // Quantities come from the same fixed anchors every time; sum order is
    // exactly mean order. Missing or duplicated anchors reject a frame.
    wire good_score = frame_valid && geometry_ok;
    wire minus_wins = minus_valid && (!winner_valid || minus_cost < winning_cost) &&
                      (!plus_valid || minus_cost <= plus_cost);
    wire plus_wins = plus_valid && (!winner_valid || plus_cost < winning_cost) &&
                     !minus_wins;
    reg winning_correlated, minus_correlated, plus_correlated;
    wire [19:0] cost_limit = baseline_cost - (baseline_cost >> 5);
    // Require matching signs and shape, independently of overall DC level.
    wire correlated = frame_cost < (frame_energy >> 1);
    assign commit = state == PENDING && geometry_ok && !cancel &&
                    frame_valid && frame_cost < cost_limit && correlated;
    wire signed [12:0] chosen_x = minus_wins ? win_x-step_x :
                                  plus_wins ? win_x+step_x : win_x;
    wire signed [10:0] chosen_y = minus_wins ? win_y-step_y :
                                  plus_wins ? win_y+step_y : win_y;
    wire signed [15:0] chosen_t = minus_wins ? win_t-step_t :
                                  plus_wins ? win_t+step_t : win_t;
    // Keep physical representability before handing a candidate to geometry.
    function signed [12:0] limit_x;
        input signed [12:0] x;
        begin limit_x = x < 0 ? 13'sd0 : x > 1280 ? 13'sd1280 : x; end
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
            state<=IDLE; status<=0; dx_q4<=0; dy_q4<=0; tilt_q16<=0;
            coarse_dx<=0; coarse_dy<=0; best_cx<=0; best_cy<=0;
            sx<=0; sy<=0; rd_valid<=0; coarse_sum<=0; best_sum<=0; coarse_edges<=0;
            remote_sum<=0;compare_alias<=0;
            baseline_cost<=0; winning_cost<=0; minus_cost<=0; plus_cost<=0;
            winner_valid<=0; minus_valid<=0; plus_valid<=0;
            winning_correlated<=0; minus_correlated<=0; plus_correlated<=0;
            win_x<=0; win_y<=0; win_t<=0; level<=0; axis<=0;
        end else if(cancel && busy) begin
            state<=IDLE; status<=3; rd_valid<=0;
        end else begin
            rd_valid <= state == SEARCH;
            if(rd_valid && textured) begin
                coarse_sum<=coarse_sum+coarse_err;
                coarse_edges<=coarse_edges+1'b1;
            end
            case(state)
            IDLE: if(start) begin state<=ARM; status<=1; end
            ARM: if(sof) state<=CAPTURE;
            CAPTURE: if(sof) begin
                if(full_l && full_r) begin
                    coarse_dx<=0; coarse_dy<=-4'sd3; sx<=2; sy<=4;
                    coarse_sum<=0; coarse_edges<=0; best_sum<={19{1'b1}};
                    compare_alias<=0;remote_sum<={19{1'b1}};
                    state<=SEARCH;
                end else begin state<=IDLE; status<=3; end
            end
            SEARCH: begin
                if(sx==21) begin
                    sx<=2;
                    if(sy==55) state<=DRAIN;
                    else sy<=sy+1'b1;
                end else sx<=sx+1'b1;
            end
            DRAIN: state<=NEXT;
            NEXT: begin
                if(!compare_alias && coarse_sum < best_sum) begin
                    best_cx<=coarse_dx; best_cy<=coarse_dy; best_sum<=coarse_sum;
                end
                if(compare_alias && !(near_best_x && near_best_y) &&
                   coarse_sum < remote_sum) remote_sum<=coarse_sum;
                if(coarse_edges<64) begin state<=IDLE; status<=3; end
                else if(coarse_dx==40 && coarse_dy==3 && compare_alias) state<=LOAD;
                else begin
                    sx<=2; sy<=4; coarse_sum<=0; coarse_edges<=0;
                    if(coarse_dx==40 && coarse_dy==3) begin
                        compare_alias<=1;coarse_dx<=0;coarse_dy<=-4'sd3;
                    end else if(coarse_dx==40) begin coarse_dx<=0; coarse_dy<=coarse_dy+1'b1; end
                    else coarse_dx<=coarse_dx+1'b1;
                    state<=SEARCH;
                end
            end
            // Raw capture can temporarily request identity geometry. Measure
            // the pre-existing live warp over a separate complete frame.
            LOAD: if(sof) begin
                // Reject periodic aliases and flat cost surfaces. Adjacent
                // grid cells may tie when the true shift lies between them.
                if(best_sum < remote_sum-(remote_sum>>5)) state<=BASE_FRAME;
                else begin status<=3;state<=IDLE;end
            end
            BASE_FRAME: if(sof) begin
                if(!frame_valid) begin status<=3;state<=IDLE;end
                else begin
                baseline_cost<=frame_cost;
                dx_q4 <= $signed({2'b00,best_cx,5'b0});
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
                if(winner_valid && winning_correlated && winning_cost < cost_limit &&
                   good_score && correlated && frame_cost < cost_limit) state<=PENDING;
                else begin status<=3; state<=IDLE; end
            end
            PENDING: if(sof) begin
                status<=commit ? 2'd2 : 2'd3; state<=IDLE;
            end
            default: begin state<=IDLE; status<=3; end
            endcase
        end
    end
endmodule

// Average each 8x8 raw pixel tile before decimation. This reduces aliasing
// at half-cell disparities. Only the central 512 columns are needed to test
// every displacement. Two synchronous 2048x8 pages per eye hold 64x60
// signed horizontal gradients; the 64-word partial-sum memory is separate.
module auto_calib_thumb (
    input wire clk, rst_n, sof, capture, valid,
    input wire [9:0] x, y,
    input wire [15:0] rgb,
    input wire [11:0] read_addr,
    output wire [7:0] read_gradient,
    output wire complete
);
    wire [7:0] red={rgb[15:11],rgb[15:13]};
    wire [7:0] green={rgb[10:5],rgb[10:9]};
    wire [7:0] blue={rgb[4:0],rgb[4:2]};
    wire [9:0] lum_sum={2'b0,red}+{1'b0,green,1'b0}+{2'b0,blue};
    // The DDR line reader finishes an outstanding old-page request across
    // SOF. Discard that tail before collecting the new page's first row.
    reg started;
    wire first = x==64 && y==0;
    wire active = capture && valid && (started || first) &&
                  x>=64 && x<576 && y<480;
    wire [5:0] col = x[8:3]-6'd8;
    reg [10:0] horiz;
    reg [13:0] partial[0:63];
    reg [13:0] old_sum;
    reg [7:0] last_avg;
    wire [10:0] row_sum = horiz + {3'b0,lum_sum[9:2]};
    wire [13:0] tile_sum = (y[2:0]==0 ? 14'd0 : old_sum) + {3'b0,row_sum};
    wire signed [8:0] dx = $signed({1'b0,tile_sum[13:6]}) -
                           $signed({1'b0,last_avg});
    wire [7:0] stored_dx = dx > 9'sd127 ? 8'h7f :
                           dx < -9'sd128 ? 8'h80 : dx[7:0];
    wire tile_end = active && x[2:0]==7 && y[2:0]==7;
    wire [11:0] tile_addr = {y[8:3],col};
    always @(posedge clk) begin
        if(active) begin
            if(x[2:0]==0) horiz <= {3'b0,lum_sum[9:2]};
            else horiz <= row_sum;
            if(x[2:0]==6) old_sum<=partial[col];
            if(x[2:0]==7) partial[col]<=tile_sum;
            if(tile_end) last_avg<=tile_sum[13:6];
        end
    end
    wire [7:0] page_value[0:1];
    reg page_sel;
    always @(posedge clk) page_sel<=read_addr[11];
    genvar p;
    generate for(p=0;p<2;p=p+1) begin: thumb_page
        (* syn_ramstyle="block_ram" *) reg [7:0] ram[0:2047];
        reg [7:0] q;
        always @(posedge clk) begin
            if(tile_end && tile_addr[11]==p)
                ram[tile_addr[10:0]] <= col==0 ? 8'd0 : stored_dx;
            q<=ram[read_addr[10:0]];
        end
        assign page_value[p]=q;
    end endgenerate
    assign read_gradient=page_sel ? page_value[1] : page_value[0];
    reg [9:0] next_x,next_y;
    reg damaged;
    assign complete=next_y==480 && !damaged;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin next_x<=64; next_y<=0; damaged<=0; started<=0; end
        else if(sof) begin next_x<=64; next_y<=0; damaged<=0; started<=0; end
        else if(active) begin
            started<=1;
            if(x!=next_x || y!=next_y) damaged<=1;
            if(x==575) begin next_x<=64; next_y<=next_y+1'b1; end
            else next_x<=next_x+1'b1;
        end
    end
endmodule

// Fixed central anchors are common to every supported translation. The
// signed horizontal luminance derivative rejects a DC exposure difference.
// A two-stage score pipeline keeps the RGB adders off the accumulator path.
module auto_calib_metric (
    input wire clk,rst_n,sof,valid,
    input wire [10:0] x,
    input wire [9:0] y,
    input wire [23:0] rgb_l,rgb_r,
    output reg [19:0] cost,energy,
    output wire sufficient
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
    reg [7:0] prev_l,prev_r;
    reg prev_valid;
    reg [10:0] prev_x;
    reg [9:0] prev_y;
    wire [7:0] now_l=luma(rgb_l),now_r=luma(rgb_r);
    reg signed [8:0] gl,gr;
    reg a_valid,b_valid;
    wire signed [9:0] delta=$signed({gl[8],gl})-$signed({gr[8],gr});
    wire [8:0] mag_l=magnitude(gl),mag_r=magnitude(gr);
    reg [9:0] residual,texture;
    reg edge_l,edge_r;
    reg [11:0] count,edges_l,edges_r;
    // Check anchor order as well as count: replayed points cannot mask gaps.
    reg bad_order;
    reg [10:0] expect_x;
    reg [9:0] expect_y;
    wire anchor=valid && prev_valid && x==prev_x+1'b1 && y==prev_y &&
                x>=384 && x<640 && y>=48 && y<432 && x[2:0]==1 && y[2:0]==0;
    assign sufficient = !bad_order && count==1536 && edges_l>=80 && edges_r>=80;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            prev_l<=0;prev_r<=0;prev_valid<=0;prev_x<=0;prev_y<=0;
            gl<=0;gr<=0;a_valid<=0;b_valid<=0;residual<=0;texture<=0;
            edge_l<=0;edge_r<=0;count<=0;edges_l<=0;edges_r<=0;
            cost<=0;energy<=0;bad_order<=0;expect_x<=385;expect_y<=48;
        end else if(sof) begin
            prev_valid<=0;a_valid<=0;b_valid<=0;count<=0;edges_l<=0;edges_r<=0;
            cost<=0;energy<=0;bad_order<=0;expect_x<=385;expect_y<=48;
        end else begin
            prev_valid<=valid;
            if(valid) begin
                prev_l<=now_l;prev_r<=now_r;prev_x<=x;prev_y<=y;
            end
            a_valid<=anchor;
            if(anchor) begin
                if(x!=expect_x || y!=expect_y) bad_order<=1;
                if(x==633) begin expect_x<=385;expect_y<=expect_y+8;end
                else expect_x<=expect_x+8;
                gl<=$signed({1'b0,now_l})-$signed({1'b0,prev_l});
                gr<=$signed({1'b0,now_r})-$signed({1'b0,prev_r});
            end
            b_valid<=a_valid;
            residual<=delta[9] ? (~delta+1'b1) : delta;
            texture<={1'b0,mag_l}+{1'b0,mag_r};
            edge_l<=mag_l>=2;edge_r<=mag_r>=2;
            if(b_valid) begin
                count<=count+1'b1;cost<=cost+residual;energy<=energy+texture;
                if(edge_l) edges_l<=edges_l+1'b1;
                if(edge_r) edges_r<=edges_r+1'b1;
            end
        end
    end
endmodule
