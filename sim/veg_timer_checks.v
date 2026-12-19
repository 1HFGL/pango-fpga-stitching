`timescale 1ns/1ps
// Keep the ratio of the board timer and the 1312 x 624 raster, divided by SCALE.
// A small valid raster leaves enough blanking to finish all 18 cells.
module veg_timer_checks #(parameter integer SCALE=384)(output reg done);
  task die;
    input [511:0] msg;
    begin
      $display("tb_veg_monitor FAIL veg_timer_checks: %0s", msg);
      $finish;
    end
  endtask
  localparam integer PERIOD=818688/SCALE, SECOND=49200000/SCALE;
  reg clk=0, rst=0, vs=0, fresh=0, de=0, req=0;
  reg [10:0] x=0; reg [9:0] y=0;
  initial begin
    done=0;
    while(!done) #1 clk=~clk;
  end
  wire [1:0] phase;
  wire [6:0] pn;
  wire [3:0] slot;
  wire [17:0] valid;
  wire paused;
  veg_monitor #(.PANO_W(96),.PANO_H(12),.SEC_CYC(SECOND)) d(
    .clk_vout(clk),.rst_vout_n(rst),.blend_vsync(vs),.blend_de(de),.blend_in_pano(de),
    .blend_valid_mask(de),.blend_pano_x(x),.blend_pano_y(y),.blend_rgb(24'h3c783c),
    .scan_vsync(vs),.geometry_changed(1'b0),.view_mode(2'b0),.auto_busy(1'b0),.disp_fresh_toggle(fresh),.base_confirm(req),
    .veg_phase(phase),.veg_period(pn),.veg_sample_idx(slot),.veg_cell_valid(valid),
    .veg_cell_state(),.veg_cell_cov(),.veg_paused(paused),.veg_red_cnt(),.veg_yel_cnt(),.veg_gry_cnt(),
    .opt_veg_ovr_en(1'b0),.opt_veg_exg_thr(8'd36),.opt_veg_y_min(8'd28),.opt_veg_y_max(8'd235));
  integer f,old_p,old_slot,prev_s,prev_p,j,k;
  reg [1:0] prev_phase;
  integer run_cycles=0, last_tick=0, ticks=0;
  // In the compressed raster the commit tail is a measurable fraction of a
  // frame. Check every deadline in clock cycles, independently of readout.
  always @(posedge clk) if (phase==2) begin
    run_cycles=run_cycles+1;
    if (d.sec_ticks==SECOND-1) begin
      if (run_cycles-last_tick!=SECOND) die("timer reset on frame consumption");
      last_tick=run_cycles;
      ticks=ticks+1;
    end
  end
  initial begin
    if (818688%SCALE || 49200000%SCALE || PERIOD<1856) die("invalid clock scale");
    repeat(10) @(negedge clk);
    rst=1; req=1; @(negedge clk); req=0;
    prev_phase=0; prev_s=0; prev_p=0; old_slot=0; old_p=0;
    for(f=0;f<1910 && !done;f=f+1) begin
      vs=1; repeat(4) @(negedge clk); fresh=~fresh; repeat(696) @(negedge clk);
      if(d.fsm_state!==0) die("monitor overrun");
      vs=0; repeat(4) @(negedge clk);
      if(paused || !d.cur_frame_fresh) die("unexpected pause or stale");
      if (phase==2 && prev_phase==1) begin
        prev_p=f;
        prev_s=f;
      end else if (phase==2 && slot!=old_slot &&
                   (f-prev_s<60 || f-prev_s>61)) die("sample interval drift");
      prev_phase=phase;
      if(slot!=old_slot) begin
        if(pn>=1) $display("SAMPLE P=%0d slot=%0d f=%0d delta_frames=%0d",pn,slot,f,f-prev_s);
        prev_s=f; old_slot=slot;
      end
      if(pn!=old_p) begin
        if(valid!==18'h3ffff) die("unexpected missing cells");
        // T0 starts the counter at the end of sorting. The first P1
        // sample deadline is checked earlier in blanking (ST_DIV_DONE).
        if (ticks!=pn*10) die("ten-second period tick count");
        if (pn==1 && (f-prev_p<601 || f-prev_p>602)) die("first ten-second period drift");
        if (pn>1 && (f-prev_p<600 || f-prev_p>601)) die("steady ten-second period drift");
        $display("PERIOD P=%0d ticks=%0d f=%0d delta_frames=%0d period_seconds=%f",pn,ticks,f,f-prev_p,(f-prev_p)*818688.0/49200000.0);
        prev_p=f;old_p=pn;
      end
      de=1;
      for(j=0;j<12;j=j+1) for(k=0;k<96;k=k+1) begin x=k; y=j; @(negedge clk); end
      de=0; repeat(PERIOD-704-1152) @(negedge clk);
      if(pn==2) begin $display("VEG_TIMER PASS"); done=1; end
    end
    if(!done) die("timeout");
  end
endmodule
