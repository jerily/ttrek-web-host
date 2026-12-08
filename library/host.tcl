package require -exact ttrek-web-host::manifest 0.2.16
package require ttrek-web-i18n 0.1.6
package require Tcl 9.1
package require ttrek-web-adapters 0.1.24
package require ttrek-web-core 0.2.21
package require ttrek-web-core::support-ids 0.2.18
package require ttrek-web-components 0.1.1
package require tpersist 0.1.14

namespace eval ::ttrek::web::host {
    foreach module {persist packs runtime providers images server shop} {
        source [file join [file dirname [info script]] $module.tcl]
    }
    unset module
}
package provide ttrek-web-host 0.2.16
