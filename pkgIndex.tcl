if {[package vsatisfies [package provide Tcl] 9.1]} {
    package ifneeded ttrek-web-host 0.1.13 [list source [file join $dir library host.tcl]]
}
