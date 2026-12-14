// ddr3_frame_hub | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module ddr3_frame_hub #(
    parameter [9:0] CAM_W = `DEF_CAM_W,
    parameter [9:0] CAM_H = `DEF_CAM_H,
    parameter integer ONE_SEC_CYC=50_000_000
) (
    input  wire        clk_ddr_ui,
    input  wire        rst_ddr_n,
    input  wire        clk_vout,
    input  wire        rst_vout_n,
    input  wire        cam_l_pclk,
    input  wire        rst_caml_n,
    input  wire        cam_r_pclk,
    input  wire        rst_camr_n,

    // 左目采集输入 (cam_l_pclk 域)
    input  wire        rx_l_pix_valid,
    input  wire [15:0] rx_l_pix_rgb565,
    input  wire [9:0]  rx_l_pix_col,
    input  wire [9:0]  rx_l_pix_row,
    input  wire        rx_l_frame_sof,
    input  wire        rx_l_frame_eof,

    // 右目采集输入 (cam_r_pclk 域)
    input  wire        rx_r_pix_valid,
    input  wire [15:0] rx_r_pix_rgb565,
    input  wire [9:0]  rx_r_pix_col,
    input  wire [9:0]  rx_r_pix_row,
    input  wire        rx_r_frame_sof,
    input  wire        rx_r_frame_eof,

    // 来自成员 C 的场起始脉冲 (clk_vout 域, 原子切页)
    input  wire        scan_frame_sof,

    // [冻结边界 1] 成员 B 左目顺序行预取接口 (clk_vout 域)
    input  wire        pf_l_req,
    input  wire [9:0]  pf_l_row_idx,
    output wire        pf_l_ack,
    output wire        pf_l_pix_valid,
    output wire [15:0] pf_l_pix_rgb565,
    output wire [9:0]  pf_l_pix_col,
    output wire [9:0]  pf_l_pix_row,
    output wire        pf_l_row_done,

    // [冻结边界 1] 成员 B 右目顺序行预取接口 (clk_vout 域)
    input  wire        pf_r_req,
    input  wire [9:0]  pf_r_row_idx,
    output wire        pf_r_ack,
    output wire        pf_r_pix_valid,
    output wire [15:0] pf_r_pix_rgb565,
    output wire [9:0]  pf_r_pix_col,
    output wire [9:0]  pf_r_pix_row,
    output wire        pf_r_row_done,

    input wire ddr_calibrated,
    output wire [27:0] ui_awaddr,
    output wire [3:0] ui_awlen,
    output wire ui_awvalid,
    input wire ui_awready,
    output wire [255:0] ui_wdata,
    output wire [31:0] ui_wstrb,
    input wire ui_wready,
    input wire ui_wlast,
    output wire [27:0] ui_araddr,
    output wire [3:0] ui_arlen,
    output wire ui_arvalid,
    input wire ui_arready,
    input wire [255:0] ui_rdata,
    input wire ui_rvalid,
    input wire ui_rlast,
    output wire        ddr_init_done,
    input wire clk_ctrl,rst_ctrl_n,
    output wire pair_commit,disp_new_frame,disp_fresh_toggle,
    output reg [7:0] pair_fps_val,out_fps_val,
    output wire capture_overflow_l,capture_overflow_r
);

    localparam WORDS=(CAM_W+3)/4;
    wire [65:0] token_l,token_r;
    wire empty_l,empty_r,pop_l,pop_r;
    wire [9:0] level_l,level_r;
    wire [1:0] boundary;
    wire newest_l,newest_r,older_l,older_r;
    stitch_capture_fifo #(CAM_W) capture_l(cam_l_pclk,rst_caml_n,
        rx_l_pix_valid,rx_l_pix_rgb565,rx_l_pix_col,rx_l_frame_sof,rx_l_frame_eof,
        clk_ddr_ui,rst_ddr_n,pop_l,token_l,empty_l,level_l,boundary[0],newest_l,older_l,capture_overflow_l);
    stitch_capture_fifo #(CAM_W) capture_r(cam_r_pclk,rst_camr_n,
        rx_r_pix_valid,rx_r_pix_rgb565,rx_r_pix_col,rx_r_frame_sof,rx_r_frame_eof,
        clk_ddr_ui,rst_ddr_n,pop_r,token_r,empty_r,level_r,boundary[1],newest_r,older_r,capture_overflow_r);
    wire mark_l=!empty_l && token_l[65],mark_r=!empty_r && token_r[65];
    localparam VGA_HTS=1600, VGA_WIDTH=640, UI_MHZ=100, PCLK_MHZ=48;
    localparam [12:0] SOF_WINDOW=(CAM_W*VGA_HTS*UI_MHZ+VGA_WIDTH*PCLK_MHZ-1)/(VGA_WIDTH*PCLK_MHZ)+4;
    reg [12:0] skew_ticks;
    reg [1:0] leading;
    reg qualified;
    wire matched_boundary=(&boundary) || (|(boundary & {leading[0],leading[1]}));
    always @(posedge clk_ddr_ui or negedge rst_ddr_n) begin
        if(!rst_ddr_n) begin {leading,qualified,skew_ticks}<=0; end
        else if(|boundary) begin
            qualified<=matched_boundary; leading<=matched_boundary ? 2'b00 : boundary; skew_ticks<=SOF_WINDOW;
        end else if(|leading) begin
            skew_ticks<=skew_ticks-1'b1;
            if(skew_ticks==1) leading<=0;
        end
    end
    wire common_mark=mark_l && mark_r && newest_l && newest_r && qualified;
    wire stale_l=mark_l && (older_l || (newest_l && !qualified && !leading[0]));
    wire stale_r=mark_r && (older_r || (newest_r && !qualified && !leading[1]));
    reg [1:0] wr_bank,rd_bank,latest_bank;
    reg have_latest,have_read,epoch,epoch_ack;
    reg [1:0] epoch_ui,ack_video,valid_video;
    wire page_ready=epoch==ack_video[1] && valid_video[1];
    always @(posedge clk_vout or negedge rst_vout_n)
        if (!rst_vout_n) begin epoch<=0; ack_video<=0; valid_video<=0; end
        else begin
            if (scan_frame_sof) epoch<=!epoch;
            ack_video<={ack_video[0],epoch_ack};
            valid_video<={valid_video[0],have_read};
        end
    // Byte addressing: the high bits select a 4 MiB slot; each row has a 2 KiB stride.
    function [27:0] address;
        input eye; input [1:0] bank; input [9:0] row_num; input [8:0] word_num;
        reg [2:0] slot;
        begin
            slot=eye ? 3'd3+bank : bank;
            address=({25'd0,slot}<<22) | ({18'd0,row_num}<<`DDR_LINE_SHIFT) | ({19'd0,word_num}<<3);
        end
    endfunction
    localparam FULL_BURST_WORDS=(WORDS/64)*64, TAIL_WORDS=WORDS%64;
    function [6:0] beats;
        input [8:0] word_num;
        // Every burst starts on a 64-word boundary within its row.
        begin beats=word_num<FULL_BURST_WORDS ? 7'd64 : TAIL_WORDS; end
    endfunction
    wire [63:0] wdata,rdata;
    wire [7:0] wstrb;
    wire awready,wready,bvalid,arready,rvalid,rlast;
    wire [1:0] bresp,rresp;
    reg [27:0] awaddr,araddr;
    reg [7:0] awlen,arlen;
    localparam ALIGN=0,SELECT_WRITE=1,AW=2,WDATA=3,BRESP=4,PREPARE_WRITE=5;
    localparam READ_IDLE=0,AR=1,RDATA=2;
    reg [2:0] ws;
    reg [1:0] rs;
    wire switch_page=epoch_ui[1]!=epoch_ack && rs==READ_IDLE;
    wire [1:0] pinned=switch_page && have_latest ? latest_bank : rd_bank;
    wire [1:0] next_bank=(wr_bank!=0 && pinned!=0) ? 0 : (wr_bank!=1 && pinned!=1) ? 1 : 2;
    // Only a successful stereo commit advances wr_bank. Observe it one UI cycle
    // later, when latest_bank already contains that generation. A sticky pending
    // bit handles skipped commits and sequence-number wrap without crossing a bus.
    reg [1:0] previous_writer,event_toggle;
    reg unseen_generation;
    wire published=previous_writer!=wr_bank;
    wire read_boundary=switch_page && have_latest;
    always @(posedge clk_ddr_ui or negedge rst_ddr_n) begin
        if(!rst_ddr_n) begin previous_writer<=1; unseen_generation<=0; event_toggle<=0; end
        else begin
            previous_writer<=wr_bank;
            unseen_generation<=(unseen_generation || published) && !read_boundary;
            if(published) event_toggle[0]<=!event_toggle[0];
            if(read_boundary && (unseen_generation || published)) event_toggle[1]<=!event_toggle[1];
        end
    end
    // Frame events are more than two control clocks apart. Only the second
    // synchronizer stage and its local history feed the destination counters.
    (* ASYNC_REG="TRUE" *) reg [1:0] event_meta,event_sync;
    reg [1:0] event_history;
    assign {disp_new_frame,pair_commit}=event_sync ^ event_history;
    assign disp_fresh_toggle=event_toggle[1];
    reg [31:0] rate_ticks;
    reg [7:0] pair_count,out_count;
    wire [7:0] next_pair=pair_count+{7'd0,pair_commit && !(&pair_count)};
    wire [7:0] next_out=out_count+{7'd0,disp_new_frame && !(&out_count)};
    always @(posedge clk_ctrl or negedge rst_ctrl_n) begin
        if(!rst_ctrl_n) begin
            {event_meta,event_sync,event_history,rate_ticks,pair_count,out_count,pair_fps_val,out_fps_val}<=0;
        end else begin
            event_meta<=event_toggle; event_sync<=event_meta; event_history<=event_sync;
            if(rate_ticks==ONE_SEC_CYC-1) begin
                rate_ticks<=0; pair_fps_val<=next_pair; out_fps_val<=next_out;
                pair_count<=0; out_count<=0;
            end else begin
                rate_ticks<=rate_ticks+1'b1; pair_count<=next_pair; out_count<=next_out;
            end
        end
    end
    reg [15:0] sequence_id;
    reg bad_pair,write_eye,last_eye;
    reg [9:0] write_row [0:1];
    reg [8:0] write_word [0:1];
    reg [6:0] sent,burst_size;
    wire paired=ws==ALIGN && common_mark;
    wire [65:0] selected=write_eye ? token_r : token_l;
    wire available=write_eye ? !empty_r : !empty_l;
    wire wvalid=ws==WDATA && available;
    wire wlast=sent+1'b1==burst_size;
    wire consume=wvalid && wready && !selected[65];
    wire excess_l=ws==SELECT_WRITE && !empty_l && !mark_l && write_row[0]>=CAM_H;
    wire excess_r=ws==SELECT_WRITE && !empty_r && !mark_r && write_row[1]>=CAM_H;
    assign pop_l=(ws==ALIGN && !empty_l && (!mark_l || paired || stale_l)) ||
                 (consume && !write_eye) || excess_l;
    assign pop_r=(ws==ALIGN && !empty_r && (!mark_r || paired || stale_r)) ||
                 (consume && write_eye) || excess_r;
    assign wdata=selected[63:0];
    localparam [7:0] TAIL_MASK=CAM_W%4==0 ? 8'hff : (1<<(2*(CAM_W%4)))-1;
    assign wstrb=selected[65] ? 8'd0 : write_word[write_eye]+sent==WORDS-1 ? TAIL_MASK : 8'hff;
    wire can_l=!empty_l && !mark_l && write_row[0]<CAM_H;
    wire can_r=!empty_r && !mark_r && write_row[1]<CAM_H;
    // Wait for an entire burst where possible. The other eye may progress
    // while its peer is blanked. Short/malformed bursts finish with zero strobes.
    reg burst_ready_l,burst_ready_r;
    always @(posedge clk_ddr_ui or negedge rst_ddr_n)
        if(!rst_ddr_n) begin burst_ready_l<=0; burst_ready_r<=0; end
        else begin
            burst_ready_l<=level_l>=beats(write_word[0]);
            burst_ready_r<=level_r>=beats(write_word[1]);
        end
    wire choose_r=can_r && (!can_l || (burst_ready_r && (!burst_ready_l || !last_eye)));
    wire awvalid=ws==AW,bready=ws==BRESP;
    always @(posedge clk_ddr_ui or negedge rst_ddr_n) begin
        if (!rst_ddr_n) begin
            ws<=ALIGN; wr_bank<=1; rd_bank<=0; latest_bank<=0;
            {have_latest,have_read,epoch_ui,epoch_ack,sequence_id,bad_pair,write_eye,last_eye}<=0;
            {sent,burst_size,awaddr,awlen,write_row[0],write_row[1],write_word[0],write_word[1]}<=0;
        end else begin
            epoch_ui<={epoch_ui[0],epoch};
            if (switch_page) begin rd_bank<=pinned; have_read<=have_latest; epoch_ack<=epoch_ui[1]; end
            case(ws)
                ALIGN: if (paired) begin
                    sequence_id<=sequence_id+1'b1; bad_pair<=0;
                    {write_row[0],write_row[1],write_word[0],write_word[1]}<=0;
                    ws<=SELECT_WRITE;
                end
                SELECT_WRITE: begin
                    if (excess_l || excess_r) bad_pair<=1;
                    if (stale_l || stale_r) ws<=ALIGN;
                    else if (common_mark) begin
                        if (!bad_pair && token_l[64] && token_r[64] && write_row[0]==CAM_H && write_row[1]==CAM_H) begin
                            latest_bank<=wr_bank; have_latest<=1; wr_bank<=next_bank;
                        end
                        ws<=ALIGN;
                    end else if (can_l || can_r) begin
                        write_eye<=choose_r; last_eye<=choose_r;
                        ws<=PREPARE_WRITE;
                    end
                end
                PREPARE_WRITE: begin
                    awaddr<=address(write_eye,wr_bank,write_row[write_eye],write_word[write_eye]);
                    burst_size<=beats(write_word[write_eye]); awlen<=beats(write_word[write_eye])-1'b1;
                    sent<=0; ws<=AW;
                end
                AW: if (awready) ws<=WDATA;
                WDATA: if (wvalid && wready) begin
                    if (selected[65]) bad_pair<=1;
                    if (wlast) ws<=BRESP; else sent<=sent+1'b1;
                end
                BRESP: if (bvalid) begin
                    if (bresp!=0) bad_pair<=1;
                    if (write_word[write_eye]+burst_size==WORDS) begin
                        write_word[write_eye]<=0; write_row[write_eye]<=write_row[write_eye]+1'b1;
                    end else write_word[write_eye]<=write_word[write_eye]+burst_size;
                    ws<=SELECT_WRITE;
                end
                default: ws<=ALIGN;
            endcase
        end
    end

    wire read_req_l,read_req_r,full_l,full_r;
    wire [9:0] row_l,row_r;
    reg read_eye,last_read;
    reg [9:0] read_row;
    reg [8:0] read_word;
    reg [1:0] read_bank;
    wire [63:0] read_payload=rresp==0 ? rdata : 64'd0;
    wire select_r=read_req_r && (!read_req_l || !last_read);
    wire take=rs==READ_IDLE && !switch_page && have_read && (read_req_l || read_req_r);
    wire read_ack_l=take && !select_r, read_ack_r=take && select_r;
    wire arvalid=rs==AR,rready=rs==RDATA && !(read_eye ? full_r : full_l);
    wire return_l=rvalid && rready && !read_eye, return_r=rvalid && rready && read_eye;
    stitch_line_reader #(CAM_W) fetch_l(clk_vout,rst_vout_n,clk_ddr_ui,rst_ddr_n,
        scan_frame_sof,page_ready,pf_l_req,pf_l_row_idx,pf_l_ack,pf_l_pix_valid,
        pf_l_pix_rgb565,pf_l_pix_col,pf_l_pix_row,pf_l_row_done,
        read_req_l,row_l,read_ack_l,return_l,read_payload,full_l);
    stitch_line_reader #(CAM_W) fetch_r(clk_vout,rst_vout_n,clk_ddr_ui,rst_ddr_n,
        scan_frame_sof,page_ready,pf_r_req,pf_r_row_idx,pf_r_ack,pf_r_pix_valid,
        pf_r_pix_rgb565,pf_r_pix_col,pf_r_pix_row,pf_r_row_done,
        read_req_r,row_r,read_ack_r,return_r,read_payload,full_r);
    always @(posedge clk_ddr_ui or negedge rst_ddr_n) begin
        if (!rst_ddr_n) begin
            {rs,read_eye,last_read,read_row,read_word,read_bank,araddr,arlen}<=0;
        end else case(rs)
            READ_IDLE: if (take) begin
                read_eye<=select_r; last_read<=select_r; read_bank<=rd_bank;
                read_row<=select_r ? row_r : row_l; read_word<=0;
                araddr<=address(select_r,rd_bank,select_r ? row_r : row_l,9'd0);
                arlen<=beats(0)-1'b1; rs<=AR;
            end
            AR: if (arready) rs<=RDATA;
            RDATA: if (rready && rvalid) begin
                read_word<=read_word+1'b1;
                if (rlast) begin
                    if (read_word==WORDS-1) rs<=READ_IDLE;
                    else begin
                        araddr<=address(read_eye,read_bank,read_row,read_word+1'b1);
                        arlen<=beats(read_word+1'b1)-1'b1; rs<=AR;
                    end
                end
            end
            default: rs<=READ_IDLE;
        endcase
    end
    pgl50h_hmss_axi64 memory(
        .calibrated(ddr_calibrated),
        .ui_awaddr(ui_awaddr),
        .ui_awlen(ui_awlen),
        .ui_awvalid(ui_awvalid),
        .ui_awready(ui_awready),
        .ui_wdata(ui_wdata),
        .ui_wstrb(ui_wstrb),
        .ui_wready(ui_wready),
        .ui_wlast(ui_wlast),
        .ui_araddr(ui_araddr),
        .ui_arlen(ui_arlen),
        .ui_arvalid(ui_arvalid),
        .ui_arready(ui_arready),
        .ui_rdata(ui_rdata),
        .ui_rvalid(ui_rvalid),
        .ui_rlast(ui_rlast),
        .aclk(clk_ddr_ui),.aresetn(rst_ddr_n),.init_done(ddr_init_done),
        .awvalid(awvalid),.awready(awready),.awaddr(awaddr),.awlen(awlen),.awsize(3'd3),.awburst(2'b01),
        .wvalid(wvalid),.wready(wready),.wdata(wdata),.wstrb(wstrb),.wlast(wlast),
        .bvalid(bvalid),.bready(bready),.bresp(bresp),
        .arvalid(arvalid),.arready(arready),.araddr(araddr),.arlen(arlen),.arsize(3'd3),.arburst(2'b01),
        .rvalid(rvalid),.rready(rready),.rdata(rdata),.rlast(rlast),.rresp(rresp));
endmodule

module stitch_capture_fifo #(parameter CAM_W=640)(
    input wire pclk,prst,valid,input wire [15:0] pixel,input wire [9:0] col,
    input wire sof,eof,input wire uclk,urst,pop,output wire [65:0] token,
    output wire empty,output wire [9:0] level,output wire boundary,newest,older,
    output reg overflow
);
    reg [47:0] partial;
    reg closed_ok,mark_toggle;
    wire full,cam_reset_n,ui_reset_n;
    stitch_reset cam_reset(pclk,prst && urst,cam_reset_n);
    stitch_reset ui_reset(uclk,prst && urst,ui_reset_n);
    wire pack=valid && (col[1:0]==3 || col==CAM_W-1);
    wire [63:0] packed_word=({48'd0,pixel}<<(16*col[1:0])) | {16'd0,partial};
    wire [65:0] entry=sof ? {1'b1,(eof||closed_ok)&&!overflow,64'd0} : {2'd0,packed_word};
    always @(posedge pclk or negedge cam_reset_n) begin
        if (!cam_reset_n) begin {partial,mark_toggle,overflow,closed_ok}<=0; end
        else begin
            if (sof && !full) mark_toggle<=!mark_toggle;
            if (sof) begin overflow<=full; closed_ok<=0; end
            else if (eof) closed_ok<=1;
            if (pack && full) overflow<=1;
            if (sof || pack) partial<=0;
            else if (valid) partial[col[1:0]*16+:16]<=pixel;
        end
    end
    stitch_afifo #(66,9) buffer_mem(pclk,cam_reset_n,sof||pack,entry,full,uclk,ui_reset_n,pop,token,empty,level);
    (* ASYNC_REG="TRUE" *) reg [1:0] mark_sync;
    reg mark_seen;
    reg [9:0] pending_marks;
    wire retire=pop && !empty && token[65];
    assign boundary=mark_sync[1]^mark_seen;
    assign newest=pending_marks==1;
    assign older=|pending_marks[9:1];
    always @(posedge uclk or negedge ui_reset_n) begin
        if(!ui_reset_n) begin {mark_sync,mark_seen,pending_marks}<=0; end
        else begin
            mark_sync<={mark_sync[0],mark_toggle}; mark_seen<=mark_sync[1];
            if(boundary && !retire) pending_marks<=pending_marks+1'b1;
            else if(retire && !boundary) pending_marks<=pending_marks-1'b1;
        end
    end
endmodule

module stitch_line_reader #(parameter CAM_W=640)(
    input wire vc,vr,uc,ur,sof,page_ready,req,input wire [9:0] row_idx,
    output reg ack,valid,output reg [15:0] pixel,output reg [9:0] col,row_num,output reg done,
    output wire request,output wire [9:0] requested_row,input wire accept,push,
    input wire [63:0] data,output wire full
);
    reg toggle,accepted,busy;
    reg [1:0] synced;
    reg [9:0] active_row,column;
    wire [63:0] head;
    wire empty;
    wire pop=busy && !empty && (column[1:0]==3 || column==CAM_W-1);
    assign request=synced[1]!=accepted;
    assign requested_row=active_row;
    always @(posedge uc or negedge ur)
        if (!ur) begin synced<=0; accepted<=0; end
        else begin synced<={synced[0],toggle}; if (accept) accepted<=synced[1]; end
    always @(posedge vc or negedge vr) begin
        if (!vr) begin {toggle,busy,active_row,column,ack,valid,pixel,col,row_num,done}<=0; end
        else begin
            ack<=0; valid<=0; done<=0;
            if (req && !busy && !ack && page_ready && !sof) begin
                toggle<=!toggle; busy<=1; active_row<=row_idx; column<=0; ack<=1;
            end
            if (busy && !empty) begin
                valid<=1; pixel<=head[column[1:0]*16+:16]; col<=column; row_num<=active_row;
                if (column==CAM_W-1) begin busy<=0; done<=1; end
                else column<=column+1'b1;
            end
        end
    end
    stitch_afifo #(64,9) buffer_mem(uc,ur,push,data,full,vc,vr,pop,head,empty,);
endmodule

// Single clock from the HMIC UI. Buffer one complete burst per direction:
// the native write channel has no WVALID and the read channel has no RREADY.
module pgl50h_hmss_axi64(
    input wire aclk,aresetn,calibrated,output wire init_done,
    output wire [27:0] ui_awaddr,
    output wire [3:0] ui_awlen,
    output wire ui_awvalid,
    input wire ui_awready,
    output wire [255:0] ui_wdata,
    output wire [31:0] ui_wstrb,
    input wire ui_wready,
    input wire ui_wlast,
    output wire [27:0] ui_araddr,
    output wire [3:0] ui_arlen,
    output wire ui_arvalid,
    input wire ui_arready,
    input wire [255:0] ui_rdata,
    input wire ui_rvalid,
    input wire ui_rlast,
    input wire awvalid,output wire awready,input wire [27:0] awaddr,input wire [7:0] awlen,
    input wire [2:0] awsize,input wire [1:0] awburst,input wire wvalid,output wire wready,
    input wire [63:0] wdata,input wire [7:0] wstrb,input wire wlast,output reg bvalid,
    input wire bready,output wire [1:0] bresp,input wire arvalid,output wire arready,
    input wire [27:0] araddr,input wire [7:0] arlen,input wire [2:0] arsize,input wire [1:0] arburst,
    output reg rvalid,input wire rready,output wire [63:0] rdata,output wire rlast,output wire [1:0] rresp
);
    reg [1:0] calibration;
    always @(posedge aclk or negedge aresetn)
        if(!aresetn) calibration<=0; else calibration<={calibration[0],calibrated};
    assign init_done=calibration[1];
    localparam IDLE=0,WRITE_ADDR=1,WRITE_DATA=2,READ_ADDR=3,READ_DATA=4;
    reg [2:0] state;
    reg collecting,write_queued,read_queued,read_busy,deliver;
    reg write_error,read_error;
    reg [3:0] native_beat;
    reg [5:0] wcount,rcount,wlen,rlen;
    reg [27:0] wbase,rbase;
    assign awready=init_done && !collecting && !write_queued && !bvalid;
    assign arready=init_done && !read_busy;
    assign wready=collecting;
    assign rlast=rcount==rlen;
    assign bresp={write_error,1'b0};
    assign rresp={read_error,1'b0};
    assign ui_awvalid=state==WRITE_ADDR;
    assign ui_arvalid=state==READ_ADDR;
    assign ui_awaddr=wbase;
    assign ui_araddr=rbase;
    assign ui_awlen=wlen[5:2];
    assign ui_arlen=rlen[5:2];
    wire write_accept=ui_wready && (state==WRITE_DATA || (ui_awvalid && ui_awready));
    wire read_accept=ui_rvalid && (state==READ_DATA || (ui_arvalid && ui_arready));
    wire issue_write=state==IDLE && write_queued;
    wire prefetch_next=write_accept && !ui_wlast;
    wire [3:0] write_index=issue_write ? 4'd0 : native_beat+1'b1;
    reg [255:0] read_buf [0:15];
    reg [255:0] host_word;
    wire [255:0] native_word;
    wire [31:0] native_mask;
    // Each 64-bit host lane and its eight byte enables share one RAM word.
    // Both ports use scalar enables, including the one-cycle native lookahead.
    genvar lane;
    generate for(lane=0;lane<4;lane=lane+1) begin : write_lane
        reg [71:0] write_buf [0:15];
        reg [71:0] data_and_mask;
        always @(posedge aclk) begin
            if(wvalid && wready && wcount[1:0]==lane) write_buf[wcount[5:2]]<={wstrb,wdata};
            if(issue_write || prefetch_next) data_and_mask<=write_buf[write_index];
        end
        assign native_word[lane*64+:64]=data_and_mask[63:0];
        assign native_mask[lane*8+:8]=data_and_mask[71:64];
    end endgenerate
    wire [31:0] tail_mask=32'hffffffff >> {~wlen[1:0],3'b000};
    reg final_word;
    always @(posedge aclk) begin
        if(issue_write || prefetch_next) final_word<=write_index==ui_awlen;
        if(read_accept) read_buf[native_beat]<=ui_rdata;
    end
    assign ui_wdata=native_word;
    assign ui_wstrb=final_word ? native_mask & tail_mask : native_mask;
    wire [5:0] next_count=rcount+1'b1;
    wire [3:0] read_index=deliver ? 4'd0 : next_count[5:2];
    always @(posedge aclk)
        if(deliver || (rvalid && rready && !rlast && rcount[1:0]==3))
            host_word<=read_buf[read_index];
    assign rdata=rvalid ? host_word[rcount[1:0]*64+:64] : 64'd0;
    always @(posedge aclk or negedge aresetn) begin
        if(!aresetn) begin
            state<=IDLE; native_beat<=0;
            {collecting,write_queued,read_queued,read_busy,deliver,bvalid,rvalid}<=0;
            {wcount,rcount,wlen,rlen,wbase,rbase,write_error,read_error}<=0;
        end else begin
            deliver<=0;
            if(awvalid && awready) begin
                wbase<=awaddr>>2; wlen<=awlen[5:0]; wcount<=0; collecting<=1;
                write_error<=awaddr[4:0]!=0 || awlen>63 || awsize!=3 || awburst!=1;
            end
            if(wvalid && wready) begin
                if(wlast!=(wcount==wlen)) write_error<=1;
                if(wcount==wlen) begin write_queued<=1; collecting<=0; end
                else wcount<=wcount+1'b1;
            end
            if(arvalid && arready) begin
                rbase<=araddr>>2; rlen<=arlen[5:0]; rcount<=0; read_queued<=1; read_busy<=1;
                read_error<=araddr[4:0]!=0 || arlen>63 || arsize!=3 || arburst!=1;
            end
            if(bvalid && bready) bvalid<=0;
            if(deliver) rvalid<=1;
            if(rvalid && rready) begin
                if(rlast) begin rvalid<=0; read_busy<=0; end
                else rcount<=next_count;
            end
            case(state)
                IDLE: begin
                    native_beat<=0;
                    if(write_queued) state<=WRITE_ADDR;
                    else if(read_queued) state<=READ_ADDR;
                end
                WRITE_ADDR: if(ui_awready) state<=WRITE_DATA;
                READ_ADDR: if(ui_arready) state<=READ_DATA;
                default: begin end
            endcase
            if(write_accept) begin
                if(ui_wlast!=(native_beat==ui_awlen)) write_error<=1;
                if(ui_wlast) begin state<=IDLE; write_queued<=0; bvalid<=1; end
                else native_beat<=native_beat+1'b1;
            end
            if(read_accept) begin
                if(ui_rlast!=(native_beat==ui_arlen)) read_error<=1;
                if(ui_rlast) begin state<=IDLE; read_queued<=0; deliver<=1; end
                else native_beat<=native_beat+1'b1;
            end
        end
    end
`ifdef SIM
    always @(posedge aclk) if(aresetn && ((bvalid && bresp!=0) || (rvalid && rresp!=0))) begin
        $display("FAIL AXI/native transaction length or alignment"); $finish;
    end
`endif
endmodule

`ifdef SIM
module stitch_ddr3_sim #(parameter CAM_W=640,CAM_H=480)(
    input wire resetn,output reg ddrphy_clkin,output wire calibrated,
    input wire [27:0] ui_awaddr,
    input wire [3:0] ui_awlen,
    input wire ui_awvalid,
    output wire ui_awready,
    input wire [255:0] ui_wdata,
    input wire [31:0] ui_wstrb,
    output wire ui_wready,
    output wire ui_wlast,
    input wire [27:0] ui_araddr,
    input wire [3:0] ui_arlen,
    input wire ui_arvalid,
    output wire ui_arready,
    output wire [255:0] ui_rdata,
    output wire ui_rvalid,
    output wire ui_rlast
);
    initial ddrphy_clkin=0;
    always #5 ddrphy_clkin=~ddrphy_clkin;
    localparam LINE_BEATS=(CAM_W+15)>>4;
    reg [255:0] memory [0:6*CAM_H*LINE_BEATS-1];
    function integer phys_index;
        input [27:0] word_address;
        begin phys_index=(word_address[22:20]*CAM_H+word_address[18:9])*LINE_BEATS+word_address[8:3]; end
    endfunction
    reg [7:0] startup,timer;
    reg native_write,native_read;
    reg [3:0] remaining;
    integer cursor,lane;
    reg [255:0] read_word;
    assign calibrated=&startup;
    assign ui_awready=!native_write && !native_read && timer[1:0]!=0;
    assign ui_arready=ui_awready;
    assign ui_wready=native_write && timer[1:0]!=1;
    assign ui_wlast=remaining==0;
    assign ui_rvalid=native_read && timer[1:0]!=2;
    assign ui_rlast=remaining==0;
    assign ui_rdata=read_word;
    always @(posedge ddrphy_clkin or negedge resetn) begin
        if(!resetn) begin {startup,timer,native_write,native_read,remaining,read_word}<=0; cursor<=0; end
        else begin
            startup<={startup[6:0],1'b1}; timer<=timer+1'b1;
            if(ui_awvalid && ui_awready) begin
                cursor<=phys_index(ui_awaddr); remaining<=ui_awlen; native_write<=1;
            end
            if(ui_wready) begin
                if(&ui_wstrb) memory[cursor]<=ui_wdata;
                else for(lane=0;lane<32;lane=lane+1)
                    if(ui_wstrb[lane]) memory[cursor][lane*8+:8]<=ui_wdata[lane*8+:8];
                cursor<=cursor+1; remaining<=remaining-1'b1; if(ui_wlast) native_write<=0;
            end
            if(ui_arvalid && ui_arready) begin
                cursor<=phys_index(ui_araddr); remaining<=ui_arlen; native_read<=1;
                read_word<=memory[phys_index(ui_araddr)];
            end
            if(ui_rvalid) begin
                cursor<=cursor+1; remaining<=remaining-1'b1;
                if(ui_rlast) native_read<=0; else read_word<=memory[cursor+1];
            end
        end
    end
endmodule
`endif
