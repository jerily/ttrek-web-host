namespace eval ::ttrek::web::host {
    variable interp_defaults {
        safe_interp_command_limit 500000
        safe_interp_time_limit 15
        safe_interp_recursion_limit 150
    }
}

proc ::ttrek::web::host::interp_limits {args} {
    variable interp_defaults
    set limits [::ttrek::web::core::options $interp_defaults {*}$args]
    dict for {name value} $limits {
        if {![string is integer -strict $value] || $value < 1 || $value > 2147483647} {
            error "$name must be a positive 32-bit integer"
        }
    }
    return $limits
}

proc ::ttrek::web::host::configure {args} {
    variable interp_defaults
    set interp_defaults [interp_limits {*}$args]
}

# All paths and command prefixes in this interface come from the trusted launcher.
proc ::ttrek::web::host::initialize {modules templates {schema {}}} {
    set sources {}
    foreach path $modules {
        set fd [open $path r]
        try {
            chan configure $fd -encoding utf-8
            set module [read $fd]
        } finally {close $fd}
        if {![info complete $module]} {error "Incomplete Tcl module: $path"}
        lappend sources $module
    }
    set tables {}
    if {$schema ne {}} {
        foreach table [dict get [::tpersist::db_read_schema $schema] tables] {
            dict set tables [dict get $table name] $table
        }
    }
    dict create source [join $sources \n] templates $templates tables $tables
}

# Evaluate an explicitly supplied child invocation, never a script in the parent.
proc ::ttrek::web::host::atomic {child db lock invocation} {
    ::tpersist::db_transaction $db {
        if {$lock ne {}} {::tpersist::db_execute $db $lock}
        interp eval $child [list {*}$invocation]
    }
}

# Keep trusted prefixes and Tcl error stacks on the host side of each alias.
oo::class create ::ttrek::web::host::Invocation {
    variable commands persistence allowWrite scoped depth
    constructor {bindings broker write transactions} {
        set commands $bindings
        set persistence $broker
        set allowWrite $write
        set scoped [expr {$transactions eq "scoped"}]
        set depth 0
    }

    method call {name args} {
        try {
            switch -- $name {
                persist {return [{*}$persistence [expr {$allowWrite && (!$scoped || $depth > 0)}] {*}$args]}
                atomic {
                    incr depth
                    try {{*}[dict get $commands atomic] {*}$args} finally {incr depth -1}
                }
                default {{*}[dict get $commands $name] {*}$args}
            }
        } on error {message options} {
            set code [dict get $options -errorcode]
            switch -- [lindex $code 0] {
                TTREK - WEB - TPERSIST {return -code error -errorcode $code $message}
                STRIPE {return -code error -errorcode STRIPE "Payment provider unavailable."}
                default {
                    # Application errors raised inside an atomic child invocation retain
                    # their domain and HTTP status; internal diagnostics stay in the host.
                    if {$name eq "atomic" && [llength $code] == 2 && [lindex $code 1] in {400 401 403 404 409 422}} {
                        return -code error -errorcode $code $message
                    }
                    puts stderr "web host: operation $name failed\n[dict get $options -errorinfo]"
                    return -code error -errorcode {TTREK HOST} "Host operation failed."
                }
            }
        }
    }
}

proc ::ttrek::web::host::app_interp {runtime} {
    variable interp_defaults
    set limits [dict getdef $runtime interp_limits $interp_defaults]
    set child [interp create -safe]
    try {
        ::ttrek::web::adapters::install $child [dict get $runtime templates]
        interp recursionlimit $child [dict get $limits safe_interp_recursion_limit]
        interp limit $child command -value [dict get $limits safe_interp_command_limit]
        interp limit $child time -seconds [expr {[clock seconds] + [dict get $limits safe_interp_time_limit]}]
        interp eval $child [dict get $runtime source]
        return $child
    } on error {message opts} {
        interp delete $child
        return -options $opts $message
    }
}

# Native pages have no app handler on the stack. Give their provider only
# the request's presentation bindings and the same execution limits.
proc ::ttrek::web::host::run_layout {runtime db provider request params user bindings} {
    set child [app_interp $runtime]
    try {
        ::ttrek::web::adapters::check_handler $child $provider
        set broker [list ::ttrek::web::host::persist $db [dict get $runtime tables]]
        set invocation [Invocation new {} $broker false request]
        ::ttrek::web::adapters::bind_persist $child [list $invocation call persist]
        ::ttrek::web::adapters::install_aliases $child $bindings
        ::ttrek::web::adapters::invoke_page $child {} {} $provider $request $params $user true
    } finally {
        interp delete $child
        if {[info exists invocation]} {$invocation destroy}
    }
}

proc ::ttrek::web::host::run {runtime handler request params user {db {}} {write false} {bindings {}} {lock {}} {transactions request} {finish {}}} {
    if {$transactions ni {request scoped}} {error "Unknown transaction mode: $transactions"}
    if {$write && $db eq {}} {error "A write invocation needs a database"}
    set child [app_interp $runtime]
    try {
        ::ttrek::web::adapters::check_handler $child $handler
        if {$write && $db ne {}} {
            dict set bindings atomic [list ::ttrek::web::host::atomic $child $db $lock]
        }
        set prefix [list ::ttrek::web::host::persist $db [dict get $runtime tables]]
        set invocation [Invocation new $bindings $prefix $write $transactions]
        set aliases {}
        if {[dict exists $bindings -route-packages]} {dict set aliases -route-packages [dict get $bindings -route-packages]}
        foreach name [dict keys [dict remove $bindings -route-packages]] {dict set aliases $name [list $invocation call $name]}
        ::ttrek::web::adapters::bind_request $child [list $invocation call persist] $aliases $request $user
        set command [list ::ttrek::web::adapters::invoke_page $child [dict get $runtime templates] \
            [dict getdef $runtime pageProviders {}] $handler $request $params $user]
        ::ttrek::web::adapters::with_request {
            if {$write && $transactions eq "request"} {
                return [::tpersist::db_transaction $db {
                    if {$lock ne {}} {::tpersist::db_execute $db $lock}
                    set result [{*}$command]
                    if {$finish ne {}} {set result [{*}$finish $result]}
                    set result
                }]
            }
            set result [{*}$command]
            if {$finish ne {}} {return [{*}$finish $result]}
            return $result
        }
    } finally {
        interp delete $child
        if {[info exists invocation]} {$invocation destroy}
    }
}

proc ::ttrek::web::host::response {result {widgets {}} {request {}} {context {}} {templates {}}} {
    if {[llength $result] == 4 && [lindex $result 0] eq "widget-page"} {
        lassign $result type name fields plan
        if {$widgets eq {} || ![dict exists $templates $name]} {error "Unavailable widget page"}
        if {[dict size [dict get $plan instances]] > 10} {error "Too many widgets on one page"}
        set fragments [$widgets fragments $plan $request $context]
        set fields [dict merge {widget_labels {M {}}} $fields $fragments]
        set templates [dict merge $templates [::ttrek::web::widgets::presentation_templates]]
        set result [::ttrek::web::adapters::render $templates $name $fields]
    }
    if {[llength $result] == 2} {
        lassign $result status path
        if {$status ni {302 303} || ![local_path $path]} {error "Invalid redirect"}
        set response [::ttrek::web::core::response $status {}]
        dict set response headers location $path
        return $response
    }
    lassign $result status type body
    if {[llength $result] != 3 || $status ni {200 201 204 400 401 403 404 409 422} ||
        $type ni {text/plain text/html application/json} || ($status == 204 && $body ne {}) ||
        [string length [encoding convertto utf-8 $body]] > 1048576} {error "Invalid handler response"}
    if {$type eq "application/json" && $status != 204} {::tjson::json_to_typed -maxbytes 1048576 -maxdepth 32 $body}
    return [::ttrek::web::core::response $status $body "$type; charset=utf-8"]
}

proc ::ttrek::web::host::local_path {path} {
    expr {[string length $path] <= 4096 && [string match /* $path] &&
        ![regexp {^/(?:/|%2[fF]|%5[cC])|[^!-~]|\\} $path]}
}
