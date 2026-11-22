`timescale 1ns/1ps
// Dedicated board-side I2C controller for the MS7210. Its physical bus
// is separate from the two camera buses. The MES50HP example writes the
// 16-bit MS7210 sub-address low byte first (OV5640 uses high byte first).
module mes50hp_ms7210_init #(parameter CLK_FREQ=50000000)(
    input wire clk,rst_n,output wire scl,inout wire sda,output reg configured
);
    reg [5:0] index;
    reg [23:0] entry;
    always @* case(index)
        6'd0: entry=24'h128104;
        6'd1: entry=24'h001604;
        6'd2: entry=24'h000901;
        6'd3: entry=24'h000709;
        6'd4: entry=24'h0008F0;
        6'd5: entry=24'h000AF0;
        6'd6: entry=24'h000611;
        6'd7: entry=24'h053184;
        6'd8: entry=24'h090020;
        6'd9: entry=24'h090147;
        6'd10: entry=24'h090409;
        6'd11: entry=24'h092307;
        6'd12: entry=24'h092444;
        6'd13: entry=24'h092544;
        6'd14: entry=24'h090F80;
        6'd15: entry=24'h091F07;
        6'd16: entry=24'h09201E;
        6'd17: entry=24'h001820;
        6'd18: entry=24'h05c0FE;
        6'd19: entry=24'h000B00;
        6'd20: entry=24'h050706;
        6'd21: entry=24'h090604;
        6'd22: entry=24'h09205E;
        6'd23: entry=24'h0926DD;
        6'd24: entry=24'h09270D;
        6'd25: entry=24'h092888;
        6'd26: entry=24'h092908;
        6'd27: entry=24'h091001;
        6'd28: entry=24'h000B11;
        6'd29: entry=24'h050E00;
        6'd30: entry=24'h050A82;
        6'd31: entry=24'h050902;
        6'd32: entry=24'h050B0D;
        6'd33: entry=24'h050D06;
        6'd34: entry=24'h050D11;
        6'd35: entry=24'h050D58;
        6'd36: entry=24'h050D00;
        6'd37: entry=24'h050D00;
        6'd38: entry=24'h050D00;
        6'd39: entry=24'h050D00;
        6'd40: entry=24'h050D00;
        6'd41: entry=24'h050D00;
        6'd42: entry=24'h050D00;
        6'd43: entry=24'h050D00;
        6'd44: entry=24'h050D00;
        6'd45: entry=24'h050D00;
        6'd46: entry=24'h050D00;
        6'd47: entry=24'h050E40;
        6'd48: entry=24'h050700;
        default: entry=0;
    endcase
    localparam START_DELAY=CLK_FREQ/10, SETTLE_DELAY=CLK_FREQ/3;
    reg start,waiting;
    reg [31:0] delay_count;
    wire done,acknowledged;
    stitch_sccb_writer #(CLK_FREQ) transfer(clk,rst_n,start,
        {8'hb2,entry[15:8],entry[23:16],entry[7:0]},scl,sda,done,acknowledged);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin index<=0; configured<=0; start<=0; waiting<=0; delay_count<=START_DELAY; end
        else begin
            start<=0;
            if(delay_count!=0) delay_count<=delay_count-1'b1;
            else if(!waiting && !configured) begin start<=1; waiting<=1; end
            else if(done) begin
                waiting<=0;
                if(acknowledged) begin
                    if(index==18) delay_count<=SETTLE_DELAY;
                    if(index==48) configured<=1; else index<=index+1'b1;
                end
            end
        end
    end
endmodule
