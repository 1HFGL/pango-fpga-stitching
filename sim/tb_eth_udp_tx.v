`timescale 1ns/1ps
module tb_eth_udp_tx;
    reg vc=0,rst=0,en=1,vs=0,hs=0,de=0;
    reg [23:0] rgb=0;
    integer half_period=10;
    always #(half_period) vc=~vc;
    reg mac=0;
    wire phase90;
    always #4 mac=~mac;
    assign #2 phase90=mac;
    wire phy,txc,ctl,link;
    wire [3:0] txd;
    eth_udp_tx #(.RESET_TICKS(8)) dut(mac,phase90,vc,rst,en,vs,hs,de,rgb,phy,txc,ctl,txd,link);
    wire default_phy,default_txc,default_ctl,default_link;
    wire [3:0] default_data;
`ifdef FAST_SIM
    localparam integer DEF_RESET_TICKS=15000;
`else
    localparam integer DEF_RESET_TICKS=1500000;
`endif
    eth_udp_tx #(.RESET_TICKS(DEF_RESET_TICKS)) defaults(mac,phase90,vc,rst,1'b0,1'b0,1'b0,1'b0,24'd0,
        default_phy,default_txc,default_ctl,default_data,default_link);
    wire phy_sample_clock;
    assign #2 phy_sample_clock=txc;
    integer reset_clocks=0,phase_edges=0,fall_edges=0;
    realtime last_rise,last_fall,start_reset;
    always @(posedge mac) last_rise=$realtime;
    always @(negedge mac) last_fall=$realtime;
    always @(posedge txc) if(phy) begin
        #0; // Read the MAC timestamp after both same-edge active events settle.
        if($realtime!=last_rise) begin $display("tb_eth_udp_tx FAIL TXC rising phase"); $finish; end
        phase_edges=phase_edges+1;
    end
    always @(negedge txc) if(phy) begin
        #0;
        if($realtime!=last_fall) begin $display("tb_eth_udp_tx FAIL TXC falling phase"); $finish; end
        fall_edges=fall_edges+1;
    end
    initial begin
        @(posedge defaults.trst); start_reset=$realtime;
        @(posedge default_phy);
        if($realtime-start_reset!=(DEF_RESET_TICKS*8.0)) begin $display("tb_eth_udp_tx FAIL PHY reset duration"); $finish; end
        reset_clocks=DEF_RESET_TICKS;
    end
    reg [7:0] bytes [0:1099];
    reg [3:0] low;
    reg enabled;
    integer used=0,packets=0,first_packets=0,gap=1000,fd,i,frag,id;
    integer produced=0,observed=0,overflow_seen=0,phase=0;
    reg [31:0] crc;
    reg [15:0] expected;
    task check_packet;
        integer j,k;
        begin
            if(used!=1086 || bytes[7]!==8'hd5 || {bytes[20],bytes[21]}!==16'h0800 ||
               {bytes[24],bytes[25]}!==16'd1060 || bytes[31]!==17 ||
               {bytes[44],bytes[45]}!==16'd6102 || {bytes[46],bytes[47]}!==16'd1040 ||
               {bytes[50],bytes[51]}!==16'haa55 || {bytes[56],bytes[57]}!==16'd512) begin
                $display("tb_eth_udp_tx FAIL packet header/length bytes=%0d",used); $finish;
            end
            id={bytes[52],bytes[53]}; frag=bytes[54][7];
            if((id!=1 && id!=3 && id!=5) || bytes[54][6:0]!=0 || bytes[55]!=0 || frag!=packets%2) begin
                $display("tb_eth_udp_tx FAIL frame/half id=%d half=%d packets=%d",id,frag,packets); $finish;
            end
            for(j=0;j<7;j=j+1) if(bytes[j]!==8'h55) begin $display("tb_eth_udp_tx FAIL preamble"); $finish; end
            for(j=0;j<512;j=j+1) begin
                expected=j+512*frag;
                if({bytes[58+2*j],bytes[59+2*j]}!==expected) begin
                    $display("tb_eth_udp_tx FAIL RGB565 x=%d exp=%h got=%h",j,expected,{bytes[58+2*j],bytes[59+2*j]}); $finish;
                end
            end
            crc=32'hffffffff;
            for(j=8;j<used-4;j=j+1) for(k=0;k<8;k=k+1)
                if(crc[0]^bytes[j][k]) crc=(crc>>1)^32'hedb88320; else crc=crc>>1;
            if({bytes[used-1],bytes[used-2],bytes[used-3],bytes[used-4]}!==~crc) begin
                $display("tb_eth_udp_tx FAIL FCS"); $finish;
            end
            if(id==1) begin
                for(j=0;j<used;j=j+1) $fwrite(fd,"%02x",bytes[j]);
                $fwrite(fd,"\n"); first_packets=first_packets+1;
            end
            packets=packets+1;
        end
    endtask
    always @(posedge phy_sample_clock) begin low=txd; enabled=ctl; end
    always @(negedge phy_sample_clock) begin
        if(rst && enabled) begin
            if(ctl!==1 || (used==0 && gap<12) || used>=1100) begin $display("tb_eth_udp_tx FAIL RGMII control/IFG"); $finish; end
            bytes[used]={txd,low}; used=used+1; gap=0;
        end else begin
            gap=gap+1;
            if(used!=0) begin check_packet; used=0; end
        end
    end
    task tick; begin @(negedge vc); #0.1; end endtask
    task frame_start;
        integer row;
        begin
            vs=1; repeat(4) tick; vs=0;
            for(row=0;row<48;row=row+1) begin de=1; tick; de=0; hs=1; tick; hs=0; tick; end
        end
    endtask
    task send_line;
        integer j; reg [15:0] p;
        begin
            for(j=0;j<1024;j=j+1) begin
                p=j; rgb={p[15:11],3'b0,p[10:5],2'b0,p[4:0],3'b0};
                de=1; produced=produced+1; tick;
            end
            de=0; hs=1; tick; hs=0; tick;
        end
    endtask
    always @(posedge vc) if(de && dut.y>=48) observed=observed+1;
    always @(posedge vc) if(phase==3 && dut.active && !dut.free_slot) overflow_seen=1;
    initial begin
        fd=$fopen("wire.hex","w"); repeat(5) tick; rst=1; wait(link); tick;
        phase=1; frame_start; send_line; repeat(1600) tick;
        if(first_packets!=2) begin $display("tb_eth_udp_tx FAIL no complete row"); $finish; end
        phase=2; frame_start; send_line; repeat(1000) tick;
        if(packets!=2) begin $display("tb_eth_udp_tx FAIL frame decimation"); $finish; end
        half_period=1; phase=3; frame_start; send_line; send_line; send_line; half_period=10;
        repeat(2000) tick;
        if(!overflow_seen || packets!=4) begin $display("tb_eth_udp_tx FAIL overflow containment packets=%d",packets); $finish; end
        phase=4; frame_start; send_line; phase=5; frame_start; send_line; repeat(1400) tick;
        if(packets!=6 || produced!=observed) begin $display("tb_eth_udp_tx FAIL recovery/input cadence"); $finish; end
        $fclose(fd);
        wait(reset_clocks!=0);
        if(phase_edges<5000 || fall_edges<5000) begin $display("tb_eth_udp_tx FAIL TXC edge coverage"); $finish; end
        $display("tb_eth_udp_tx PASS packets=%0d payload=1032 FCS_ok=%0d input_pixels=%0d overflow_recovered=1 reset_ticks=1500000 reset_ms=12 fpga_txc_delay_ns=0 phy_sample_delay_ns=2",packets,packets,observed);
        $finish;
    end
    initial begin #15000000; $display("tb_eth_udp_tx FAIL timeout"); $finish; end
endmodule
