proc observe_scan {args} {
    set offsets [dict create]
    foreach path {log/configuration.log log/cfg.log} {
        dict set offsets $path [expr {[file exists $path] ? [file size $path] : 0}]
    }
    set result [uplevel #0 $args]
    dict for {path offset} $offsets {
        if {![file exists $path]} {continue}
        set channel [open $path rb]
        seek $channel $offset
        append result "\n" [read $channel]
        close $channel
    }
    if {[regexp -nocase -line {^\s*(E|Error):|\[error\]|\m(fail(ed|ure)?|mismatch|unsupported|unsuccessfully)\M|not (found|supported|verified)|can't be exec|\mnot\M[^\r\n]*(match|successfully)} $result]} {
        error "programmer scan failed: $result"
    }
    return $result
}

proc require_completed {command args} {
    set result [observe_scan $command {*}$args]
    set pattern [format {^Executing\s*:\s*%s\M[^\r\n]*\msuccessfully\M} $command]
    if {![regexp -nocase -line $pattern $result]} {
        error "no confirmed completion for $command"
    }
    return $result
}

proc require_pgl50h {response} {
    set ids [regexp -all -inline -nocase {\m0x[[:xdigit:]]{6,8}\M} $response]
    if {![llength $ids]} {error "no PGL50H IDCODE read at selected device index"}
    foreach id $ids {
        if {($id & 0x0fffffff) != 0x00521899} {error "not PGL50H: IDCODE $id"}
    }
}

proc require_board_flash {response catalog_part jedec} {
    set identified 0
    foreach part [regexp -all -inline -nocase {\m(?:GD25|W25|N25|MT25|MX25|S25|M25|EN25)[[:alnum:]]+\M} $response] {
        if {![string equal -nocase $part $catalog_part]} {error "scanned flash $part is not $catalog_part"}
        set identified 1
    }
    foreach id [regexp -all -inline -nocase {\m0x[[:xdigit:]]{6,8}\M} $response] {
        if {$id != $jedec} {error "scanned flash JEDEC $id is not $jedec"}
        set identified 1
    }
    if {!$identified} {error "no identified flash part in selected device scan"}
}
