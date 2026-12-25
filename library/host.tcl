package require -exact ttrek-web-host::manifest 0.3.10
package require ttrek-web-i18n 0.2.0
package require Tcl 9.1
package require ttrek-web-adapters 0.3.0
package require ttrek-web-core 0.3.4
package require ttrek-web-core::support-ids 0.3.1
package require ttrek-web-components 0.1.1
package require tpersist 0.1.16

namespace eval ::ttrek::web::host {
    foreach module {persist packs runtime providers images mounts server shop companions routes application} {
        source [file join [file dirname [info script]] $module.tcl]
    }
    unset module
}
package provide ttrek-web-host 0.3.10
