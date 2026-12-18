`timescale 1ns/1ps
module tb_uart_calibration;
    localparam W=1024, H=480, N=W*H;
`ifdef FAST_SIM
    localparam CHECK_ROWS=64, CHECK_N=W*CHECK_ROWS, SIM_BAUD=2500000, BIT_NS=400;
`else
    localparam CHECK_ROWS=H, CHECK_N=N, SIM_BAUD=115200, BIT_NS=8681;
`endif
    reg ctrl=0, video=0, reset_n=0, serial_rx=1, sof=0, active=0;
    always #10 ctrl=~ctrl;
    always #10.163 video=~video;
    reg [10:0] x=0;
    reg [9:0] y=0;
    wire [27:0] h[0:17];
    wire [10:0] first_x,last_x;
    wire updated, geometry_changed;
    integer changes=0;
    always @(negedge video) if(geometry_changed) changes=changes+1;
    task check_changes;
        input integer expected;
        begin
            if(changes!==expected) begin
                $display("tb_uart_calibration FAIL geometry changes=%0d expected=%0d",changes,expected);
                $finish;
            end
        end
    endtask
    calib_param_reg #(.BAUD_RATE(SIM_BAUD)) calibration(.clk_ctrl(ctrl),.rst_ctrl_n(reset_n),.clk_vout(video),.rst_vout_n(reset_n),
        .uart_rx(serial_rx),.scan_frame_sof(sof),.preset_toggle(1'b0),.auto_commit(1'b0),.auto_words(560'd0),.auto_preempt(),.geometry_changed(geometry_changed),.param_updated_led(updated),.ov_x_start(first_x),.ov_x_end(last_x),
        .h_l_00(h[0]),.h_l_01(h[1]),.h_l_02(h[2]),.h_l_10(h[3]),.h_l_11(h[4]),.h_l_12(h[5]),
        .h_l_20(h[6]),.h_l_21(h[7]),.h_l_22(h[8]),.h_r_00(h[9]),.h_r_01(h[10]),.h_r_02(h[11]),
        .h_r_10(h[12]),.h_r_11(h[13]),.h_r_12(h[14]),.h_r_20(h[15]),.h_r_21(h[16]),.h_r_22(h[17]),
        .opt_cmd_valid(1'b0),.opt_cmd_addr(8'd0),.opt_cmd_data(28'd0),.opt_fifo_full());
    wire lv,rv,valid,inside_pano;
    wire [10:0] ox;
    wire [9:0] oy;
    wire signed [15:0] ul,vl,ur,vr;
    warp_coord_gen warp(.clk_vout(video),.rst_vout_n(reset_n),.view_mode(2'd0),
        .scan_vsync(sof),.scan_hsync(1'b0),.scan_de(active),.scan_x({1'b0,x}),.scan_y({2'b0,y}),
        .scan_in_pano(active),.scan_pano_x(x),.scan_pano_y(y),
        .h_l_00(h[0]),.h_l_01(h[1]),.h_l_02(h[2]),.h_l_10(h[3]),.h_l_11(h[4]),.h_l_12(h[5]),
        .h_l_20(h[6]),.h_l_21(h[7]),.h_l_22(h[8]),.h_r_00(h[9]),.h_r_01(h[10]),.h_r_02(h[11]),
        .h_r_10(h[12]),.h_r_11(h[13]),.h_r_12(h[14]),.h_r_20(h[15]),.h_r_21(h[16]),.h_r_22(h[17]),
        .coord_u_l(ul),.coord_v_l(vl),.coord_valid_l(lv),.coord_u_r(ur),.coord_v_r(vr),.coord_valid_r(rv),
        .coord_de(valid),.coord_in_pano(inside_pano),.coord_pano_x(ox),.coord_pano_y(oy),
        .coord_vsync(),.coord_hsync(),.coord_x(),.coord_y());

    reg [7:0] stream[0:167];
    reg [27:0] refs[0:19], defaults[0:19];
    reg [61:0] coords[0:N-1];
    reg [27:0] observed,wanted;
    wire [61:0] sample={lv,rv,ul[14:0],vl[14:0],ur[14:0],vr[14:0]};
    integer n=0,left_hits=0,right_hits=0,commits=0;
    always @(negedge video) if(reset_n && valid) begin
        if(inside_pano!==1'b1 || oy!==n/W || ox!==n%W || n>=N || sample!==coords[n] ||
                {ul[15],vl[15],ur[15],vr[15]}!==4'd0) begin
            $display("tb_uart_calibration FAIL mapping index=%0d xy=%0d,%0d expected=%h got=%h",n,ox,oy,coords[n],sample);
            $finish;
        end
        n=n+1; left_hits=left_hits+lv; right_hits=right_hits+rv;
    end
    always @(posedge updated) if(reset_n) commits=commits+1;

    task byte_8n1;
        input [7:0] value;
        integer bit_index;
        begin
            serial_rx=0; #(BIT_NS);
            for(bit_index=0;bit_index<8;bit_index=bit_index+1) begin
                serial_rx=value[bit_index]; #(BIT_NS);
            end
            serial_rx=1; #(BIT_NS);
        end
    endtask
    task packet;
        input [7:0] addr;
        input [31:0] value;
        input corrupt;
        begin
            byte_8n1(8'haa); byte_8n1(8'h55); byte_8n1(addr); byte_8n1(value[31:24]);
            byte_8n1(value[23:16]); byte_8n1(value[15:8]); byte_8n1(value[7:0]);
            byte_8n1(8'hff^addr^value[31:24]^value[23:16]^value[15:8]^value[7:0]^corrupt);
        end
    endtask
    task frame_boundary;
        begin
            @(negedge video); sof=1; @(negedge video); sof=0;
            repeat(12) @(negedge video);
        end
    endtask
    task check_registers;
        input new_values;
        integer k;
        begin
            for(k=0;k<20;k=k+1) begin
                if(k==18) observed=first_x;
                else if(k==19) observed=last_x;
                else observed=h[k];
                wanted=new_values ? refs[k] : defaults[k];
                if(observed!==wanted || (new_values && calibration.staging[k]!==wanted)) begin
                    $display("tb_uart_calibration FAIL register=%0d committed=%b expected=%h got=%h",k,new_values,wanted,observed);
                    $finish;
                end
            end
        end
    endtask
    integer fd,count,i,row,col;
    initial begin
        $readmemh("flow_registers.hex",refs);
        $readmemh("flow_coords.hex",coords);
        fd=$fopen("flow_uart.bin","rb");
        if(fd==0) begin $display("tb_uart_calibration FAIL missing serial file"); $finish; end
        count=$fread(stream,fd);
        if(count!=168 || $fgetc(fd)!=-1) begin $display("tb_uart_calibration FAIL serial file length"); $finish; end
        $fclose(fd);
        for(i=0;i<20;i=i+1) defaults[i]=0;
        defaults[0]=65536; defaults[4]=65536; defaults[8]=65536;
        defaults[9]=65536; defaults[13]=65536; defaults[17]=65536;
        defaults[11]=28'he800000; defaults[18]=384; defaults[19]=639;
        repeat(8) @(negedge ctrl); reset_n=1; repeat(12) @(negedge video);
        check_registers(0);
        // A valid, but altered, coefficient packet must fail the independent JSON comparison.
        if($test$plusargs("BAD_UART_VALUE")) begin stream[78]=stream[78]^1; stream[79]=stream[79]^1; end
        for(i=0;i<167;i=i+1) byte_8n1(stream[i]);
        byte_8n1(stream[167]^1);
        frame_boundary; check_registers(0); check_changes(0);
        if(updated!==0) begin $display("tb_uart_calibration FAIL bad commit CRC"); $finish; end
        for(i=160;i<168;i=i+1) byte_8n1(stream[i]);
        repeat(30) @(negedge video); check_registers(0);
        frame_boundary; check_registers(1);
        check_changes(1);
        if(updated!==1 || commits!=1) begin $display("tb_uart_calibration FAIL commit count=%0d",commits); $finish; end
        for(row=0;row<CHECK_ROWS;row=row+1) begin
            for(col=0;col<W;col=col+1) begin
                @(negedge video); active=1; x=col; y=row;
            end
            @(negedge video); active=0;
        end
        repeat(24) @(negedge video);
        if(n!=CHECK_N || left_hits==0 || right_hits==0) begin $display("tb_uart_calibration FAIL raster coverage"); $finish; end
        packet(1,32'h321,0); packet(2,32'hbad,1);
        #1100000;
        check_registers(1);
        packet(3,32'h987,0); check_registers(1); packet(255,0,0);
        frame_boundary; check_registers(1);
        check_changes(1);
        packet(3,32'h456,0); packet(255,0,0);
        frame_boundary; refs[3]=28'h456; check_registers(1); check_changes(2);
        packet(5,32'habcd,0); packet(16,32'hcdef,0); packet(255,0,0);
        frame_boundary; refs[5]=28'habcd; refs[9]=28'hcdef; check_registers(1); check_changes(3);
        packet(255,0,0);
        for(i=0;i<63;i=i+1) packet(1,i,0);
        if(calibration.full!==1) begin $display("tb_uart_calibration FAIL FIFO full stimulus"); $finish; end
        packet(2,32'hf00,0); packet(255,0,0);
        frame_boundary; repeat(100) @(negedge video); check_registers(1); check_changes(3);
        packet(2,32'h789,0); packet(255,0,0);
        frame_boundary; refs[2]=28'h789; check_registers(1); check_changes(4);
        packet(2,32'h789,0); packet(255,0,0);
        frame_boundary; check_registers(1); check_changes(4);
        $display("tb_uart_calibration PASS bytes=168 registers=20 bad_crc_rejected=1 idle_and_full_rollback=1 clean_partial=1 pixels=%0d valid_l=%0d valid_r=%0d",n,left_hits,right_hits);
        $finish;
    end
    initial begin #100000000; $display("tb_uart_calibration FAIL timeout count=%0d",n); $finish; end
endmodule
