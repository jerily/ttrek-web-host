package require -exact ttrek-web-host::manifest 0.1.19
package require ttrek-web-i18n 0.1.6
package require Tcl 9.1
package require ttrek-web-adapters 0.1.19
package require ttrek-web-core 0.2.12
package require tpersist 0.1.13

namespace eval ::ttrek::web::host {
    foreach module {persist runtime providers server} {
        source [file join [file dirname [info script]] $module.tcl]
    }
    unset module
}
package provide ttrek-web-host 0.1.19
