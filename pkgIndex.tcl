if {![package vsatisfies [package provide Tcl] 9.1]} {return}
package ifneeded ttrek-web-host 0.1.18 [list source [file join $dir library host.tcl]]
package ifneeded ttrek-web-host::manifest 0.1.18 [list apply {{dir} {
    package require ttrek-web-core 0.2.11
    ::ttrek::web::core::register ttrek-web-host $dir
    package provide ttrek-web-host::manifest 0.1.18
}} $dir]
