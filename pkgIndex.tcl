if {![package vsatisfies [package provide Tcl] 9.1]} {return}
package ifneeded ttrek-web-host 0.2.19 [list source [file join $dir library host.tcl]]
package ifneeded ttrek-web-host::manifest 0.2.19 [list apply {{dir} {
    package require ttrek-web-core 0.2.18
    ::ttrek::web::core::register ttrek-web-host $dir
    package provide ttrek-web-host::manifest 0.2.19
}} $dir]
package ifneeded ttrek-web-host::valkey 0.2.19 [list source [file join $dir library valkey.tcl]]
