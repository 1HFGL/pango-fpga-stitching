`timescale 1ps/1ps
// One supplier x16 component, driven at its pins. No controller, PLL or AXI.
module tb_key4_trfc;
    reg ck, rst_n, cke, start_trace;
    reg [3:0] command;
    reg [2:0] bank;
    reg [15:0] address;
    wire [15:0] dq;
    wire [1:0] dqs, dqs_n, dm, tdqs_n;
    localparam [3:0] NOP = 4'b0111, MRS = 4'b0000, ZQ = 4'b0110, REF = 4'b0001;
    integer cycle, refs;

    ddr3 mem(.rst_n(rst_n), .ck(ck), .ck_n(~ck), .cke(cke), .cs_n(command[3]),
             .ras_n(command[2]), .cas_n(command[1]), .we_n(command[0]),
             .dm_tdqs(dm), .ba(bank), .addr(address), .dq(dq), .dqs(dqs),
             .dqs_n(dqs_n), .tdqs_n(tdqs_n), .odt(1'b0));
    always #1250 ck = ~ck;
    always @(posedge ck)
        if (rst_n && cke && command == REF) refs = refs + 1;

    generate if (1) begin : trfc
        wire ck0 = mem.diff_ck;
        wire rst_n = mem.rst_n;
        wire cke = mem.cke;
        wire [3:0] cmd_pins = {mem.cs_n,mem.ras_n,mem.cas_n,mem.we_n};
        wire latched0 = mem.er_trfc_max;
        wire [63:0] last_ref0 = mem.tm_refresh;
        wire self_refresh = mem.in_self_refresh;
        wire check_disabled = mem.disable_trfc_max;
        wire strict_timing = mem.check_strict_timing;
        wire [31:0] limit_ps = mem.TRFC_MAX;
        initial if ($test$plusargs("WAVE")) begin
            @(posedge start_trace);
            $dumpfile("trfc_raw.vcd");
            $dumpvars(1, tb_key4_trfc.trfc);
        end
    end endgenerate

    // Drive on falling edges, one active command followed by NOP.
    task issue;
        input [3:0] op;
        input [2:0] ba;
        input [15:0] a;
        begin
            command = op; bank = ba; address = a;
            @(negedge ck);
            command = NOP; bank = 0; address = 0;
        end
    endtask

    initial begin
        ck = 0; cke = 0; command = NOP; bank = 0; address = 0;
        start_trace = 0; refs = 0;
        #1 rst_n = 0;
        #200000000;
        @(negedge ck); rst_n = 1;
        #500000000;
        @(negedge ck); cke = 1;
        repeat (120) @(negedge ck);  // 300 ns > tXPR (270 ns).
        issue(MRS, 2, 16'h0000); repeat (12) @(negedge ck);
        issue(MRS, 3, 16'h0000); repeat (12) @(negedge ck);
        issue(MRS, 1, 16'h0000); repeat (12) @(negedge ck);
        issue(MRS, 0, 16'h0520); repeat (12) @(negedge ck);
        issue(ZQ, 0, 16'h0400); repeat (540) @(negedge ck);
        if (mem.init_done !== 1'b1 || mem.dll_locked !== 1'b1) begin
            $display("REPRO_FAIL incomplete cold initialization"); $finish;
        end
        if ($test$plusargs("NO_PRIOR_REF")) issue(NOP, 0, 0);
        else issue(REF, 0, 0);
        repeat (400) @(negedge ck);  // 1 us; previous REF has completed.
        $display("PRE_RESET ps=%0d init=%b refs=%0d last_ref_ps=%0d latch=%b",
                 $time,mem.init_done,refs,mem.tm_refresh,mem.er_trfc_max);
        if ($test$plusargs("COLD")) begin
            // Same elapsed time with CKE high and regular 7.8 us refresh.
            for (cycle=0; cycle<80000; cycle=cycle+1) begin
                if (cycle % 3120 == 0) command = REF;
                else command = NOP;
                @(negedge ck);
            end
            command = NOP;
        end else begin
            rst_n = 0; cke = 0;
            repeat (79984) @(negedge ck);
            start_trace = 1;
            repeat (16) @(negedge ck);
            rst_n = 1;
            $display("PACKAGE_RELEASE ps=%0d cke=%b last_ref_ps=%0d latch=%b",
                     $time,cke,mem.tm_refresh,mem.er_trfc_max);
        end
        repeat (20) @(negedge ck);
        $display("REPRO_END ps=%0d refs=%0d last_ref_ps=%0d latch=%b",
                 $time,refs,mem.tm_refresh,mem.er_trfc_max);
        if ($test$plusargs("WAVE")) $dumpflush;
        $finish;
    end
endmodule
