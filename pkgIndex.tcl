if {![package vsatisfies [package provide Tcl] 9.1]} {return}
package ifneeded ttrek-web-host 0.3.13 [list source [file join $dir library host.tcl]]
package ifneeded ttrek-web-host::standalone 0.3.13 [list source [file join $dir library standalone.tcl]]
package ifneeded ttrek-web-host::manifest 0.3.13 [list apply {{dir} {
    package require ttrek-web-core 0.3.4
    ::ttrek::web::core::register ttrek-web-host $dir
    package provide ttrek-web-host::manifest 0.3.13
}} $dir]
package ifneeded ttrek-web-host::valkey 0.3.13 [list source [file join $dir library valkey.tcl]]
