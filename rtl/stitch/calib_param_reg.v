// calib_param_reg | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module calib_param_reg #(
    parameter [9:0]   CAM_W       = `DEF_CAM_W,
    parameter [10:0]  PANO_W      = `DEF_PANO_W,
    parameter integer CLK_FREQ    = 50_000_000,
    parameter integer BAUD_RATE   = 115200,
    parameter integer FLAT_PRESET = 0
) (
    input  wire        clk_ctrl,
    input  wire        rst_ctrl_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    input  wire        uart_rx,
    input  wire        scan_frame_sof,
    input  wire        preset_toggle,

    // 左目单应逆矩阵 H_L^-1 (signed 28-bit Q12.16, clk_vout 域)
    output wire signed [`H_COEFF_W-1:0] h_l_00,
    output wire signed [`H_COEFF_W-1:0] h_l_01,
    output wire signed [`H_COEFF_W-1:0] h_l_02,
    output wire signed [`H_COEFF_W-1:0] h_l_10,
    output wire signed [`H_COEFF_W-1:0] h_l_11,
    output wire signed [`H_COEFF_W-1:0] h_l_12,
    output wire signed [`H_COEFF_W-1:0] h_l_20,
    output wire signed [`H_COEFF_W-1:0] h_l_21,
    output wire signed [`H_COEFF_W-1:0] h_l_22,

    // 右目单应逆矩阵 H_R^-1 (signed 28-bit Q12.16, clk_vout 域)
    output wire signed [`H_COEFF_W-1:0] h_r_00,
    output wire signed [`H_COEFF_W-1:0] h_r_01,
    output wire signed [`H_COEFF_W-1:0] h_r_02,
    output wire signed [`H_COEFF_W-1:0] h_r_10,
    output wire signed [`H_COEFF_W-1:0] h_r_11,
    output wire signed [`H_COEFF_W-1:0] h_r_12,
    output wire signed [`H_COEFF_W-1:0] h_r_20,
    output wire signed [`H_COEFF_W-1:0] h_r_21,
    output wire signed [`H_COEFF_W-1:0] h_r_22,

    // 重叠区标称左右边界 (全景 X 坐标, clk_vout 域)
    output wire [10:0] ov_x_start,
    output wire [10:0] ov_x_end,
    output wire        param_updated_led
);

    localparam TICKS=(CLK_FREQ+BAUD_RATE/2)/BAUD_RATE;
    localparam integer SHIFT = PANO_W>CAM_W ? PANO_W-CAM_W : 0;
    function [27:0] initial_word;
        input integer id;
        begin
            case(id)
                0,4,8,9,13,17: initial_word=28'd65536;
                11: initial_word=-(SHIFT <<< 16);
                18: initial_word=SHIFT;
                19: initial_word=CAM_W-1'b1;
                default: initial_word=0;
            endcase
        end
    endfunction
    reg [27:0] preset_sc, preset_dx;
    reg [1:0] preset_idx;
    always @* begin
        case (preset_idx)
            2'd1: begin preset_sc = 28'h000a8c0; preset_dx = 28'hfdc0000; end
            2'd2: begin preset_sc = 28'h000a4c0; preset_dx = 28'hfec0000; end
            2'd3: begin preset_sc = 28'h000b2c0; preset_dx = 28'hfb40000; end
            default: begin preset_sc = 28'h000adc0; preset_dx = 28'hfc80000; end
        endcase
    end
    function [27:0] boot_word;
        input integer id;
        begin
            if (FLAT_PRESET == 0) begin
                boot_word = initial_word(id);
            end else begin
                // Boot preset 0 for flat parallel DOUBLE-DVP-OV5640: ~45cm (dx=56, dy=8, s=0.6787).
                case (id)
                    0,4,9,13: boot_word = 28'h000adc0;
                    5:        boot_word = 28'h0180000; // +24.0
                    8,17:     boot_word = 28'h0010000; // +1.0
                    11:       boot_word = 28'hfc80000; // -56.0
                    14:       boot_word = 28'h0100000; // +16.0 (vR = vL - 8)
                    18:       boot_word = 28'd384;
                    19:       boot_word = 28'd639;
                    default:  boot_word = 28'd0;
                endcase
            end
        end
    endfunction
    function [27:0] preset_word;
        input integer id;
        input [27:0] scale,dx;
        begin
            case(id)
                0,4,9,13: preset_word=scale;
                11: preset_word=dx;
                default: preset_word=boot_word(id);
            endcase
        end
    endfunction
    reg [1:0] rx_sync;
    reg [15:0] ticks;
    reg [3:0] bit_no;
    reg [7:0] received;
    reg byte_done;
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin rx_sync<=3; ticks<=0; bit_no<=0; received<=0; byte_done<=0; end
        else begin
            rx_sync <= {rx_sync[0],uart_rx};
            byte_done <= 0;
            if (bit_no==0) begin
                if (!rx_sync[1]) begin bit_no<=1; ticks<=(TICKS>>1)-1; end
            end else if (ticks!=0) ticks <= ticks-1'b1;
            else begin
                ticks <= TICKS-1;
                if (bit_no==1) bit_no <= rx_sync[1] ? 0 : 2;
                else if (bit_no==10) begin byte_done<=rx_sync[1]; bit_no<=0; end
                else begin received<={rx_sync[1],received[7:1]}; bit_no<=bit_no+1'b1; end
            end
        end
    end
    reg [2:0] posn;
    reg [7:0] check_byte, addr;
    reg [31:0] word_data;
    // Complete 8-byte commands cross via a compact 64-entry command FIFO.
    // A COMMIT at its head holds subsequent writes until the same SOF at
    // which staging is copied to live. Partial edits survive normal commits.
    localparam [4:0] COMMIT=20,ABORT=21;
    localparam LED_TICKS=CLK_FREQ/4;
    reg [27:0] staging [0:19],live [0:19];
    reg ack,previous_ack,dropping,rollback_pending;
    reg prev_preset_toggle,preset_pending;
    reg staging_dirty,uart_poisoned;
    reg [1:0] ack_sync;
    reg [23:0] indicator;
    assign param_updated_led=|indicator;
    wire recognized=addr<=8 || (addr>=16 && addr<=24) || addr==32 || addr==33 || addr==255;
    wire decoded=byte_done && posn==7 && received==check_byte && recognized;
    wire bad_data_pkt=byte_done && posn==7 && (received!=check_byte || !recognized) && addr!=8'hff;
    wire [4:0] index=addr<=8 ? addr[4:0] : addr<=24 ? addr-7 :
                     addr==255 ? COMMIT : addr-14;
    wire full,empty;
    wire [32:0] head;
    wire commit_pkt=decoded && index==COMMIT;
    wire send_abort=rollback_pending || (dropping && commit_pkt);
    wire [32:0] incoming={send_abort ? ABORT : index,word_data[27:0]};
    wire push=send_abort || (decoded && !dropping);
    wire bank_cmd=!empty && (head[32:28]==COMMIT || head[32:28]==ABORT);
    wire apply_preset=FLAT_PRESET!=0 && preset_pending && scan_frame_sof && !bank_cmd;
    wire pop=!empty && !apply_preset && (head[32:28]!=COMMIT || scan_frame_sof);
    stitch_afifo #(33,6) commands(clk_ctrl,rst_ctrl_n,push,incoming,full,
        clk_vout,rst_vout_n,pop,head,empty,);
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin
            {posn,addr,word_data,check_byte,ack_sync,previous_ack,indicator,dropping,rollback_pending}<=0;
        end else begin
            ack_sync<={ack_sync[0],ack}; previous_ack<=ack_sync[1];
            if(previous_ack!=ack_sync[1]) indicator<=LED_TICKS;
            else if(indicator!=0) indicator<=indicator-1'b1;
            if(rollback_pending && !full) rollback_pending<=0;
            if(commit_pkt) begin
                dropping<=0;
                if(full) rollback_pending<=1;
            end else if(bad_data_pkt || (decoded && !dropping && (full || rollback_pending))) begin
                dropping<=1; rollback_pending<=1;
            end
            if(byte_done) case(posn)
                0: if(received==8'haa) begin posn<=1; check_byte<=8'haa; end
                1: if(received==8'h55) begin posn<=2; check_byte<=8'hff; end
                   else posn<=received==8'haa ? 1 : 0;
                2: begin addr<=received; check_byte<=check_byte^received; posn<=3; end
                7: if(received!=check_byte && received==8'haa) begin posn<=1; check_byte<=8'haa; end
                   else posn<=0;
                default: begin
                    word_data<={word_data[23:0],received}; check_byte<=check_byte^received; posn<=posn+1'b1;
                end
            endcase
        end
    end
    integer j;
    always @(posedge clk_vout or negedge rst_vout_n) begin
        if(!rst_vout_n) begin
            ack<=0; prev_preset_toggle<=0; preset_pending<=0; preset_idx<=0;
            staging_dirty<=0; uart_poisoned<=0;
            for(j=0;j<20;j=j+1) begin
                staging[j]<=boot_word(j); live[j]<=boot_word(j);
            end
        end else begin
            prev_preset_toggle<=preset_toggle;
            if (apply_preset) begin
                for(j=0;j<20;j=j+1) begin
                    staging[j]<=preset_word(j,preset_sc,preset_dx);
                    live[j]<=preset_word(j,preset_sc,preset_dx);
                end
                preset_pending<=1'b0; ack<=!ack;
                if (staging_dirty) uart_poisoned<=1'b1;
                staging_dirty<=1'b0;
            end else if(pop) begin
                if(head[32:28]==COMMIT) begin
                    if (!uart_poisoned) begin
                        for(j=0;j<20;j=j+1) live[j]<=staging[j];
                        ack<=!ack;
                    end
                    staging_dirty<=1'b0; uart_poisoned<=1'b0;
                end else if(head[32:28]==ABORT) begin
                    for(j=0;j<20;j=j+1) staging[j]<=live[j];
                    staging_dirty<=1'b0; uart_poisoned<=1'b0;
                end else if (!uart_poisoned) begin
                    staging[head[32:28]]<=head[27:0];
                    staging_dirty<=1'b1;
                end
            end
            if (FLAT_PRESET!=0 && preset_toggle!=prev_preset_toggle) begin
                preset_idx<=preset_idx+2'd1; preset_pending<=1;
            end
        end
    end
    assign {h_l_00,h_l_01,h_l_02} = {live[0],live[1],live[2]};
    assign {h_l_10,h_l_11,h_l_12} = {live[3],live[4],live[5]};
    assign {h_l_20,h_l_21,h_l_22} = {live[6],live[7],live[8]};
    assign {h_r_00,h_r_01,h_r_02} = {live[9],live[10],live[11]};
    assign {h_r_10,h_r_11,h_r_12} = {live[12],live[13],live[14]};
    assign {h_r_20,h_r_21,h_r_22} = {live[15],live[16],live[17]};
    assign ov_x_start=live[18][10:0];
    assign ov_x_end=live[19][10:0];
endmodule
