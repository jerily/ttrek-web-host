namespace eval ::ttrek::web::host {variable widgetLimit 100}

# Raw router dispatch is also a public entry point for standalone launchers.
# Scope the catalog around the whole native dispatch, including middleware.
oo::class create ::ttrek::web::host::RevisionRouter {
    variable router componentContext placementContext cdnContext
    constructor {context {cdn {}}} {
        set router [::tpathexp::router]
        set cdnContext $cdn
        set placementContext {}
        set componentContext $context
    }
    destructor {$router destroy}
    method placement_context {context} {set placementContext $context}
    method unknown {operation args} {
        if {$operation in {dispatch lambda} && [dict size $placementContext]} {
            lassign $args request context
            set args [list $request [dict merge $context $placementContext]]
        }
        if {$operation in {dispatch lambda}} {
            return [::ttrek::web::cdn::with_context $cdnContext {
                ::ttrek::web::host::with_components $componentContext [list $router $operation {*}$args]
            }]
        }
        set result [$router $operation {*}$args]
        if {$result eq $router} {return [self]}
        return $result
    }
}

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
proc ::ttrek::web::host::initialize {modules templates args} {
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
    set objects {}
    foreach path $args {
        if {$path eq {}} continue
        set document [::tpersist::db_read_schema $path]
        foreach object [concat [dict get $document tables] [dict get $document indexes]] {
            set name [string tolower [dict get $object name]]
            if {$name eq "ttrek_support_id_sequences"} {error "Reserved host schema name: $name"}
            if {[dict exists $objects $name] && [dict get $objects $name] ne $path} {
                error "Duplicate app schema object '$name' in [dict get $objects $name] and $path"
            }
            dict set objects $name $path
        }
        foreach table [dict get $document tables] {dict set tables [dict get $table name] $table}
    }
    dict set templates page-assets.jinja [dict get [::ttrek::web::core::widget_templates] page-assets.jinja]
    set runtime [dict create source [join $sources \n] templates $templates tables $tables]
    if {[dict exists $objects ttrek_preset_receipts]} {dict set runtime receiptNameDeclared true}
    return $runtime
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
        interp alias $child ::cdn {} ::ttrek::web::host::bundled_url \
            [dict getdef $runtime imageUrls {}] [dict getdef $runtime cdn {}]
        return $child
    } on error {message opts} {
        interp delete $child
        return -options $opts $message
    }
}

# Native pages have no app handler on the stack. Give their provider only
# the request's presentation bindings and the same execution limits.
proc ::ttrek::web::host::run_layout {runtime db provider request params user bindings} {
    if {[dict exists $runtime packs]} {
        dict set bindings pack [list ::ttrek::web::packs::command [dict get $runtime packs] {} {} {} {} GET {} {}]
    }
    set child [app_interp $runtime]
    try {
        ::ttrek::web::adapters::check_handler $child $provider
        set broker [list ::ttrek::web::host::persist $db [dict get $runtime tables]]
        if {[dict exists $runtime shopMounts]} {
            dict set runtime tables [dict remove [dict get $runtime tables] {*}[dict get $runtime shopTables]]
            set broker [list ::ttrek::web::host::persist $db [dict get $runtime tables]]
        }
        set invocation [Invocation new {} $broker false request]
        ::ttrek::web::adapters::bind_persist $child [list $invocation call persist]
        ::ttrek::web::adapters::install_aliases $child $bindings
        ::ttrek::web::cdn::with_context [dict getdef $runtime cdn {}] {
            ::ttrek::web::host::with_components [dict getdef $runtime componentContext {}] {
                ::ttrek::web::adapters::invoke_page $child {} {} $provider $request $params $user true {} [dict getdef $runtime assetBundles {}]
            }
        }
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
        set prefix [list ::ttrek::web::host::request_data $db $runtime]
        if {[dict exists $runtime shopMounts]} {
            set prefix [list ::ttrek::web::host::shop_app_data $prefix]
        }
        set invocation [Invocation new $bindings $prefix $write $transactions]
        set aliases {}
        if {[dict exists $bindings -route-packages]} {dict set aliases -route-packages [dict get $bindings -route-packages]}
        foreach name [dict keys [dict remove $bindings -route-packages]] {dict set aliases $name [list $invocation call $name]}
        ::ttrek::web::adapters::bind_request $child [list $invocation call persist] $aliases $request $user
        set command [list ::ttrek::web::adapters::invoke_page $child [dict get $runtime templates] \
            [dict getdef $runtime pageProviders {}] $handler $request $params $user false \
            [dict getdef $runtime layoutFields {}] [dict getdef $runtime assetBundles {}]]
        if {[dict getdef $runtime componentContext {}] ne {}} {
            set command [list ::ttrek::web::host::with_components [dict get $runtime componentContext] $command]
        }
        if {[dict exists $runtime cdn]} {
            set command [list ::ttrek::web::cdn::with_context [dict get $runtime cdn] $command]
        }
        ::ttrek::web::adapters::with_request {
            if {$write && $transactions eq "request"} {
                return [::tpersist::db_transaction $db {
                    if {$lock ne {}} {::tpersist::db_execute $db $lock}
                    set result [{*}$command]
                    if {$finish ne {}} {set result [{*}$finish $result]}
                    if {[dict getdef $runtime rollback_errors false] || [dict exists $runtime packs] ||
                        [dict exists $runtime shopMounts] || [dict exists $runtime teamPersist]} {
                        set status [lindex $result 0]
                        if {[dict exists $result statusCode]} {set status [dict get $result statusCode]}
                        if {[string is integer -strict $status] && $status >= 400} {
                            throw {TTREK HOST PACK_RESPONSE} $result
                        }
                    }
                    set result
                }]
            }
            set result [{*}$command]
            if {$finish ne {}} {return [{*}$finish $result]}
            return $result
        }
    } trap {TTREK HOST PACK_RESPONSE} {result} {
        return $result
    } finally {
        interp delete $child
        if {[info exists invocation]} {$invocation destroy}
    }
}

proc ::ttrek::web::host::response {result {widgets {}} {request {}} {context {}} {templates {}}} {
    set fragments {}
    if {$widgets ne {}} {set fragments [list ::ttrek::web::host::layout_fragments $widgets $request $context]}
    variable widgetLimit
    set validated [handler_response $templates $widgetLimit $fragments ::ttrek::web::adapters::render $result]
    set http [::ttrek::web::core::response [dict get $validated statusCode] [dict get $validated body]]
    dict set http headers [dict merge [dict get $http headers] [dict get $validated headers]]
    return $http
}

# Resolve a terminal widget plan through trusted callbacks, then validate the
# same final result as an ordinary handler. HTTP policy belongs to the caller.
proc ::ttrek::web::host::handler_response {templates maxWidgets fragments render result} {
    if {[catch {llength $result} count]} {error "Invalid handler result list"}
    if {$count in {4 5} && [lindex $result 0] eq "widget-page"} {
        lassign $result tag name fields plan status
        if {$fragments eq {} || $render eq {}} {error "Widget rendering is unavailable"}
        if {![dict exists $templates $name]} {error "Unknown app template: $name"}
        if {[dict size [dict get $plan instances]] > $maxWidgets} {error "Page exceeded its widget instance limit"}
        set fields [dict merge {widget_label_keys {M {}}} $fields [{*}$fragments $plan]]
        set templates [dict merge $templates [::ttrek::web::widgets::presentation_templates]]
        set result [{*}$render $templates $name $fields]
        if {$count == 5} {lset result 0 $status}
        set count [llength $result]
    }
    if {$count == 2} {
        lassign $result status location
        if {$status ni {302 303}} {error "Redirect status must be 302 or 303"}
        if {![local_path $location]} {error "Expected a local redirect path starting with a single slash"}
        return [dict create statusCode $status headers [dict create location $location] body {}]
    }
    if {$count != 3} {error "Return the result of respond, respond_json, redirect or render"}
    lassign $result status type body
    if {$status ni {200 201 202 204 400 401 403 404 409 422}} {
        error "Response status must be 200, 201, 202, 204, 400, 401, 403, 404, 409 or 422 (got \"$status\")"
    }
    if {$type ni {text/plain text/html application/json}} {error "Expected text/plain, text/html or application/json"}
    if {[string length [encoding convertto utf-8 $body]] > 1048576} {error "Response body exceeds 1 MiB"}
    if {$status == 204 && $body ne {}} {error "A 204 response must have an empty body"}
    if {$type eq "application/json" && $status != 204 &&
        [catch {::tjson::json_to_typed -maxbytes 1048576 -maxdepth 32 $body}]} {
        error "Expected a valid JSON response body. Use respond_json for structured data."
    }
    return [dict create statusCode $status headers [dict create content-type "$type; charset=utf-8"] body $body]
}

proc ::ttrek::web::host::local_path {path} {
    expr {[string length $path] <= 4096 && [string match /* $path] &&
        ![regexp {^/(?:/|%2[fF]|%5[cC])|[^!-~]|\\} $path]}
}
