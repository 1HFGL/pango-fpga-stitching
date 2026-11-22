# The driver passes the routed database and one input port or the output group.
# PDS evaluates its Tcl file during both project discovery and execution.
set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484
if {$port eq "outputs"} {
    report_timing -force_to_run -input_db_file $routed -to {hdmi_rgb* hdmi_de hdmi_hsync hdmi_vsync eth_txd* eth_tx_ctl} -max_path 180 -nworst 4 -report_io_datasheet
} else {
    report_timing -force_to_run -input_db_file $routed -from [list $port] -max_path 1 -nworst 1
}
