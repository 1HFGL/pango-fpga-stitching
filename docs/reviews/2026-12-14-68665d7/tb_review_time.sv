`timescale 1ns/1ps
// Keep the ratio of the board timer and the 1312 x 624 raster, divided by 128.
// A small valid raster leaves enough blanking to finish all 18 cells.
module tb_review_time;
  localparam integer PERIOD=6396, SECOND=390625;
  reg clk=0, rst=0, vs=0, fresh=0, de=0, req=0;
  reg [10:0] x=0; reg [9:0] y=0;
  always #5 clk=~clk;
  wire [1:0] phase;
  wire [6:0] pn;
  wire [3:0] slot;
  wire [17:0] valid;
  wire paused;
  veg_monitor #(.PANO_W(96),.PANO_H(12),.SEC_CYC(SECOND)) d(
    .clk_vout(clk),.rst_vout_n(rst),.blend_vsync(vs),.blend_de(de),.blend_in_pano(de),
    .blend_valid_mask(de),.blend_pano_x(x),.blend_pano_y(y),.blend_rgb(24'h3c783c),
    .view_mode(2'b0),.auto_busy(1'b0),.disp_fresh_toggle(fresh),.base_confirm(req),
    .veg_phase(phase),.veg_period(pn),.veg_sample_idx(slot),.veg_cell_valid(valid),
    .veg_cell_state(),.veg_cell_cov(),.veg_paused(paused),.veg_red_cnt(),.veg_yel_cnt(),.veg_gry_cnt());
  integer f,old_p,old_slot,prev_s,prev_p,j,k;
  initial begin
    repeat(10) @(negedge clk);
    rst=1; req=1; @(negedge clk); req=0;
    prev_s=0; prev_p=0; old_slot=0; old_p=0;
    for(f=0;f<1910;f=f+1) begin
      vs=1; repeat(4) @(negedge clk); fresh=~fresh; repeat(696) @(negedge clk);
      if(d.fsm_state!==0) $fatal(1,"monitor overrun");
      vs=0; repeat(4) @(negedge clk);
      if(paused || !d.cur_frame_fresh) $fatal(1,"unexpected pause or stale");
      if(slot!=old_slot) begin
        if(pn>=1) $display("SAMPLE P=%0d slot=%0d f=%0d delta_frames=%0d",pn,slot,f,f-prev_s);
        prev_s=f; old_slot=slot;
      end
      if(pn!=old_p) begin
        if(valid!==18'h3ffff) $fatal(1,"unexpected missing cells");
        if(pn>=2) $display("STEADY f=%0d delta_frames=%0d period_seconds=%f",f,f-prev_p,(f-prev_p)*818688.0/49200000.0);
        prev_p=f;old_p=pn;
      end
      if(pn==2) begin $display("TIME_COMPLETE"); $finish; end
      de=1;
      for(j=0;j<12;j=j+1) for(k=0;k<96;k=k+1) begin x=k; y=j; @(negedge clk); end
      de=0; repeat(PERIOD-704-1152) @(negedge clk);
    end
    $fatal(1,"timeout");
  end
endmodule
