////////////////////////////////////////////////////////////////
// Copyright (c) 2019 PANGO MICROSYSTEMS, INC
// ALL RIGHTS REVERVED.
////////////////////////////////////////////////////////////////
//Description:
//Author:  wxxiao
//History: v1.0
////////////////////////////////////////////////////////////////
`timescale 1ns/1ps
module ipsxb_rst_sync_v1_1 #
    (
    parameter DATA_WIDTH = 1'd1, //
    parameter DFT_VALUE  = {DATA_WIDTH{1'b0}},
    // The protected reset controller uses this default. The board slice
    // also aligns its reset; the three other callers use direct release.
    parameter integer HALF_CYCLE_RELEASE = 1
    )
    (
     input   wire                   clk,
     input   wire                   rst_n,
     input   wire  [DATA_WIDTH-1:0] sig_async,
     output  wire  [DATA_WIDTH-1:0] sig_synced
    );

reg     [DATA_WIDTH-1:0]  sig_async_r1;
reg     [DATA_WIDTH-1:0]  sig_async_r2;

wire sampled_rst_n;
generate
    if (HALF_CYCLE_RELEASE != 0) begin : align_release
        reg release_on_fall;
        always @(negedge clk or negedge rst_n) begin
            if (!rst_n) release_on_fall <= 1'b0;
            else release_on_fall <= 1'b1;
        end
        assign sampled_rst_n = release_on_fall;
    end else begin : direct_release
        assign sampled_rst_n = rst_n;
    end
endgenerate
always@(posedge clk or negedge sampled_rst_n)
begin
    if (!sampled_rst_n)
    begin
        sig_async_r1 <= DFT_VALUE;
        sig_async_r2 <= DFT_VALUE;
    end
    else
    begin
        sig_async_r1 <= sig_async;
        sig_async_r2 <= sig_async_r1;
    end
end

assign sig_synced = sig_async_r2;

endmodule
