package require Tcl 9.1
package require ttrek-web-adapters 0.1.14
package require ttrek-web-core 0.2.10
package require tpersist 0.1.13

# On glibc, loading Tink first can exhaust the static TLS space needed by
# libmysqlclient's C++ runtime. Other dialects can run without a MySQL client.
if {$::tcl_platform(os) eq "Linux"} {catch {package require tpersist-mysql 0.1.8}}

namespace eval ::ttrek::web::host {
    foreach module {persist runtime providers server} {
        source [file join [file dirname [info script]] $module.tcl]
    }
    unset module
}
package provide ttrek-web-host 0.1.12
