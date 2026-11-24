// dvp_rx_channel | PGL50H stereo stitching
`timescale 1ns / 1ps
`include "stitch_params.vh"

module dvp_rx_channel #(
    parameter [9:0] CAM_W       = `DEF_CAM_W,
    parameter [9:0] CAM_H       = `DEF_CAM_H,
    parameter [3:0] SKIP_FRAMES = 4'd8
) (
    input  wire        cam_pclk,
    input  wire        rst_cam_n,
    input  wire        cam_init_done,

    input  wire        cam_vsync,
    input  wire        cam_href,
    input  wire [7:0]  cam_data,

    output reg         rx_pix_valid,
    output reg  [15:0] rx_pix_rgb565,
    output reg  [9:0]  rx_pix_col,
    output reg  [9:0]  rx_pix_row,
    output reg         rx_frame_sof,
    output reg         rx_frame_eof,
    output wire        rx_drop_err,
    output reg         frame_vsync
);

    reg [1:0] init_sync;
    reg vs_d, href_d, accepting, half_byte, malformed;
    // During HREF the VSYNC pin is at its inactive level on either sensor revision.
    // Before the first active line both edges of a single blanking pulse count once.
    reg have_active, active_vsync, first_boundary;
    wire frame_start = !cam_href && (cam_vsync != vs_d) &&
                       (have_active ? cam_vsync != active_vsync : !first_boundary);
    reg [7:0] high_byte;
    reg [3:0] skipped, drop_hold;
    reg [10:0] col, row_idx;
    reg [20:0] count;
    localparam integer FRAME_PIXELS = CAM_W * CAM_H;
    assign rx_drop_err = |drop_hold;
    always @(posedge cam_pclk or negedge rst_cam_n) begin
        if (!rst_cam_n) begin
            init_sync <= 0;
            {have_active,active_vsync,first_boundary,frame_vsync} <= 0;
            vs_d <= 0;
            href_d <= 0;
            accepting <= 0;
            skipped <= 0;
            drop_hold <= 0;
            {rx_pix_valid,rx_frame_sof,rx_frame_eof,rx_pix_rgb565,rx_pix_col,rx_pix_row} <= 0;
            {high_byte,half_byte,col,row_idx,count,malformed} <= 0;
        end else begin
            init_sync <= {init_sync[0],cam_init_done};
            vs_d <= cam_vsync;
            href_d <= cam_href;
            rx_pix_valid <= 0;
            rx_frame_sof <= 0;
            rx_frame_eof <= 0;
            if (drop_hold != 0) drop_hold <= drop_hold-1'b1;
            // Register the normalized level before the control-domain synchronizer.
            frame_vsync <= init_sync[1] && have_active && !cam_href && cam_vsync != active_vsync;
            if (cam_href) begin
                active_vsync <= cam_vsync;
                have_active <= 1;
            end
            if (!init_sync[1]) begin
                {have_active,first_boundary,accepting,skipped,drop_hold} <= 0;
                {col,row_idx,count,half_byte,malformed} <= 0;
            end else if (frame_start) begin
                first_boundary <= 1;
                // EOF certifies the previous frame. SOF belongs to the following frame.
                if (accepting) begin
                    if (count == FRAME_PIXELS && !malformed && !half_byte &&
                        (row_idx == CAM_H || (href_d && row_idx == CAM_H-1 && col == CAM_W)))
                        rx_frame_eof <= 1;
                    else drop_hold <= 4'd15;
                end
                accepting <= skipped == SKIP_FRAMES;
                rx_frame_sof <= skipped == SKIP_FRAMES;
                if (skipped != SKIP_FRAMES) skipped <= skipped+1'b1;
                {col,row_idx,count,half_byte,malformed} <= 0;
            end else if (!have_active && cam_href && !first_boundary && SKIP_FRAMES != 0) begin
                // Configuration finished during the first visible frame. Skip its remainder.
                skipped <= 1;
            end else if (accepting && cam_href) begin
                half_byte <= !half_byte;
                if (!half_byte) high_byte <= cam_data;
                else begin
                    if (row_idx < CAM_H && col < CAM_W) begin
                        rx_pix_rgb565 <= {high_byte,cam_data};
                        rx_pix_col <= col[9:0];
                        rx_pix_row <= row_idx[9:0];
                        rx_pix_valid <= 1;
                    end else malformed <= 1;
                    if (!(&col)) col <= col+1'b1;
                    if (!(&count)) count <= count+1'b1;
                end
            end else if (accepting && href_d && !cam_href) begin
                if (col != CAM_W || half_byte) malformed <= 1;
                half_byte <= 0;
                col <= 0;
                if (!(&row_idx)) row_idx <= row_idx+1'b1;
            end
        end
    end
endmodule
