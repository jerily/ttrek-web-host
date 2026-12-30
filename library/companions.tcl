# An installed package's mount.requires names exactly one service per companion.
proc ::ttrek::web::host::companion_key {providers required} {
    set matches [lsearch -all -inline -glob $providers $required@*]
    if {$required in $providers} {lappend matches $required}
    if {![llength $matches]} {error "Missing companion mount: $required"}
    if {[llength $matches] != 1} {error "Ambiguous companion mount: $required"}
    return [lindex $matches 0]
}

proc ::ttrek::web::host::mount_dependencies {requires mounted} {
    set dependencies {}
    foreach required $requires {
        set key [companion_key [dict keys $mounted] $required]
        dict set dependencies $required [dict getdef $mounted $key service {}]
    }
    return $dependencies
}

proc ::ttrek::web::host::mount_provider {entry} {
    set package [dict get $entry package]
    if {[dict exists $entry id] && [dict getdef [::ttrek::web::core::manifest $package] mount instances false]} {
        return $package@[dict get $entry id]
    }
    return $package
}

# Check the launcher's allowlist before looking up an installed manifest.
proc ::ttrek::web::host::check_mount_package {package options} {
    if {![regexp {^ttrek-web-[a-z][a-z0-9-]*$} $package] ||
        $package in {ttrek-web-reqmon ttrek-web-ratelimit} ||
        ([dict exists $options allowed_packages] && $package ni [dict get $options allowed_packages])} {
        error "Mount not allowed: $package"
    }
}

# Discover installed companions without loading handlers, connecting to a
# database or enabling any services. Always honor explicit prefixes and IDs.
proc ::ttrek::web::host::resolve_mounts {entries {options {}}} {
    set auto [dict getdef $options auto_companions true]
    if {![string is boolean -strict $auto]} {error "Expected a boolean for auto_companions"}
    set packages [lmap entry $entries {dict get $entry package}]
    set catalog {}
    set providers {}
    set ids {}
    set prefixes {}
    for {set i 0} {$i < [llength $entries]} {incr i} {
        set entry [lindex $entries $i]
        set package [dict get $entry package]
        check_mount_package $package $options
        set manifest [::ttrek::web::core::manifest $package]
        if {![dict exists $manifest mount]} {error "Package has no mount: $package"}
        set spec [dict get $manifest mount]
        if {[dict exists $entry id]} {
            set id [dict get $entry id]
            if {![regexp {^[a-z][a-z0-9_]{0,31}$} $id] || $id eq "default" || $id in $ids} {
                error "Invalid or duplicate mount ID: $id"
            }
            lappend ids $id
        }
        set provider [mount_provider $entry]
        if {[dict exists $providers $provider]} {error "Duplicate mount: $provider"}
        set prefix [dict getdef $entry prefix [dict get $spec prefix default]]
        set prefix [::ttrek::web::core::normalize_prefix $prefix [dict get $spec prefix allowRoot]]
        if {$prefix eq {}} {set prefix /}
        if {[regexp {^/_ttrek(/|$)} $prefix]} {error "Reserved mount prefix: $prefix"}
        # Handler packages may contribute different routes at the app root.
        if {$prefix ne "/" || ![dict getdef $spec handlerRoutes false]} {
            if {$prefix in $prefixes} {error "Duplicate mount prefix: $prefix"}
            lappend prefixes $prefix
        }
        dict set providers $provider [dict replace $entry prefix $prefix]
        set requires [dict getdef $spec requires {}]
        dict set catalog $package requires $requires
        foreach required $requires {
            if {$required in $packages} continue
            if {!$auto} {error "$package requires a $required mount"}
            lappend packages $required
            lappend entries [dict create package $required]
        }
    }
    set keys [dict keys $providers]
    dict for {package spec} $catalog {
        dict set catalog $package requires [lmap required [dict get $spec requires] {companion_key $keys $required}]
    }
    lmap provider [::ttrek::web::core::mount_order $catalog $keys] {dict get $providers $provider}
}

# Establish stores before registering widgets. Public settings are checked by
# composition. Private options come only from the launcher's trusted config.
proc ::ttrek::web::host::open_companions {siteVar config initialize} {
    upvar 1 $siteVar site
    set db [dict get $site db]
    set entries [dict get $config mount_entries]
    set callback [dict getdef $config providers mount_options {}]
    set initialized {}
    foreach entry [dict getdef $config companion_entries $entries] {
        set package [dict get $entry package]
        set provider [mount_provider $entry]
        if {[dict exists $site mounts $provider]} continue
        switch -- $package {
            ttrek-web-i18n {
                set packages [lmap e $entries {dict get $e package}]
                open_catalog site $initialize [lsort -unique [lsearch -all -inline -not -exact $packages $package]]
                continue
            }
            ttrek-web-admin-console - ttrek-web-shop {
                # The host installs these routes after the widget registry.
                continue
            }
        }
        set spec [dict get [::ttrek::web::core::manifest $package] mount]
        package require $package
        set options [dict getdef $config mount_options $provider {}]
        if {$callback ne {}} {set options [dict merge $options [{*}$callback $site $provider]]}
        set id [dict getdef $entry id default]
        set settings [dict getdef $config mount_settings $id {}]
        if {[dict size $settings]} {
            dict set options -config [dict merge $settings [dict getdef $options -config {}]]
        }
        # A companion declaration cannot grant access to storage or credentials.
        if {$package eq "ttrek-web-files" && [dict getdef $options -store {}] eq {}} {
            error "Supply a trusted file store for $provider"
        }
        if {$initialize && $package ni $initialized && [dict exists $spec hooks init]} {
            ::ttrek::web::core::mount_secrets $package $options
            if {[llength [dict getdef $spec bindings init {}]]} {error "Missing initialization bindings for $package"}
            [dict get $spec hooks init] $db
            lappend initialized $package
        }
        if {![dict exists $options -store]} {
            switch -- $package {
                ttrek-web-chat {
                    dict set options -store [::ttrek::web::chat::create -connection $db -scope $id]
                }
                ttrek-web-blog - ttrek-web-wiki {
                    package require thashlib
                    set kind [string range $package 10 end]
                    set domain [::thashlib::sha256 -hex [list [dict get $site app package] $provider]]
                    set store [::ttrek::web::${kind}::create -connection $db -domain $domain]
                    if {$initialize} {::ttrek::web::${kind}::ensure_root $store}
                    dict set options -store $store
                }
            }
        }
        site_mount site $provider [dict get $entry prefix] $options
    }
}
