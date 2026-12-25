package require valkey 1.0.3
namespace eval ::ttrek::web::host {}

# A worker shares one lazy connection. An ambiguous write is never replayed.
oo::class create ::ttrek::web::host::Valkey {
    variable options client
    constructor {settings} {
        if {[dict getdef $settings host {}] eq {} && [dict getdef $settings path {}] eq {}} {
            error "Configure a Valkey endpoint for the operational mounts"
        }
        set options [list -timeout 1000 -retry_count 0]
        foreach name {host port path username password ssl_ca_file ssl_cert_file ssl_key_file} {
            if {[dict getdef $settings $name {}] ne {}} {lappend options -$name [dict get $settings $name]}
        }
        if {[dict getdef $settings ssl false]} {lappend options -ssl}
        set client {}
    }
    method execute {args} {
        try {
            if {$client eq {}} {set client [valkey {*}$options]}
            return [$client {*}$args]
        } on error {message opts} {
            if {$client ne {}} {catch {$client destroy}; set client {}}
            error "Valkey unavailable"
        }
    }
    destructor {if {$client ne {}} {catch {$client destroy}}}
}
package provide ttrek-web-host::valkey 0.3.10
