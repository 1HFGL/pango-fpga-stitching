// Passive probe in the supplier's dual-x16 DDR fixture. All times are ps.
generate if (1) begin : trfc
    wire key4_n = ddr_rstn;
    wire calibrated = dfi_init_complete;
    wire rst_n = mem_rst_n;
    wire cke = mem_cke;
    wire [3:0] cmd_pins = {mem_cs_n,mem_ras_n,mem_cas_n,mem_we_n};
    wire ck0 = i_mem[0].mem_core.diff_ck;
    wire ck1 = i_mem[1].mem_core.diff_ck;
    wire latched0 = i_mem[0].mem_core.er_trfc_max;
    wire latched1 = i_mem[1].mem_core.er_trfc_max;
    wire [63:0] last_ref0 = i_mem[0].mem_core.tm_refresh;
    wire [63:0] last_ref1 = i_mem[1].mem_core.tm_refresh;
    wire self_refresh = i_mem[0].mem_core.in_self_refresh;
    wire check_disabled = i_mem[0].mem_core.disable_trfc_max;
    wire strict_timing = i_mem[0].mem_core.check_strict_timing;
    wire [31:0] limit_ps = TRFC_MAX;
    always @(negedge key4_n or posedge key4_n)
        if (ddr_test_top_tb.warm_epoch) $display("KEY4_EDGE ps=%0d key4_n=%b", $time, key4_n);
    initial begin
        wait (dfi_init_complete === 1'b1);
        $dumpfile("trfc_raw.vcd");
        $dumpvars(1, ddr_test_top_tb.trfc);
        wait (ddr_test_top_tb.warm_epoch != 0 && latched0 === 1'b1 && latched1 === 1'b1);
        #30000;
        $dumpoff;
        $dumpflush;
    end
end endgenerate
