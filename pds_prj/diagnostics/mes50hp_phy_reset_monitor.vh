// Included in the supplier's DDR3 testbench for the MES50HP board configuration.
`define M50_TOP u_ddr.I_ipsxb_ddr_top
`define M50_PHY `M50_TOP.u_ddrphy_top
`define M50_SLICE `M50_PHY.ddrphy_slice_top
`define M50_DLL_SYNC `M50_PHY.ddrphy_reset_ctrl.u_dll_rst_sync
`define M50_RST_SYNC `M50_PHY.ddrphy_reset_ctrl.u_ddrphy_rstn_sync
`define M50_LOGIC_SYNC `M50_SLICE.u_logic_rstn_sync

wire gate_clock = `M50_PHY.ioclk_gate_clk;
wire dqs_ref_clk = `M50_PHY.ref_clk;
wire raw_dqs = `M50_PHY.ddrphy_dqs_rst;
wire raw_training_n = `M50_PHY.ddrphy_dqs_training_rstn;
wire [7:0] ddc_reset, ddc_training_n;
genvar group_index;
generate
    for (group_index=0; group_index<4; group_index=group_index+1) begin : observe_ddc
        assign ddc_reset[group_index] = `M50_SLICE.i_dqs_group[group_index].u_ddrphy_data_slice.u_ddc_dqs.RST;
        assign ddc_training_n[group_index] = `M50_SLICE.i_dqs_group[group_index].u_ddrphy_data_slice.u_ddc_dqs.RST_TRAINING_N;
        assign ddc_reset[4+group_index] = `M50_SLICE.i_ca_group[group_index].u_ddc_ca.RST;
        assign ddc_training_n[4+group_index] = `M50_SLICE.i_ca_group[group_index].u_ddc_ca.RST_TRAINING_N;
    end
endgenerate

reg expected_train_meta, expected_dqs_meta;
reg expected_training_n=1'b0, expected_dqs=1'b1;
always @(negedge gate_clock or negedge raw_training_n)
    if (!raw_training_n) expected_train_meta<=1'b0; else expected_train_meta<=1'b1;
always @(negedge gate_clock or negedge raw_training_n or negedge grs_n)
    if (!grs_n || !raw_training_n) expected_training_n<=1'b0; else expected_training_n<=expected_train_meta;
always @(negedge dqs_ref_clk or posedge raw_dqs)
    if (raw_dqs) expected_dqs_meta<=1'b1; else expected_dqs_meta<=1'b0;
always @(negedge dqs_ref_clk or posedge raw_dqs or negedge grs_n)
    if (!grs_n || raw_dqs) expected_dqs<=1'b1; else expected_dqs<=expected_dqs_meta;

integer raw_dqs_releases=0, local_dqs_releases=0;
integer raw_training_releases=0, local_training_releases=0, checked_gate_cycles=0;
always @(posedge raw_training_n) raw_training_releases=raw_training_releases+1;
always @(posedge ddc_training_n[0]) local_training_releases=local_training_releases+1;
always @(negedge raw_dqs) raw_dqs_releases=raw_dqs_releases+1;
always @(negedge ddc_reset[0]) begin
    local_dqs_releases=local_dqs_releases+1;
    if (`M50_TOP.ddrphy_ioclk_gate !== 1'b1 || `M50_TOP.ioclk !== 3'b000) begin
        $display("DDR_VENDOR_FAIL DDC reset released with a running I/O clock at %t", $time);
        $finish;
    end
end
always @(negedge gate_clock or negedge dqs_ref_clk or negedge raw_training_n or posedge raw_dqs or negedge grs_n) begin
    #1;
    if (ddc_training_n !== {8{expected_training_n}} || ddc_reset !== {8{expected_dqs}}) begin
        $display("DDR_VENDOR_FAIL DDC pin disagreement at %t training=%b expected=%b reset=%b expected=%b",
                 $time, ddc_training_n, expected_training_n, ddc_reset, expected_dqs);
        $finish;
    end
    checked_gate_cycles=checked_gate_cycles+1;
end
always @(posedge dfi_init_complete) begin
    if (raw_dqs_releases!=3 || local_dqs_releases!=3 || raw_training_releases!=38 ||
        local_training_releases!=38 || checked_gate_cycles<100 || ddc_reset!==8'h00 || ddc_training_n!==8'hff) begin
        $display("DDR_VENDOR_FAIL DDC coverage dqs=%0d/%0d training=%0d/%0d checks=%0d",
                 raw_dqs_releases,local_dqs_releases,raw_training_releases,local_training_releases,checked_gate_cycles);
        $finish;
    end
    $display("DDC_PIN_CHECK groups=8 gated_banks=3 dqs=%0d training=%0d checks=%0d",
             local_dqs_releases,local_training_releases,checked_gate_cycles);
end

// All three I/O clocks must stay stopped for a full 100 MHz guard period.
// A logic-level sample at the instant of reset release cannot detect a short pulse.
wire [2:0] physical_ioclk = `M50_TOP.ioclk;
genvar bank;
generate
    for (bank=0; bank<3; bank=bank+1) begin : observe_quiet_clock
        reg previous_level;
        time last_transition=0, released_at=0;
        integer pending=0, measured=0;
        always @(negedge ddc_reset[0]) begin
            if (pending!=0) begin
                $display("DDR_VENDOR_FAIL missing I/O restart for bank=%0d",bank);
                $finish;
            end
            pending=1;
            released_at=$time;
            $display("DDC_QUIET_START bank=%0d release=%0d ps=%0d previous_edge_ps=%0d",
                     bank,measured+1,released_at,last_transition);
        end
        always @(physical_ioclk[bank]) begin
            if ((physical_ioclk[bank]===1'b1 && previous_level===1'b0) ||
                (physical_ioclk[bank]===1'b0 && previous_level===1'b1)) begin
                last_transition=$time;
                if (pending!=0) begin
                    if ($time-released_at<10000) begin
                        $display("DDR_VENDOR_FAIL early I/O edge bank=%0d gap_ps=%0d",bank,$time-released_at);
                        $finish;
                    end
                    measured=measured+1;
                    $display("DDC_QUIET_END bank=%0d release=%0d next_edge_ps=%0d gap_ps=%0d",
                             bank,measured,last_transition,$time-released_at);
                    pending=0;
                end
            end
            previous_level=physical_ioclk[bank];
        end
        always @(posedge dfi_init_complete) begin
            if (pending!=0 || measured!=3) begin
                $display("DDR_VENDOR_FAIL I/O restart coverage bank=%0d measured=%0d",bank,measured);
                $finish;
            end
            $display("DDC_QUIET_CHECK bank=%0d restarts=%0d",bank,measured);
        end
    end
endgenerate

wire [2:0] sync_clock = {`M50_LOGIC_SYNC.clk, `M50_RST_SYNC.clk, `M50_DLL_SYNC.clk};
wire [2:0] sync_raw_n = {`M50_LOGIC_SYNC.rst_n, `M50_RST_SYNC.rst_n, `M50_DLL_SYNC.rst_n};
wire [2:0] sync_effective_n = {`M50_LOGIC_SYNC.sampled_rst_n, `M50_RST_SYNC.sampled_rst_n, `M50_DLL_SYNC.sampled_rst_n};
wire [2:0] sync_in = {`M50_LOGIC_SYNC.sig_async[0], `M50_RST_SYNC.sig_async[0], `M50_DLL_SYNC.sig_async[0]};
wire [2:0] sync_out = {`M50_LOGIC_SYNC.sig_synced[0], `M50_RST_SYNC.sig_synced[0], `M50_DLL_SYNC.sig_synced[0]};
wire [2:0] sync_default = {(`M50_LOGIC_SYNC.DFT_VALUE!=0), (`M50_RST_SYNC.DFT_VALUE!=0), (`M50_DLL_SYNC.DFT_VALUE!=0)};
initial begin
    if (`M50_RST_SYNC.HALF_CYCLE_RELEASE!=1 || `M50_DLL_SYNC.HALF_CYCLE_RELEASE!=1 ||
        `M50_TOP.u_ddrp_rstn_sync.HALF_CYCLE_RELEASE!=0 || `M50_TOP.u_controller_rstn_sync.HALF_CYCLE_RELEASE!=0 ||
        `M50_PHY.u_dll_freeze_sync.HALF_CYCLE_RELEASE!=0 || `M50_LOGIC_SYNC.HALF_CYCLE_RELEASE!=1) begin
        $display("DDR_VENDOR_FAIL unexpected reset synchronizer configuration");
        $finish;
    end
end
genvar sync_index;
generate
    for (sync_index=0; sync_index<3; sync_index=sync_index+1) begin : observe_ref_to_ui
        reg expected_enable;
        reg [1:0] expected_data;
        integer edges=0, assertions=0;
        always @(negedge sync_clock[sync_index] or negedge sync_raw_n[sync_index])
            if (!sync_raw_n[sync_index]) expected_enable<=1'b0; else expected_enable<=1'b1;
        always @(posedge sync_clock[sync_index] or negedge expected_enable)
            if (!expected_enable) expected_data<={2{sync_default[sync_index]}};
            else expected_data<={expected_data[0],sync_in[sync_index]};
        always @(negedge sync_raw_n[sync_index]) assertions=assertions+1;
        always @(posedge sync_clock[sync_index] or negedge sync_raw_n[sync_index]) begin
            #1;
            if (sync_effective_n[sync_index]!==expected_enable || sync_out[sync_index]!==expected_data[1]) begin
                $display("DDR_VENDOR_FAIL reference-to-UI reset %0d at %t",sync_index,$time);
                $finish;
            end
            edges=edges+1;
        end
        always @(posedge dfi_init_complete) begin
            if (edges<100 || assertions==0 || expected_enable!==1'b1) begin
                $display("DDR_VENDOR_FAIL reference-to-UI reset coverage %0d",sync_index);
                $finish;
            end
            $display("REF_UI_RESET_CHECK index=%0d edges=%0d assertions=%0d",sync_index,edges,assertions);
        end
    end
endgenerate
`undef M50_LOGIC_SYNC
`undef M50_RST_SYNC
`undef M50_DLL_SYNC
`undef M50_SLICE
`undef M50_PHY
`undef M50_TOP
