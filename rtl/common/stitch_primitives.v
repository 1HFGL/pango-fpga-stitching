`timescale 1ns/1ps

module stitch_reset(input wire clk,release_n,output wire rst_n);
    reg [1:0] pipeline;
    always @(posedge clk or negedge release_n)
        if (!release_n) pipeline<=0; else pipeline<={pipeline[0],1'b1};
    assign rst_n=pipeline[1];
endmodule

module stitch_oddr(input wire clk,reset,rise,fall,output wire q);
`ifdef SIM
    reg lo,hi;
    always @(posedge clk or posedge reset)
        if (reset) begin lo<=0; hi<=0; end else begin lo<=rise; hi<=fall; end
    assign q=clk ? lo : hi;
`else
    GTP_OSERDES #(.OSERDES_MODE("ODDR")) io_ff(
        .RCLK(clk),.SERCLK(1'b0),.OCLK(1'b0),.RST(reset),
        .DI({6'd0,fall,rise}),.TI(4'd0),.DO(q),.TQ());
`endif
endmodule

`ifndef SIM
module stitch_pll #(parameter real REF_MHZ=50.0, parameter integer I=2, F=24, O0=12, O1=12, O2=12, PHASE1_CODE=16,
    parameter GATE0="FALSE", parameter integer PHASE0_CODE=16)(
    input wire refclk,reset,gate0,output wire c0,c1,c2,locked
);
    GTP_PLL_E3 #(.CLKIN_FREQ(REF_MHZ),.STATIC_RATIOI(I),.STATIC_RATIOM(1),
        .STATIC_RATIOF(F),.STATIC_RATIO0(O0),.STATIC_RATIO1(O1),.STATIC_RATIO2(O2),
        .STATIC_DUTY0(O0),.STATIC_DUTY1(O1),.STATIC_DUTY2(O2),
        .STATIC_PHASE0(PHASE0_CODE[2:0]),.STATIC_CPHASE0((PHASE0_CODE>>3)-2),
        .STATIC_PHASE1(PHASE1_CODE[2:0]),.STATIC_CPHASE1((PHASE1_CODE>>3)-2),
        .STATIC_PHASE2(3'd0),.STATIC_CPHASE2(0),.STATIC_PHASEF(3'd0),.STATIC_CPHASEF(0),
        .STATIC_RATIO3(16),.STATIC_DUTY3(16),.STATIC_PHASE3(3'd0),.STATIC_CPHASE3(0),
        .STATIC_RATIO4(4),.STATIC_DUTY4(4),.STATIC_PHASE4(3'd0),.STATIC_CPHASE4(0),
        .VCOCLK_DIV2(1'b0),.CLKOUT5_SEL(0),
        .DYNAMIC_RATIOI_EN("FALSE"),.DYNAMIC_RATIOM_EN("FALSE"),.DYNAMIC_RATIOF_EN("FALSE"),
        .DYNAMIC_RATIO0_EN("FALSE"),.DYNAMIC_RATIO1_EN("FALSE"),.DYNAMIC_RATIO2_EN("FALSE"),
        .DYNAMIC_RATIO3_EN("FALSE"),.DYNAMIC_RATIO4_EN("FALSE"),
        .DYNAMIC_DUTY0_EN("FALSE"),.DYNAMIC_DUTY1_EN("FALSE"),.DYNAMIC_DUTY2_EN("FALSE"),
        .DYNAMIC_DUTY3_EN("FALSE"),.DYNAMIC_DUTY4_EN("FALSE"),
        .CLK_CAS1_EN("FALSE"),.CLK_CAS2_EN("FALSE"),.CLK_CAS3_EN("FALSE"),.CLK_CAS4_EN("FALSE"),
        .CLKOUT0_EXT_SYN_EN("FALSE"),.CLKOUT3_SYN_EN("FALSE"),.CLKOUT4_SYN_EN("FALSE"),.CLKOUT5_SYN_EN("FALSE"),
        .CLKOUT0_SYN_EN(GATE0),.CLKOUT1_SYN_EN("FALSE"),.CLKOUT2_SYN_EN("FALSE"),
        .CLKIN_BYPASS_EN("FALSE"),.PFDEN_EN("FALSE"),.DYNAMIC_LOOP_EN("FALSE"),
        .INTERNAL_FB("ENABLE"),.EXTERNAL_FB("DISABLE"),.BANDWIDTH("OPTIMIZED"),.LOOP_MAPPING_EN("FALSE")) pll(
        .CLKIN1(refclk),.CLKIN2(1'b0),.CLKIN_SEL(1'b0),.CLKIN_SEL_EN(1'b0),
        .CLKFB(1'b0),.PFDEN(1'b1),.PLL_PWD(1'b0),.RST(reset),.RSTODIV(1'b0),
        .ICP_BASE(1'b0),.ICP_SEL(4'd0),.LPFRES_SEL(3'd0),.CRIPPLE_SEL(1'b0),
        .PHASE_SEL(3'd0),.PHASE_DIR(1'b0),.PHASE_STEP_N(1'b0),.LOAD_PHASE(1'b0),
        .RATIOI(10'd0),.RATIOM(7'd0),.RATIOF(10'd0),.RATIO0(10'd0),.RATIO1(10'd0),
        .RATIO2(10'd0),.RATIO3(10'd0),.RATIO4(10'd0),.DUTY0(10'd0),.DUTY1(10'd0),
        .DUTY2(10'd0),.DUTY3(10'd0),.DUTY4(10'd0),.CLKOUT0_SYN(gate0),
        .CLKOUT0_EXT_SYN(1'b1),.CLKOUT1_SYN(1'b1),.CLKOUT2_SYN(1'b1),
        .CLKOUT3_SYN(1'b1),.CLKOUT4_SYN(1'b1),.CLKOUT5_SYN(1'b1),
        .LOCK(locked),.CLKOUT0(c0),.CLKOUT1(c1),.CLKOUT2(c2),
        .CLKOUT0_EXT(),.CLKOUT3(),.CLKOUT4(),.CLKOUT5(),.CLKSWITCH_FLAG());
endmodule
`endif

module stitch_delay #(parameter WIDTH=1, parameter STAGES=1)(
    input wire clk, input wire rst_n, input wire [WIDTH-1:0] din,
    output wire [WIDTH-1:0] dout
);
    reg [WIDTH-1:0] stage [0:STAGES-1];
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i=0;i<STAGES;i=i+1) stage[i] <= 0;
        end else begin
            stage[0] <= din;
            for (i=1;i<STAGES;i=i+1) stage[i] <= stage[i-1];
        end
    end
    assign dout = stage[STAGES-1];
endmodule

/* Settings enter all stages in the same vout clock domain. Delay the request
   by the pixel latency at this tap before sampling it during vertical sync.
   Even a key transition on the last sync clock selects one whole frame. */
module stitch_frame_setting #(parameter WIDTH=1, ALIGN=0, RESET_VALUE=0)(
    input wire clk,rst_n,vsync,input wire [WIDTH-1:0] request,
    output reg [WIDTH-1:0] active
);
    wire [WIDTH-1:0] aligned;
    generate if(ALIGN==0) begin : direct
        assign aligned=request;
    end else begin : delayed
        stitch_delay #(WIDTH,ALIGN) controls(clk,rst_n,request,aligned);
    end endgenerate
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) active<=RESET_VALUE;
        else if(vsync) active<=aligned;
    end
endmodule

// Gray pointers cross independently. Prefetch only published words, including the first head after empty.
module stitch_afifo #(parameter WIDTH=64,AW=9)(
    input wire wc,wr,push,input wire [WIDTH-1:0] data,output wire full,
    input wire rc,rr,pop,output reg [WIDTH-1:0] head,output wire empty,
    output wire [AW:0] level
);
    // Any one-sided reset asynchronously clears both clock domains and releases synchronously per domain.
    wire both_rst_n=wr && rr;
    wire wr_sync_n,rr_sync_n;
    stitch_reset w_rst(wc,both_rst_n,wr_sync_n);
    stitch_reset r_rst(rc,both_rst_n,rr_sync_n);
    reg [WIDTH-1:0] ram [0:(1<<AW)-1];
    reg [AW:0] wp,rp,rp1,wg,rg,rg1,ws1,ws2,rs1,rs2;
    wire [AW:0] wn=wp+(push && !full);
    wire step=pop && !empty;
    wire [AW:0] rp2=rp1+1'b1;
    wire [AW:0] rg2=rp2^(rp2>>1);
    wire [AW:0] rn=step ? rp1 : rp;
    assign full=!wr_sync_n || (wg=={~rs2[AW:AW-1],rs2[AW-2:0]});
    reg head_valid;
    assign empty=!head_valid;
    wire fetch=step ? (rg1!=ws2) : (rg!=ws2);
    always @(posedge rc or negedge rr_sync_n)
        if(!rr_sync_n) head_valid<=0; else head_valid<=fetch;
    function [AW:0] binary;
        input [AW:0] gray;
        integer i;
        begin binary[AW]=gray[AW]; for(i=AW-1;i>=0;i=i-1) binary[i]=binary[i+1]^gray[i]; end
    endfunction
    assign level=binary(ws2)-rp;
    always @(posedge wc) if (push && !full) ram[wp[AW-1:0]]<=data;
    always @(posedge rc) if(fetch) head<=ram[rn[AW-1:0]];
    always @(posedge wc or negedge wr_sync_n)
        if (!wr_sync_n) begin {wp,wg,rs1,rs2}<=0; end
        else begin wp<=wn; wg<=wn^(wn>>1); rs1<=rg; rs2<=rs1; end
    always @(posedge rc or negedge rr_sync_n)
        if (!rr_sync_n) begin {rp,rg,ws1,ws2}<=0; rp1<={{AW{1'b0}},1'b1}; rg1<={{AW{1'b0}},1'b1}; end
        else begin
            ws1<=wg; ws2<=ws1;
            if(step) begin rp<=rp1; rg<=rg1; rp1<=rp2; rg1<=rg2; end
        end
endmodule

module stitch_sccb_writer #(parameter CLK_FREQ=50000000)(
    input wire clk,rst_n,start,input wire [31:0] command,
    output reg scl,inout wire sda,output reg done,output reg ok
);
    localparam BUS_FREE=0,START_BIT=1,DRIVE=2,RISE=3,SAMPLE=4,FALL=5,
               STOP_LOW=6,STOP_HIGH=7,STOP_RELEASE=8,START_HOLD=9;
    reg [3:0] state,bit_no;
    reg [1:0] byte_no;
    reg [31:0] shifter,phase;
    reg sda_low;
    assign sda=sda_low ? 1'b0 : 1'bz;
    wire tick=phase+32'd800000>=CLK_FREQ;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            {state,bit_no,byte_no,shifter,phase,sda_low,done,ok}<=0; scl<=1;
        end else begin
            done<=0;
            phase<=tick ? phase+32'd800000-CLK_FREQ : phase+32'd800000;
            if (state==BUS_FREE) begin
                if (start) begin
                    shifter<=command; state<=START_BIT; bit_no<=0; byte_no<=0; ok<=1; phase<=0;
                end
            end else if (tick) case(state)
                START_BIT: begin scl<=1; sda_low<=1; state<=START_HOLD; end
                START_HOLD: begin scl<=0; state<=DRIVE; end
                DRIVE: begin scl<=0; sda_low<=bit_no!=8 && !shifter[31]; state<=RISE; end
                RISE: begin scl<=1; state<=SAMPLE; end
                SAMPLE: begin if (bit_no==8 && sda) ok<=0; state<=FALL; end
                FALL: begin
                    scl<=0;
                    if (bit_no==8) begin
                        bit_no<=0; byte_no<=byte_no+1'b1;
                        state<=byte_no==3 ? STOP_LOW : DRIVE;
                    end else begin shifter<={shifter[30:0],1'b0}; bit_no<=bit_no+1'b1; state<=DRIVE; end
                end
                STOP_LOW: begin sda_low<=1; state<=STOP_HIGH; end
                STOP_HIGH: begin scl<=1; state<=STOP_RELEASE; end
                default: begin sda_low<=0; done<=1; state<=BUS_FREE; end
            endcase
        end
    end
endmodule

module stitch_bcd8(input wire clk,rst_n,start,input wire [7:0] number,output reg [11:0] digits);
    reg [3:0] remaining;
    reg [7:0] source;
    reg [11:0] scratch;
    function [3:0] add3;
        input [3:0] digit;
        begin add3=digit>=5 ? digit+4'd3 : digit; end
    endfunction
    wire [11:0] adjusted={add3(scratch[11:8]),add3(scratch[7:4]),add3(scratch[3:0])};
    wire [11:0] shifted={adjusted[10:0],source[7]};
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin remaining<=0; source<=0; scratch<=0; digits<=0; end
        else if(remaining!=0) begin
            scratch<=shifted; source<={source[6:0],1'b0}; remaining<=remaining-1'b1;
            if(remaining==1) digits<=shifted;
        end else if(start) begin source<=number; scratch<=0; remaining<=8; end
    end
endmodule

// Qualify both button edges for 20 ms and pulse once on a qualified press.
module stitch_key_press #(parameter integer CLK_FREQ=50_000_000)(
    input wire clk,rst_n,key_n, output wire press
);
    wire down;
    stitch_key_state #(CLK_FREQ) key_state(clk,rst_n,key_n,press,down);
endmodule

module stitch_key_state #(parameter integer CLK_FREQ=50_000_000)(
    input wire clk,rst_n,key_n, output reg press,down
);
    function integer count_bits;
        input integer last_count;
        begin
            count_bits=1;
            while (last_count>1) begin last_count=last_count>>1; count_bits=count_bits+1; end
        end
    endfunction
    localparam TICKS=CLK_FREQ>=50 ? CLK_FREQ/50 : 1;
    localparam WIDTH=count_bits(TICKS-1);
    reg [WIDTH-1:0] stable;
    reg sampled, synchronized_key;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin {sampled,synchronized_key,down,press}<=0; stable<=0; end
        else begin
            sampled<=!key_n;
            synchronized_key<=sampled;
            press<=0;
            if (synchronized_key==down) stable<=0;
            else if (stable==TICKS-1) begin
                down<=synchronized_key; press<=synchronized_key; stable<=0;
            end else stable<=stable+1'b1;
        end
    end
endmodule
