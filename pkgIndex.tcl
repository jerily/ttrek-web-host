if {[package vsatisfies [package provide Tcl] 9.1]} {
    package ifneeded ttrek-web-host 1.0.0 [list source [file join $dir library host.tcl]]
}
