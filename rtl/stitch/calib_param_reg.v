// calib_param_reg | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module calib_param_reg #(
    parameter [9:0]   CAM_W       = `DEF_CAM_W,
    parameter [10:0]  PANO_W      = `DEF_PANO_W,
    parameter integer CLK_FREQ    = 50_000_000,
    parameter integer BAUD_RATE   = 115200,
    parameter integer FLAT_PRESET = 0,
    parameter integer OPT_CTRL_EN = 0
) (
    input  wire        clk_ctrl,
    input  wire        rst_ctrl_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,

    input  wire        uart_rx,
    input  wire        scan_frame_sof,
    input  wire        preset_toggle,
    input  wire        auto_commit,
    input  wire [559:0] auto_words,
    output wire        auto_preempt,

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
    output reg         geometry_changed,
    output wire        param_updated_led,

    // Lab-only optical command injection (clk_ctrl domain, gated by OPT_CTRL_EN)
    input  wire        opt_cmd_valid,
    input  wire [7:0]  opt_cmd_addr,
    input  wire [27:0] opt_cmd_data,
    output wire        opt_fifo_full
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
                // Measured rig at ~40 cm: uL-uR=132, vL-vR=10 at x=512.
                // Both axes use 15/16 and the right shear pivots at x=512.
                case (id)
                    0,4,9,13: boot_word = 28'd61440;
                    2:        boot_word = -28'sd6160384;   // -94
                    5:        boot_word = 28'd1310720;     // +20
                    8,17:     boot_word = 28'd65536;
                    11:       boot_word = -28'sd14811136;  // -226
                    12:       boot_word = 28'd640;
                    14:       boot_word = 28'd327680;      // +5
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
        input [1:0] slot;
        begin
            if (slot == 0) preset_word=boot_word(id);
            else case(id)
                0,4,9,13: preset_word=scale;
                11: preset_word=dx;
                2,12: preset_word=0;
                5: preset_word=28'd1572864;
                14: preset_word=28'd1048576;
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
    reg ack,previous_ack,dropping,rollback_pending,opt_tx_active;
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
    wire opt_push=(OPT_CTRL_EN != 0) && opt_cmd_valid && !full;
    wire uart_masked=(OPT_CTRL_EN != 0) && (opt_push || opt_tx_active);
    wire send_abort=(rollback_pending || (dropping && commit_pkt)) && !uart_masked;
    wire uart_push=decoded && !dropping && !uart_masked;
    wire [4:0] opt_index=(opt_cmd_addr<=8'd8) ? opt_cmd_addr[4:0] :
                         (opt_cmd_addr<=8'd24) ? (opt_cmd_addr[4:0]-5'd7) :
                         (opt_cmd_addr==8'hFF) ? COMMIT :
                         (opt_cmd_addr==8'hFE) ? ABORT : (opt_cmd_addr[4:0]-5'd14);
    wire [32:0] incoming=opt_push   ? {opt_index,opt_cmd_data} :
                         send_abort ? {ABORT,word_data[27:0]} :
                                      {index,word_data[27:0]};
    wire push=opt_push || send_abort || uart_push;
    assign opt_fifo_full=full;
    wire bank_cmd=!empty && (head[32:28]==COMMIT || head[32:28]==ABORT);
    wire apply_preset=FLAT_PRESET!=0 && preset_pending && scan_frame_sof && !bank_cmd;
    wire preset_edge=FLAT_PRESET!=0 && preset_toggle!=prev_preset_toggle;
    // UART owns its shadow bank from the first write to COMMIT/ABORT. Cancel
    // online search immediately when a new command arrives, even between SOFs.
    assign auto_preempt=!empty || staging_dirty || uart_poisoned || preset_pending || preset_edge;
    wire pop=!empty && !apply_preset && (head[32:28]!=COMMIT || scan_frame_sof);
    stitch_afifo #(33,6) commands(clk_ctrl,rst_ctrl_n,push,incoming,full,
        clk_vout,rst_vout_n,pop,head,empty,);
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin
            {posn,addr,word_data,check_byte,ack_sync,previous_ack,indicator,dropping,rollback_pending,opt_tx_active}<=0;
        end else begin
            ack_sync<={ack_sync[0],ack}; previous_ack<=ack_sync[1];
            if(previous_ack!=ack_sync[1]) indicator<=LED_TICKS;
            else if(indicator!=0) indicator<=indicator-1'b1;
            if ((OPT_CTRL_EN != 0) && opt_push) begin
                opt_tx_active <= (opt_index != COMMIT) && (opt_index != ABORT);
            end
            if (uart_masked) begin
                // Discard any UART transaction interrupted by an active optical transaction
                // until its terminating COMMIT arrives, preventing partial-write leakage.
                if (commit_pkt)
                    dropping <= 1'b0;
                else if (decoded || bad_data_pkt)
                    dropping <= 1'b1;
            end else begin
                if(rollback_pending && !full) rollback_pending<=0;
                if(commit_pkt) begin
                    dropping<=0;
                    if(full) rollback_pending<=1;
                end else if(bad_data_pkt || (decoded && !dropping && (full || rollback_pending))) begin
                    dropping<=1; rollback_pending<=1;
                end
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
    // Report a change only on an accepted live-bank write. Compare the
    // effective overlap bits, ignoring unused UART word bits. The two-stage
    // reduction completes in blanking, before the blend pipeline sees VSYNC.
    wire uart_apply = pop && head[32:28]==COMMIT && !uart_poisoned;
    wire auto_apply = scan_frame_sof && auto_commit && !auto_preempt && !pop;
    wire write_live = apply_preset || uart_apply || auto_apply;
    wire [27:0] next_live [0:19];
    reg [19:0] word_changed;
    genvar word_id;
    generate for(word_id=0;word_id<20;word_id=word_id+1) begin : live_update
        localparam [27:0] MASK = word_id<18 ? 28'hfffffff : 28'h00007ff;
        assign next_live[word_id] = apply_preset ? preset_word(word_id,preset_sc,preset_dx,preset_idx) :
                                    pop ? staging[word_id] : auto_words[28*word_id+:28];
        always @(posedge clk_vout or negedge rst_vout_n)
            if (!rst_vout_n) word_changed[word_id]<=1'b0;
            else word_changed[word_id]<=write_live &&
                |((next_live[word_id] ^ live[word_id]) & MASK);
    end endgenerate
    always @(posedge clk_vout or negedge rst_vout_n)
        if (!rst_vout_n) geometry_changed<=1'b0;
        else geometry_changed<=|word_changed;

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
            if (write_live)
                for(j=0;j<20;j=j+1) live[j]<=next_live[j];
            if (apply_preset) begin
                for(j=0;j<20;j=j+1) begin
                    staging[j]<=preset_word(j,preset_sc,preset_dx,preset_idx);
                end
                preset_pending<=1'b0; ack<=!ack;
                if (staging_dirty) uart_poisoned<=1'b1;
                staging_dirty<=1'b0;
            end else if(pop) begin
                if(head[32:28]==COMMIT) begin
                    if (!uart_poisoned) begin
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
            end else if (auto_apply) begin
                for(j=0;j<20;j=j+1) begin
                    staging[j]<=auto_words[28*j+:28];
                end
                ack<=!ack;
            end
            if (preset_edge) begin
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
