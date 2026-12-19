//==============================================================================
// Module     : opt_ms7200_init
// Description: Lab-only MS7200 HDMI_IN1 (U13, SA=HIGH -> I2C 0xB2) controller
//              for MES-HDMI-BASE V1.1 (clk_ctrl domain, gated by OPT_CTRL_EN &&
//              OPT_HDMI_RX). Performs 0x0003=0x5A connect check, loads vendor
//              PHY/DVO init + verified 256-byte 720p60/1080p60 RGB444 EDID
//              (max TMDS 150 MHz, no 4K/297MHz), asserts HPD, and polls
//              0x209C..0x209F to lock/re-lock RXPLL on cable connect or mode
//              change. Strict Verilog-2001; zero runtime div/mod.
//==============================================================================
`timescale 1ns / 1ps

module opt_ms7200_init #(
    parameter integer CLK_FREQ = 50_000_000
) (
    input  wire       clk,
    input  wire       rst_n,
    output reg        scl,
    inout  wire       sda,

    output reg        ms7200_connected,
    output reg        ms7200_edid_done,
    output reg        ms7200_rx_locked,
    output reg  [1:0] ms7200_clk_sts
);

    // 100 kHz open-drain I2C (safe margin for 10K pull-ups R122/R123 on HD_SCL/HD_SDA).
    localparam integer Q_TICKS_INT   = (CLK_FREQ >= 400_000) ? (CLK_FREQ / 400_000) : 1;
    localparam integer BOOT_WAIT_INT = (CLK_FREQ >= 100)     ? (CLK_FREQ / 100)     : 4;
    localparam integer POLL_WAIT_INT = (CLK_FREQ >= 1000)    ? (CLK_FREQ / 1000)    : 8;
    localparam integer GAP_WAIT_INT  = (CLK_FREQ >= 100_000) ? (CLK_FREQ / 100_000) : 2;
    localparam [15:0]  Q_LAST        = (Q_TICKS_INT > 1) ? (Q_TICKS_INT - 1) : 0;
    localparam [23:0]  BOOT_WAIT     = BOOT_WAIT_INT;
    localparam [23:0]  POLL_WAIT     = POLL_WAIT_INT;
    localparam [23:0]  GAP_WAIT      = GAP_WAIT_INT;
    localparam [8:0]   INIT_LAST     = 9'd291;

    // -------------------------------------------------------------------------
    // Vendor MS7200 init ROM (0..29, 286..291) + verified 256-byte EDID (30..285)
    // EDID Block 0 (0x0D00..0x0D7F): E-EDID 1.3, Preferred 1280x720@60 (74.25 MHz),
    //   Secondary 1920x1080@60 (148.5 MHz), Established 640x480/800x600/1024x768,
    //   Range 50..62Hz / 30..70kHz / Max PCLK 150 MHz, Name "MES50HP-IN1", sum=0x00.
    // EDID Block 1 (0x0D80..0x0DFF): CEA-861 Rev3, Underscan=1, RGB444-only,
    //   VIC 4 (native 720p60) / VIC 16 (1080p60) / VIC 1 (480p60),
    //   HDMI VSDB Max TMDS 150 MHz (0x1E), DTD 720p60, sum=0x00.
    // -------------------------------------------------------------------------
    function [23:0] init_rom;
        input [8:0] idx;
        reg [8:0] edid_off9;
        reg [7:0] edid_off;
        reg [7:0] edid_val;
        begin
            edid_off9 = idx - 9'd30;
            edid_off  = edid_off9[7:0];
            edid_val  = 8'h00;
            case (edid_off)
                // Block 0 (0x0D00..0x0D7F)
                8'h00: edid_val = 8'h00; 8'h01: edid_val = 8'hFF; 8'h02: edid_val = 8'hFF; 8'h03: edid_val = 8'hFF;
                8'h04: edid_val = 8'hFF; 8'h05: edid_val = 8'hFF; 8'h06: edid_val = 8'hFF; 8'h07: edid_val = 8'h00;
                8'h08: edid_val = 8'h34; 8'h09: edid_val = 8'hB3; 8'h0A: edid_val = 8'h48; 8'h0B: edid_val = 8'h50;
                8'h0C: edid_val = 8'h01; 8'h0D: edid_val = 8'h00; 8'h0E: edid_val = 8'h00; 8'h0F: edid_val = 8'h00;
                8'h10: edid_val = 8'h01; 8'h11: edid_val = 8'h24; 8'h12: edid_val = 8'h01; 8'h13: edid_val = 8'h03;
                8'h14: edid_val = 8'h80; 8'h15: edid_val = 8'h35; 8'h16: edid_val = 8'h1E; 8'h17: edid_val = 8'h78;
                8'h18: edid_val = 8'h0A; 8'h19: edid_val = 8'hEE; 8'h1A: edid_val = 8'h91; 8'h1B: edid_val = 8'hA3;
                8'h1C: edid_val = 8'h54; 8'h1D: edid_val = 8'h4C; 8'h1E: edid_val = 8'h99; 8'h1F: edid_val = 8'h26;
                8'h20: edid_val = 8'h0F; 8'h21: edid_val = 8'h50; 8'h22: edid_val = 8'h54; 8'h23: edid_val = 8'h21;
                8'h24: edid_val = 8'h08; 8'h25: edid_val = 8'h00; 8'h26: edid_val = 8'h81; 8'h27: edid_val = 8'hC0;
                8'h28: edid_val = 8'h61; 8'h29: edid_val = 8'h40; 8'h2A: edid_val = 8'h45; 8'h2B: edid_val = 8'h40;
                8'h2C: edid_val = 8'h01; 8'h2D: edid_val = 8'h01; 8'h2E: edid_val = 8'h01; 8'h2F: edid_val = 8'h01;
                8'h30: edid_val = 8'h01; 8'h31: edid_val = 8'h01; 8'h32: edid_val = 8'h01; 8'h33: edid_val = 8'h01;
                8'h34: edid_val = 8'h01; 8'h35: edid_val = 8'h01;
                // DTD 1 (Preferred): 1280x720@60Hz (74.25 MHz)
                8'h36: edid_val = 8'h01; 8'h37: edid_val = 8'h1D; 8'h38: edid_val = 8'h00; 8'h39: edid_val = 8'h72;
                8'h3A: edid_val = 8'h51; 8'h3B: edid_val = 8'hD0; 8'h3C: edid_val = 8'h1E; 8'h3D: edid_val = 8'h20;
                8'h3E: edid_val = 8'h6E; 8'h3F: edid_val = 8'h28; 8'h40: edid_val = 8'h55; 8'h41: edid_val = 8'h00;
                8'h42: edid_val = 8'h13; 8'h43: edid_val = 8'h2B; 8'h44: edid_val = 8'h21; 8'h45: edid_val = 8'h00;
                8'h46: edid_val = 8'h00; 8'h47: edid_val = 8'h1E;
                // DTD 2: 1920x1080@60Hz (148.50 MHz)
                8'h48: edid_val = 8'h02; 8'h49: edid_val = 8'h3A; 8'h4A: edid_val = 8'h80; 8'h4B: edid_val = 8'h18;
                8'h4C: edid_val = 8'h71; 8'h4D: edid_val = 8'h38; 8'h4E: edid_val = 8'h2D; 8'h4F: edid_val = 8'h40;
                8'h50: edid_val = 8'h58; 8'h51: edid_val = 8'h2C; 8'h52: edid_val = 8'h45; 8'h53: edid_val = 8'h00;
                8'h54: edid_val = 8'h13; 8'h55: edid_val = 8'h2B; 8'h56: edid_val = 8'h21; 8'h57: edid_val = 8'h00;
                8'h58: edid_val = 8'h00; 8'h59: edid_val = 8'h1E;
                // Range limits (V=50..62Hz, H=30..70kHz, Max PCLK=150MHz)
                8'h5D: edid_val = 8'hFD; 8'h5F: edid_val = 8'h32; 8'h60: edid_val = 8'h3E; 8'h61: edid_val = 8'h1E;
                8'h62: edid_val = 8'h46; 8'h63: edid_val = 8'h0F; 8'h65: edid_val = 8'h0A; 8'h66: edid_val = 8'h20;
                8'h67: edid_val = 8'h20; 8'h68: edid_val = 8'h20; 8'h69: edid_val = 8'h20; 8'h6A: edid_val = 8'h20;
                8'h6B: edid_val = 8'h20;
                // Monitor name "MES50HP-IN1"
                8'h6F: edid_val = 8'hFC; 8'h71: edid_val = 8'h4D; 8'h72: edid_val = 8'h45; 8'h73: edid_val = 8'h53;
                8'h74: edid_val = 8'h35; 8'h75: edid_val = 8'h30; 8'h76: edid_val = 8'h48; 8'h77: edid_val = 8'h50;
                8'h78: edid_val = 8'h2D; 8'h79: edid_val = 8'h49; 8'h7A: edid_val = 8'h4E; 8'h7B: edid_val = 8'h31;
                8'h7C: edid_val = 8'h0A; 8'h7D: edid_val = 8'h20;
                // Extension count = 1, Block 0 checksum = 0x0B
                8'h7E: edid_val = 8'h01; 8'h7F: edid_val = 8'h0B;
                // Block 1 (0x0D80..0x0DFF): CEA-861 Rev3, Underscan=1 (0x81), RGB444-only, VIC 4/16/1, Max TMDS 150MHz
                8'h80: edid_val = 8'h02; 8'h81: edid_val = 8'h03; 8'h82: edid_val = 8'h10; 8'h83: edid_val = 8'h81;
                8'h84: edid_val = 8'h43; 8'h85: edid_val = 8'h84; 8'h86: edid_val = 8'h10; 8'h87: edid_val = 8'h01;
                8'h88: edid_val = 8'h67; 8'h89: edid_val = 8'h03; 8'h8A: edid_val = 8'h0C; 8'h8B: edid_val = 8'h00;
                8'h8C: edid_val = 8'h10; 8'h8D: edid_val = 8'h00; 8'h8E: edid_val = 8'h00; 8'h8F: edid_val = 8'h1E;
                // CEA DTD 1280x720@60Hz (74.25 MHz)
                8'h90: edid_val = 8'h01; 8'h91: edid_val = 8'h1D; 8'h92: edid_val = 8'h00; 8'h93: edid_val = 8'h72;
                8'h94: edid_val = 8'h51; 8'h95: edid_val = 8'hD0; 8'h96: edid_val = 8'h1E; 8'h97: edid_val = 8'h20;
                8'h98: edid_val = 8'h6E; 8'h99: edid_val = 8'h28; 8'h9A: edid_val = 8'h55; 8'h9B: edid_val = 8'h00;
                8'h9C: edid_val = 8'h13; 8'h9D: edid_val = 8'h2B; 8'h9E: edid_val = 8'h21; 8'h9F: edid_val = 8'h00;
                8'hA0: edid_val = 8'h00; 8'hA1: edid_val = 8'h1E;
                // Block 1 checksum = 0x97 (0xA2..0xFE are 0x00)
                8'hFF: edid_val = 8'h97;
                default: edid_val = 8'h00;
            endcase

            if ((idx >= 9'd30) && (idx <= 9'd285)) begin
                init_rom = {8'h0D, edid_off, edid_val};
            end else begin
                case (idx)
                    // Exact vendor MES-HDMI-BASE V1.1 ms7200_ctl.v pre-EDID sequence
                    9'd0  : init_rom = 24'h020402;
                    9'd1  : init_rom = 24'h020540;
                    9'd2  : init_rom = 24'h000401;
                    9'd3  : init_rom = 24'h000926;
                    9'd4  : init_rom = 24'h102E01;
                    9'd5  : init_rom = 24'h1025B0;
                    9'd6  : init_rom = 24'h102D83;
                    9'd7  : init_rom = 24'h100020;
                    9'd8  : init_rom = 24'h100F04;
                    9'd9  : init_rom = 24'h0003C3;
                    9'd10 : init_rom = 24'h103B02;
                    9'd11 : init_rom = 24'h00E100;
                    9'd12 : init_rom = 24'h00A808;
                    9'd13 : init_rom = 24'h000A00;
                    9'd14 : init_rom = 24'h001602;
                    9'd15 : init_rom = 24'h00E201;
                    9'd16 : init_rom = 24'h00C214;
                    9'd17 : init_rom = 24'h102DC7;
                    9'd18 : init_rom = 24'h100504;
                    9'd19 : init_rom = 24'h100314;
                    9'd20 : init_rom = 24'h100401;
                    9'd21 : init_rom = 24'h100060;
                    9'd22 : init_rom = 24'h102013;
                    9'd23 : init_rom = 24'h102104;
                    9'd24 : init_rom = 24'h102204;
                    9'd25 : init_rom = 24'h10230C;
                    9'd26 : init_rom = 24'h102B33;
                    9'd27 : init_rom = 24'h102C33;
                    9'd28 : init_rom = 24'h00F010;
                    9'd29 : init_rom = 24'h000C80;
                    // Post-EDID: release EDID to DDC + assert HPD (receiver ready)
                    9'd286: init_rom = 24'h000C00;
                    9'd287: init_rom = 24'h000A04;
                    9'd288: init_rom = 24'h20000F;
                    9'd289: init_rom = 24'h200100;
                    9'd290: init_rom = 24'h200200;
                    9'd291: init_rom = 24'h200301;
                    default: init_rom = 24'h000000;
                endcase
            end
        end
    endfunction

    function [23:0] seting_rom;
        input [2:0] step;
        begin
            case (step)
                3'd0: seting_rom = 24'h101001; // RXPLL auto-cal trigger
                3'd1: seting_rom = 24'h102400; // PI reset
                3'd2: seting_rom = 24'h020000; // CDR reset
                3'd3: seting_rom = 24'h102470; // PI normal
                3'd4: seting_rom = 24'h020007; // CDR normal
                3'd5: seting_rom = 24'h021501; // TMDS FIFO reset
                default: seting_rom = 24'h021500; // TMDS FIFO normal
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // Open-drain I2C master (16-bit subaddr low-byte first; supports Write & Read)
    // -------------------------------------------------------------------------
    localparam [3:0]
        I2C_IDLE    = 4'd0,
        I2C_START   = 4'd1,
        I2C_TX_BIT  = 4'd2,
        I2C_TX_ACK  = 4'd3,
        I2C_RESTART = 4'd4,
        I2C_RX_BIT  = 4'd5,
        I2C_RX_NACK = 4'd6,
        I2C_STOP    = 4'd7;

    reg [3:0]  i2c_st;
    reg [15:0] i2c_div;
    reg [1:0]  i2c_ph;
    reg [2:0]  i2c_bit;
    reg [2:0]  i2c_byte;
    reg [7:0]  i2c_sh;
    reg [7:0]  i2c_rx;
    reg        i2c_is_rd;
    reg [15:0] i2c_addr;
    reg [7:0]  i2c_wdata;
    reg        i2c_ack_ok;
    reg        i2c_done;
    reg        sda_low;

    assign sda = sda_low ? 1'b0 : 1'bz;
    wire sda_in = sda;

    reg        req_start;
    reg        req_is_rd;
    reg [15:0] req_addr;
    reg [7:0]  req_wdata;

    wire i2c_tick = (i2c_div == 16'd0);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            i2c_st     <= I2C_IDLE;
            i2c_div    <= 16'd0;
            i2c_ph     <= 2'd0;
            i2c_bit    <= 3'd0;
            i2c_byte   <= 3'd0;
            i2c_sh     <= 8'd0;
            i2c_rx     <= 8'd0;
            i2c_is_rd  <= 1'b0;
            i2c_addr   <= 16'd0;
            i2c_wdata  <= 8'd0;
            i2c_ack_ok <= 1'b0;
            i2c_done   <= 1'b0;
            scl        <= 1'b1;
            sda_low    <= 1'b0;
        end else begin
            i2c_done <= 1'b0;
            if (i2c_st == I2C_IDLE) begin
                scl     <= 1'b1;
                sda_low <= 1'b0;
                if (req_start) begin
                    i2c_st     <= I2C_START;
                    i2c_div    <= Q_LAST;
                    i2c_ph     <= 2'd0;
                    i2c_is_rd  <= req_is_rd;
                    i2c_addr   <= req_addr;
                    i2c_wdata  <= req_wdata;
                    i2c_byte   <= 3'd0;
                    i2c_sh     <= 8'hB2; // HDMI_IN1 MS7200 (SA=HIGH) write address
                    i2c_ack_ok <= 1'b1;
                end
            end else if (!i2c_tick) begin
                i2c_div <= i2c_div - 16'd1;
            end else begin
                i2c_div <= Q_LAST;
                i2c_ph  <= i2c_ph + 2'd1;

                case (i2c_st)
                    I2C_START: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b1; sda_low <= 1'b0; end
                            2'd1: begin scl <= 1'b1; sda_low <= 1'b1; end
                            2'd2: begin scl <= 1'b1; sda_low <= 1'b1; end
                            default: begin
                                scl     <= 1'b0;
                                sda_low <= 1'b1;
                                i2c_bit <= 3'd7;
                                i2c_st  <= I2C_TX_BIT;
                            end
                        endcase
                    end

                    I2C_RESTART: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= 1'b0; end
                            2'd1: begin scl <= 1'b1; sda_low <= 1'b0; end
                            2'd2: begin scl <= 1'b1; sda_low <= 1'b1; end
                            default: begin
                                scl     <= 1'b0;
                                sda_low <= 1'b1;
                                i2c_bit <= 3'd7;
                                i2c_st  <= I2C_TX_BIT;
                            end
                        endcase
                    end

                    I2C_TX_BIT: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= !i2c_sh[7]; end
                            2'd1: begin scl <= 1'b1; end
                            2'd2: begin scl <= 1'b1; end
                            default: begin
                                scl    <= 1'b0;
                                i2c_sh <= {i2c_sh[6:0], 1'b0};
                                if (i2c_bit == 3'd0)
                                    i2c_st <= I2C_TX_ACK;
                                else
                                    i2c_bit <= i2c_bit - 3'd1;
                            end
                        endcase
                    end

                    I2C_TX_ACK: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= 1'b0; end
                            2'd1: begin scl <= 1'b1; end
                            2'd2: begin
                                scl <= 1'b1;
                                if (sda_in)
                                    i2c_ack_ok <= 1'b0;
                            end
                            default: begin
                                scl <= 1'b0;
                                case (i2c_byte)
                                    3'd0: begin
                                        // Low byte of 16-bit MS7200 register address first
                                        i2c_byte <= 3'd1;
                                        i2c_sh   <= i2c_addr[7:0];
                                        i2c_bit  <= 3'd7;
                                        i2c_st   <= I2C_TX_BIT;
                                    end
                                    3'd1: begin
                                        // High byte of 16-bit MS7200 register address second
                                        i2c_byte <= 3'd2;
                                        i2c_sh   <= i2c_addr[15:8];
                                        i2c_bit  <= 3'd7;
                                        i2c_st   <= I2C_TX_BIT;
                                    end
                                    3'd2: begin
                                        if (i2c_is_rd) begin
                                            i2c_byte <= 3'd3;
                                            i2c_sh   <= 8'hB3; // Read address
                                            i2c_st   <= I2C_RESTART;
                                        end else begin
                                            i2c_byte <= 3'd3;
                                            i2c_sh   <= i2c_wdata;
                                            i2c_bit  <= 3'd7;
                                            i2c_st   <= I2C_TX_BIT;
                                        end
                                    end
                                    default: begin
                                        if (i2c_is_rd) begin
                                            i2c_bit <= 3'd7;
                                            i2c_rx  <= 8'd0;
                                            i2c_st  <= I2C_RX_BIT;
                                        end else begin
                                            i2c_st <= I2C_STOP;
                                        end
                                    end
                                endcase
                            end
                        endcase
                    end

                    I2C_RX_BIT: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= 1'b0; end
                            2'd1: begin scl <= 1'b1; end
                            2'd2: begin
                                scl    <= 1'b1;
                                i2c_rx <= {i2c_rx[6:0], sda_in};
                            end
                            default: begin
                                scl <= 1'b0;
                                if (i2c_bit == 3'd0)
                                    i2c_st <= I2C_RX_NACK;
                                else
                                    i2c_bit <= i2c_bit - 3'd1;
                            end
                        endcase
                    end

                    I2C_RX_NACK: begin
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= 1'b0; end // NACK = SDA high
                            2'd1: begin scl <= 1'b1; end
                            2'd2: begin scl <= 1'b1; end
                            default: begin
                                scl    <= 1'b0;
                                i2c_st <= I2C_STOP;
                            end
                        endcase
                    end

                    default: begin // I2C_STOP
                        case (i2c_ph)
                            2'd0: begin scl <= 1'b0; sda_low <= 1'b1; end
                            2'd1: begin scl <= 1'b1; sda_low <= 1'b1; end
                            2'd2: begin scl <= 1'b1; sda_low <= 1'b0; end
                            default: begin
                                scl      <= 1'b1;
                                sda_low  <= 1'b0;
                                i2c_done <= 1'b1;
                                i2c_st   <= I2C_IDLE;
                            end
                        endcase
                    end
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------
    // MS7200 Sequencer: Boot Wait -> Connect (0x0003=0x5A) -> Init+EDID -> Poll -> Lock
    // -------------------------------------------------------------------------
    localparam [2:0]
        SEQ_BOOT     = 3'd0,
        SEQ_CONN_WR  = 3'd1,
        SEQ_CONN_RD  = 3'd2,
        SEQ_INIT     = 3'd3,
        SEQ_POLL_GAP = 3'd4,
        SEQ_STA_RD   = 3'd5,
        SEQ_SETING   = 3'd6;

    reg [2:0]  seq_st;
    reg [23:0] wait_cnt;
    reg        tx_inflight;
    reg [8:0]  init_idx;
    reg [1:0]  sta_idx;
    reg [2:0]  set_idx;
    reg [1:0]  cur_clk_sts;
    reg [1:0]  unlock_streak;

    wire [23:0] rom_word = init_rom(init_idx);
    wire [23:0] set_word = seting_rom(set_idx);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seq_st           <= SEQ_BOOT;
            wait_cnt         <= BOOT_WAIT;
            tx_inflight      <= 1'b0;
            req_start        <= 1'b0;
            req_is_rd        <= 1'b0;
            req_addr         <= 16'd0;
            req_wdata        <= 8'd0;
            init_idx         <= 9'd0;
            sta_idx          <= 2'd0;
            set_idx          <= 3'd0;
            cur_clk_sts      <= 2'd0;
            unlock_streak    <= 2'd0;
            ms7200_connected <= 1'b0;
            ms7200_edid_done <= 1'b0;
            ms7200_rx_locked <= 1'b0;
            ms7200_clk_sts   <= 2'd0;
        end else begin
            req_start <= 1'b0;

            if (wait_cnt != 24'd0) begin
                wait_cnt <= wait_cnt - 24'd1;
            end else if (!tx_inflight) begin
                case (seq_st)
                    SEQ_BOOT: begin
                        seq_st <= SEQ_CONN_WR;
                    end

                    SEQ_CONN_WR: begin
                        req_start   <= 1'b1;
                        req_is_rd   <= 1'b0;
                        req_addr    <= 16'h0003;
                        req_wdata   <= 8'h5A;
                        tx_inflight <= 1'b1;
                    end

                    SEQ_CONN_RD: begin
                        req_start   <= 1'b1;
                        req_is_rd   <= 1'b1;
                        req_addr    <= 16'h0003;
                        req_wdata   <= 8'h00;
                        tx_inflight <= 1'b1;
                    end

                    SEQ_INIT: begin
                        req_start   <= 1'b1;
                        req_is_rd   <= 1'b0;
                        req_addr    <= rom_word[23:8];
                        req_wdata   <= rom_word[7:0];
                        tx_inflight <= 1'b1;
                    end

                    SEQ_POLL_GAP: begin
                        sta_idx <= 2'd0;
                        seq_st  <= SEQ_STA_RD;
                    end

                    SEQ_STA_RD: begin
                        req_start   <= 1'b1;
                        req_is_rd   <= 1'b1;
                        req_addr    <= 16'h209C + {14'd0, sta_idx};
                        req_wdata   <= 8'h00;
                        tx_inflight <= 1'b1;
                    end

                    SEQ_SETING: begin
                        req_start   <= 1'b1;
                        req_is_rd   <= 1'b0;
                        req_addr    <= set_word[23:8];
                        req_wdata   <= set_word[7:0];
                        tx_inflight <= 1'b1;
                    end

                    default: seq_st <= SEQ_BOOT;
                endcase
            end else if (i2c_done) begin
                tx_inflight <= 1'b0;
                wait_cnt    <= GAP_WAIT;

                case (seq_st)
                    SEQ_CONN_WR: begin
                        if (i2c_ack_ok)
                            seq_st <= SEQ_CONN_RD;
                        else
                            wait_cnt <= POLL_WAIT;
                    end

                    SEQ_CONN_RD: begin
                        if (i2c_ack_ok && (i2c_rx == 8'h5A)) begin
                            ms7200_connected <= 1'b1;
                            init_idx         <= 9'd0;
                            seq_st           <= SEQ_INIT;
                        end else begin
                            seq_st   <= SEQ_CONN_WR;
                            wait_cnt <= POLL_WAIT;
                        end
                    end

                    SEQ_INIT: begin
                        if (i2c_ack_ok) begin
                            if (init_idx == INIT_LAST) begin
                                ms7200_edid_done <= 1'b1;
                                wait_cnt         <= POLL_WAIT;
                                seq_st           <= SEQ_POLL_GAP;
                            end else begin
                                init_idx <= init_idx + 9'd1;
                            end
                        end else begin
                            wait_cnt <= POLL_WAIT;
                        end
                    end

                    SEQ_STA_RD: begin
                        if (!i2c_ack_ok) begin
                            wait_cnt <= POLL_WAIT;
                            seq_st   <= SEQ_POLL_GAP;
                        end else begin
                            if (sta_idx == 2'd2)
                                cur_clk_sts <= i2c_rx[1:0];
                            if (sta_idx == 2'd3) begin
                                ms7200_clk_sts <= cur_clk_sts;
                                // 0x209E[1]=1 indicates a valid TMDS input clock (both 2'b10 and 2'b11).
                                if (cur_clk_sts[1]) begin
                                    unlock_streak <= 2'd0;
                                    if (!ms7200_rx_locked) begin
                                        set_idx <= 3'd0;
                                        seq_st  <= SEQ_SETING;
                                    end else begin
                                        wait_cnt <= POLL_WAIT;
                                        seq_st   <= SEQ_POLL_GAP;
                                    end
                                end else begin
                                    if (unlock_streak == 2'd1)
                                        ms7200_rx_locked <= 1'b0;
                                    else
                                        unlock_streak <= unlock_streak + 2'd1;
                                    wait_cnt <= POLL_WAIT;
                                    seq_st   <= SEQ_POLL_GAP;
                                end
                            end else begin
                                sta_idx <= sta_idx + 2'd1;
                            end
                        end
                    end

                    SEQ_SETING: begin
                        if (i2c_ack_ok) begin
                            if (set_idx == 3'd6) begin
                                ms7200_rx_locked <= 1'b1;
                                unlock_streak    <= 2'd0;
                                wait_cnt         <= POLL_WAIT;
                                seq_st           <= SEQ_POLL_GAP;
                            end else begin
                                set_idx <= set_idx + 3'd1;
                            end
                        end else begin
                            wait_cnt <= POLL_WAIT;
                            seq_st   <= SEQ_POLL_GAP;
                        end
                    end

                    default: seq_st <= SEQ_POLL_GAP;
                endcase
            end
        end
    end

endmodule
