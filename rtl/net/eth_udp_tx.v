// eth_udp_tx | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module eth_udp_tx #(
    parameter integer HALF_W=512, TOP=48, HEIGHT=480, FRAME_DIV=2, RESET_TICKS=1_500_000,
    parameter [47:0] SRC_MAC=48'h020000000050,DST_MAC=48'hffffffffffff,
    parameter [31:0] SRC_IP=32'hc0a80132,DST_IP=32'hffffffff,
    parameter integer TXC_SHIFT_90=0
) (
    input  wire        clk_eth_tx,clk_eth_tx90,
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        en_eth_tx,

    input  wire        osd_vsync,
    input  wire        osd_hsync,
    input  wire        osd_de,
    input  wire [23:0] osd_rgb,

    output wire        eth_rst_n,
    output wire        eth_txc,
    output wire        eth_tx_ctl,
    output wire [3:0]  eth_txd,
    output wire        eth_link_up
);

    localparam UDP_LEN=16+HALF_W*2, IP_LEN=UDP_LEN+20;
    localparam DATA_START=58, PAYLOAD_END=DATA_START+HALF_W*2;
    localparam FCS_START=PAYLOAD_END<68 ? 68 : PAYLOAD_END;
    wire txclk=clk_eth_tx;
    wire trst;
    stitch_reset tx_reset(txclk,rst_vout_n,trst);
    reg [20:0] phy_delay;
    always @(posedge txclk or negedge trst)
        if (!trst) phy_delay<=0; else if (phy_delay<RESET_TICKS) phy_delay<=phy_delay+1'b1;
    assign eth_rst_n=phy_delay>=RESET_TICKS;
    reg [1:0] phy_ready;
    always @(posedge clk_vout or negedge rst_vout_n)
        if (!rst_vout_n) phy_ready<=0; else phy_ready<={phy_ready[0],eth_rst_n};
    // The frozen TX-only interface exposes local transmitter readiness.
    assign eth_link_up=phy_ready[1];
    reg [15:0] pixels [0:2*HALF_W-1];
    reg [31:0] meta0,meta1;
    reg [1:0] published,consumed,ack1,ack2,pub1,pub2;
    reg wr_slot,rd_slot;
    reg [15:0] frame_id;
    reg [11:0] x,y;
    reg vs_d,de_d,capturing;
    reg [7:0] decimation;
    wire active=capturing && en_eth_tx && osd_de && y>=TOP && y<TOP+HEIGHT && x<2*HALF_W;
    wire free_slot=published[wr_slot]==ack2[wr_slot];
    wire [10:0] fragment_x=x>=HALF_W ? x-HALF_W : x;
    wire [14:0] payload_row=y-TOP;
    always @(posedge clk_vout) if (active && free_slot)
        pixels[wr_slot*HALF_W+fragment_x]<={osd_rgb[23:19],osd_rgb[15:10],osd_rgb[7:3]};
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if (!rst_vout_n) begin
            {published,ack1,ack2,wr_slot,frame_id,x,y,vs_d,de_d,capturing,decimation}<=0;
        end else begin
            ack1<=consumed; ack2<=ack1; vs_d<=osd_vsync; de_d<=osd_de;
            if (osd_vsync && !vs_d) begin
                frame_id<=frame_id+1'b1; x<=0; y<=0;
                capturing<=en_eth_tx && eth_link_up && decimation==0;
                decimation<=decimation==FRAME_DIV-1 ? 0 : decimation+1'b1;
            end else begin
                if (osd_de) x<=x+1'b1;
                else if (de_d) begin x<=0; y<=y+1'b1; end
                if (!en_eth_tx || (active && !free_slot)) capturing<=0;
                if (active && free_slot && fragment_x==HALF_W-1) begin
                    if (wr_slot) meta1<={frame_id,x>=HALF_W,payload_row};
                    else meta0<={frame_id,x>=HALF_W,payload_row};
                    published[wr_slot]<=!published[wr_slot]; wr_slot<=!wr_slot;
                end
            end
        end
    end
    function [31:0] crc_byte;
        input [31:0] current; input [7:0] octet;
        integer b; reg [31:0] c;
        begin
            c=current^octet;
            for(b=0;b<8;b=b+1) c=(c>>1)^(c[0] ? 32'hedb88320 : 32'd0);
            crc_byte=c;
        end
    endfunction
    function [15:0] header_sum;
        input [15:0] ident;
        reg [31:0] sum;
        begin
            sum=32'h4500+IP_LEN+ident+16'h4000+16'h4011+
                SRC_IP[31:16]+SRC_IP[15:0]+DST_IP[31:16]+DST_IP[15:0];
            sum=sum[15:0]+(sum>>16); sum=sum[15:0]+(sum>>16);
            header_sum=~sum[15:0];
        end
    endfunction
    reg [31:0] tag,crc;
    reg [15:0] ip_check,read_pixel;
    reg sending;
    reg [11:0] ptr;
    reg [3:0] gap;
    wire [31:0] fcs=~crc;
    wire [11:0] ahead=ptr+1'b1;
    wire [11:0] ra=ahead>=DATA_START && ahead<PAYLOAD_END ? (ahead-DATA_START)>>1 : 0;
    always @(posedge txclk) read_pixel<=pixels[rd_slot*HALF_W+ra];
    reg [7:0] octet;
    always @* begin
        if (ptr<7) octet=8'h55;
        else if (ptr==7) octet=8'hd5;
        else if (ptr<14) octet=DST_MAC[(13-ptr)*8+:8];
        else if (ptr<20) octet=SRC_MAC[(19-ptr)*8+:8];
        else if (ptr>=34 && ptr<38) octet=SRC_IP[(37-ptr)*8+:8];
        else if (ptr>=38 && ptr<42) octet=DST_IP[(41-ptr)*8+:8];
        else if (ptr>=DATA_START && ptr<PAYLOAD_END) octet=ptr[0] ? read_pixel[7:0] : read_pixel[15:8];
        else if (ptr>=FCS_START) octet=fcs[(ptr-FCS_START)*8+:8];
        else case(ptr)
            20: octet=8'h08; 22: octet=8'h45;
            24: octet=IP_LEN>>8; 25: octet=IP_LEN;
            26: octet=tag[31:24]; 27: octet=tag[23:16];
            28,30: octet=8'h40; 31: octet=17;
            32: octet=ip_check[15:8]; 33: octet=ip_check[7:0];
            42,44: octet=6102>>8; 43,45: octet=8'hd6;
            46: octet=UDP_LEN>>8; 47: octet=UDP_LEN;
            50: octet=8'haa; 51: octet=8'h55;
            52: octet=tag[31:24]; 53: octet=tag[23:16];
            54: octet=tag[15:8]; 55: octet=tag[7:0];
            56: octet=HALF_W>>8; 57: octet=HALF_W;
            default: octet=0;
        endcase
    end
    always @(posedge txclk or negedge trst) begin
        if (!trst) begin
            {pub1,pub2,consumed,rd_slot,tag,ip_check,sending,ptr,gap}<=0; crc<=32'hffffffff;
        end else begin
            pub1<=published; pub2<=pub1;
            if (sending) begin
                if (ptr==0) ip_check<=header_sum(tag[31:16]);
                if (ptr>=8 && ptr<FCS_START) crc<=crc_byte(crc,octet);
                if (ptr==FCS_START+3) begin
                    sending<=0; gap<=12; consumed[rd_slot]<=pub2[rd_slot]; rd_slot<=!rd_slot;
                end else ptr<=ptr+1'b1;
            end else if (gap!=0) gap<=gap-1'b1;
            else if (pub2[rd_slot]!=consumed[rd_slot]) begin
                tag<=rd_slot ? meta1 : meta0;
                sending<=1; ptr<=0; crc<=32'hffffffff;
            end
        end
    end
    reg [7:0] tx_data;
    reg tx_valid;
    always @(posedge txclk or negedge trst) begin
        if (!trst) begin tx_data<=0; tx_valid<=0; end
        else begin tx_data<=sending ? octet : 8'd0; tx_valid<=sending; end
    end
    genvar b;
    generate for(b=0;b<4;b=b+1) begin : output_lane
        stitch_oddr data_pin(txclk,!trst,tx_data[b],tx_data[b+4],eth_txd[b]);
    end endgenerate
    stitch_oddr control_pin(txclk,!trst,tx_valid,tx_valid,eth_tx_ctl);
    // MES50HP U134 samples TXDLY high at reset (R78). TXC and all five
    // DDR outputs share the same global clock; the PHY delays its sampler.
    generate if (TXC_SHIFT_90 != 0) begin : external_delay
        wire clock_reset_n;
        stitch_reset forwarded_reset(clk_eth_tx90,rst_vout_n,clock_reset_n);
        stitch_oddr clock_pin(clk_eth_tx90,!clock_reset_n,1'b1,1'b0,eth_txc);
    end else begin : integrated_delay
        stitch_oddr clock_pin(txclk,!trst,1'b1,1'b0,eth_txc);
    end endgenerate
endmodule
