# The launcher owns the configuration. The application supplies only documents,
# safe module definitions and public files. Never merge its JSON into config.
proc ::ttrek::web::host::application_modules {directory {prefix {}}} {
    set result {}
    foreach file [lsort [glob -nocomplain -tails -directory $directory *]] {
        set path [file join $directory $file]
        if {[file type $path] eq "link"} {error "Unexpected application module link: $file"}
        if {[file isdirectory $path]} {
            lappend result {*}[application_modules $path $prefix$file/]
        } elseif {[file extension $file] eq ".tcl"} {
            lappend result $prefix[file rootname $file]
        }
    }
    return $result
}

# Accept a plain dictionary so embedded hosts do not need an INI or a listener.
proc ::ttrek::web::host::application_config {config} {
    set root [file normalize [dict get $config root]]
    if {![file isdirectory $root]} {error "Expected an application directory"}
    set name [dict getdef $config package [file tail $root]]
    set defaults [dict create title $name package $name account_home / listen_host 127.0.0.1 \
        data_directory [file join [pwd] data $name] database {dialect sqlite path app.sqlite3} \
        groups {} email_from {} email_region {} providers {}]
    set config [dict replace [dict merge $defaults $config] root $root]
    if {![dict exists $config origin]} {
        dict set config origin http://localhost:[dict getdef $config port 8080]
    }
    set origin [dict get $config origin]
    if {![regexp {^(https?)://([a-zA-Z0-9.-]+|\[::1\])(?::([0-9]{1,5}))?$} $origin -> scheme host port]} {
        error "Expected a site origin without a path"
    }
    set local [expr {$scheme eq "http" && $host in {localhost 127.0.0.1 {[::1]}} &&
                     [dict get $config listen_host] in {127.0.0.1 ::1}}]
    if {!$local && $scheme ne "https"} {error "Use HTTPS outside loopback"}
    if {![dict exists $config port]} {
        dict set config port [expr {$port ne {} ? $port : ($local ? 80 : 443)}]
    }
    set port [dict get $config port]
    if {![string is integer -strict $port] || $port < 1 || $port > 65535} {error "Invalid listener port"}
    dict set config local $local
    dict set config data_directory [file normalize [dict get $config data_directory]]
    return $config
}

proc ::ttrek::web::host::application_spec {configVar} {
    upvar 1 $configVar config
    set root [dict get $config root]
    set file [file join $root app.json]
    set document [::tjson::json_to_typed -maxbytes 65536 [::ttrek::web::core::read_text $file]]
    set fields [::ttrek::web::core::fields $document {format S mounts L routes L} {
        routerMiddleware L memberWriteProtectedTables L layoutContexts M assetBundles L
        referenceData M presets M paymentSettled S placements L cdn M images M patchTasks M gitTasks M
    }]
    if {[lindex [dict get $fields format] 1] ne "ttrek-web-app/1"} {error "Expected ttrek-web-app/1"}
    # Do not silently drop access controls or enable undeclared task transports.
    set standalone [dict getdef $config local_services false]
    if {$standalone} {
        if {![dict get $config local] || [dict get $config database dialect] ne "sqlite"} {
            error "Local services require loopback HTTP and SQLite"
        }
        package require -exact ttrek-web-host::standalone [package provide ttrek-web-host]
    }
    foreach field {routerMiddleware memberWriteProtectedTables patchTasks gitTasks} {
        if {$standalone && $field eq "memberWriteProtectedTables"} continue
        if {[lindex [dict getdef $fields $field {}] 1] ne {}} {
            error "This application requires a host policy for $field"
        }
    }
    set options [dict filter $config key allowed_packages auto_companions local_services]
    set composition [compose_mounts $root $document [dict getdef $config mount_overrides {}] $options]
    set entries [dict get $composition mount_entries]
    set packages [lmap entry $entries {dict get $entry package}]
    set config [dict merge $config $composition {manifest app.json}]
    if {[dict getdef $config executor {}] ne {} && [dict size [dict get $config layoutContexts]] &&
        ![llength [dict getdef $config providers layout {}]]} {
        error "A custom executor requires a layout provider"
    }
    set app [dict filter $config key package title root account_home permissions layout account_menu_template \
        operational_mounts prepare_site release_site bind_services]
    dict set app manifest_driven true
    dict set app revision_document $document
    dict set app mount_manifest app.json
    dict set app accounts_enabled [expr {"ttrek-web-user" in $packages}]
    dict set app payments_enabled [expr {"ttrek-web-payments" in $packages}]
    if {$standalone} {standalone::configure config app $fields}
    if {[dict get $app accounts_enabled]} {
        package require ttrek-web-user 3.0.6
        ::ttrek::web::user::access_config [dict get $config groups] [dict getdef $app permissions {}]
    }
    if {[dict get $app payments_enabled]} {
        package require ttrek-web-payments 0.2.1
        set config [dict merge {custom_fields {} checkout_fields {} stripe_webhook_secret {}} $config \
            [::ttrek::web::payments::stripe_keys [dict getdef $config stripe_publishable_key {}] [dict getdef $config stripe_secret_key {}]]]
        if {[dict get $config local] && [dict get $config mode] ne "test"} {error "Use HTTPS with live keys"}
    }
    foreach directory {library templates sql} {
        set path [file join $root $directory]
        if {[file exists $path] && [file type $path] ne "directory"} {error "Expected an application directory: $directory"}
    }
    dict set app modules [application_modules [file join $root library]]
    set schemas [lsort [glob -nocomplain -directory [file join $root sql] -tails *.json]]
    dict set app schemas [lmap path $schemas {
        if {[file type [file join $root sql $path]] ne "file"} {error "Expected a schema file: $path"}
        file join sql $path
    }]
    dict set app routes {}
    dict set app app_routes [application_routes $root $document]
    if {$standalone} {standalone::plan config app}
    return $app
}

# A trusted embedding host may supply its own verified manifest. Only the
# definition is reusable. The dispatch call supplies request-specific bindings.
proc ::ttrek::web::host::open_app {config {initialize true}} {
    set providers [dict getdef $config providers {}]
    if {[dict exists $providers manifest]} {
        if {[dict size $providers] != 1 || ![llength [dict get $providers manifest]]} {
            error "Supply only a manifest provider for an embedded application"
        }
        package require tpathexp 1.2
        set root [dict get $config root]
        set manifest [{*}[dict get $providers manifest] $root]
        return [dict create root $root manifest $manifest embedded true]
    }
    set config [application_config $config]
    set app [application_spec config]
    if {[dict exists $providers database]} {
        dict set config database [{*}[dict get $providers database] $initialize]
    }
    return [open_site $app $config $initialize]
}

# Keep the requested catalog active for the whole call, including native hooks.
# A router and its request-specific bindings must never survive into the next call.
proc ::ttrek::web::host::dispatch_embedded {site request context prepare} {
    set componentVersion [lindex [dict getdef $site manifest components {}] 0]
    ::ttrek::web::components::with_version $componentVersion {
        set router [::tpathexp::router]
        try {
            set plan [{*}$prepare $site $router $request $context]
            dispatch_plan $plan $router $request $context
        } finally {$router destroy}
    }
}

# A plan is produced by trusted host code. No command prefix is taken from
# the application manifest. Mounts are already installed on this fresh router.
proc ::ttrek::web::host::dispatch_plan {plan router request context} {
    set mounted [dict getdef $plan mounted {}]
    set pages {}
    try {
        if {[dict exists $plan response]} {return [dict get $plan response]}
        foreach hook [dict getdef $plan pages {}] {
            set page [{*}$hook $request $context]
            lappend pages $page
            if {[dict exists $page response]} {return [dict get $page response]}
            set context [dict get $page context]
        }
        if {[dict exists $plan routes]} {
            install_routes $router [dict get $plan routes] [dict get $plan handler]
        }
        # A method mismatch on a registered route must remain a 405.
        if {[dict exists $plan fallback] &&
            [dict get [$router match [dict get $request method] [dict get $request path]] statusCode] == 404} {
            $router add ANY {/:path(.*)} [dict get $plan fallback] -strict true
        }
        if {[dict exists $plan dispatch]} {
            set response [{*}[dict get $plan dispatch] $router $request $context]
        } else {
            set response [$router dispatch $request $context]
        }
        dict for {provider mount} $mounted {
            if {[dict exists $mount response]} {set response [{*}[dict get $mount response] $request $response]}
        }
        foreach page [list {*}$pages $plan] {
            if {[dict exists $page finish]} {set response [{*}[dict get $page finish] $response]}
        }
        return $response
    } finally {
        release_resources [list {*}[dict values $mounted] {*}$pages $plan]
    }
}

proc ::ttrek::web::host::serve_app {config} {
    if {[dict exists $config providers manifest]} {
        error "Use open_app for an embedded application"
    }
    set config [application_config $config]
    set bootstrap [dict getdef $config bootstrap {}]
    serve_config [dict get $config title] $bootstrap ::ttrek::web::host::open_app $config
}
