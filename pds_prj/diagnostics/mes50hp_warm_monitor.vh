// Supplier fixture runs in ps. Observe the native controller pins and both x16 packages.
// The epoch mask changes the data stored at the same addresses after recalibration.
integer warm_epoch=0;
integer boot_writes,boot_reads;
reg use_warm_data=0;
always @(posedge dfi_init_complete) use_warm_data<=warm_epoch!=0;
wire [255:0] epoch_mask={256{use_warm_data}};
always @(posedge u_ddr.core_clk) if(ddr_rstn && dfi_init_complete===1'b1) begin
    if(u_ddr.axi_awvalid && u_ddr.axi_awready)
        $display("BUS %0d AW %h %h",warm_epoch,u_ddr.axi_awaddr,u_ddr.axi_awlen);
    if(u_ddr.axi_wready)
        $display("BUS %0d W %h %h",warm_epoch,u_ddr.I_ipsxb_ddr_top.axi_wdata,u_ddr.axi_wstrb);
    if(u_ddr.axi_arvalid && u_ddr.axi_arready)
        $display("BUS %0d AR %h %h",warm_epoch,u_ddr.axi_araddr,u_ddr.axi_arlen);
    if(u_ddr.axi_rvalid)
        $display("BUS %0d R %h %b",warm_epoch,u_ddr.I_ipsxb_ddr_top.axi_rdata,u_ddr.I_ipsxb_ddr_top.axi_rlast);
end

// Command decoding uses only external memory pins. Timing limits come from the
// supplier's selected component parameters, with no access to its refresh state.
initial $display("PIN_LIMITS ref_min_ps=%0d ref_max_ps=%0d txpr_ps=%0d",TRFC_MIN,TRFC_MAX,TXPR);
genvar chip;
generate for(chip=0;chip<2;chip=chip+1) begin : warm_pins
    wire rst=i_mem[chip].mem_core.rst_n;
    wire ck=i_mem[chip].mem_core.ck;
    wire cke=i_mem[chip].mem_core.cke;
    wire [3:0] cmd={i_mem[chip].mem_core.cs_n,i_mem[chip].mem_core.ras_n,
                    i_mem[chip].mem_core.cas_n,i_mem[chip].mem_core.we_n};
    reg seen_reset=0,last_cke=0;
    integer refreshes=0;
    // These observations diagnose supplier messages separately from the
    // independent package-pin assertions and native readback scoreboard.
    always @(rst) if(warm_epoch!=0)
        $display("MEM_STATE chip=%0d ps=%0d reset_n=%b cke=%b last_ref_ps=%0d pending_high=%h pending_low=%h",
                 chip,$time,rst,cke,i_mem[chip].mem_core.tm_refresh,
                 i_mem[chip].mem_core.check_write_dqs_high,i_mem[chip].mem_core.check_write_dqs_low);
    always @(i_mem[chip].mem_core.check_write_dqs_low) if(seen_reset && rst && !cke)
        $display("MEM_DQS_LOW chip=%0d ps=%0d flags=%h",chip,$time,i_mem[chip].mem_core.check_write_dqs_low);
    always @(negedge rst) if(warm_epoch!=0) begin
        seen_reset=1; refreshes=0;
        $display("PIN %0d %0d RESET_LOW",chip,$time);
    end
    always @(posedge rst) if(seen_reset) $display("PIN %0d %0d RESET_HIGH",chip,$time);
    always @(posedge ck) begin
        if(!rst) last_cke=0;
        else if(seen_reset) begin
            if(cke && !last_cke) $display("PIN %0d %0d CKE_HIGH",chip,$time);
            if(cke && last_cke) begin
                case(cmd)
                    4'b0000: $display("PIN %0d %0d MRS %0d",chip,$time,i_mem[chip].mem_core.ba);
                    4'b0001: begin refreshes=refreshes+1; $display("PIN %0d %0d REF",chip,$time); end
                    4'b0110: $display("PIN %0d %0d ZQ",chip,$time);
                    default: begin end
                endcase
            end
            last_cke=cke;
        end
    end
end endgenerate

task run_warm_reset;
    begin
        wait(returned_reads>=64 && known_reads==returned_reads && accepted_writes>=4);
        if($test$plusargs("WARM_READ")) begin
            @(posedge u_ddr.core_clk);
            while(!u_ddr.axi_rvalid) @(posedge u_ddr.core_clk);
            $display("INTERRUPT READ ps=%0d",$time);
        end else begin
            @(posedge u_ddr.core_clk);
            while(!(u_ddr.axi_awvalid && u_ddr.axi_awready)) @(posedge u_ddr.core_clk);
            $display("INTERRUPT WRITE ps=%0d",$time);
        end
        #1733;
        if(bist_failed) begin $display("DDR_VENDOR_FAIL cold BIST"); $finish; end
        boot_writes=accepted_writes;boot_reads=returned_reads;
        warm_epoch=1;ddr_rstn=0;
        #2000000;
        if(dfi_init_complete!==0 || u_ddr.resetn!==0) begin $display("DDR_VENDOR_FAIL KEY4 reset");$finish;end
        ddr_rstn=1;
        @(posedge dfi_init_complete);
        wait(warm_pins[0].refreshes>=2 && warm_pins[1].refreshes>=2 && returned_reads-boot_reads>=64);
        repeat(8) @(posedge u_ddr.core_clk);
        if(bist_failed || known_reads!=returned_reads || accepted_writes-boot_writes<4) begin
            $display("DDR_VENDOR_FAIL warm BIST");$finish;
        end
        $display("DDR_VENDOR_PASS writes=%0d reads=%0d known=%0d",accepted_writes,returned_reads,known_reads);
        $finish;
    end
endtask
