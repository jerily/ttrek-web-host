# Only the installed package manifest can name executable hooks. Bind platform
# commands as individual arguments, never as scripts supplied by an application.
proc ::ttrek::web::host::mount_hooks {provider platform} {
    set package [lindex [split $provider @] 0]
    set spec [dict get [::ttrek::web::core::manifest $package] mount]
    set hooks {}
    dict for {name command} [dict getdef $spec hooks {}] {
        package require $package
        if {[namespace which -command $command] eq {}} {error "Unknown $package $name hook: $command"}
        set prefix [list $command]
        foreach key [dict getdef $spec bindings $name {}] {
            lappend prefix [dict get $platform $key]
        }
        dict set hooks $name $prefix
    }
    return $hooks
}

# A public master is a filename. Only validated layouts can supply template source.
proc ::ttrek::web::host::mount_config {app provider binding} {
    set settings [dict remove [dict getdef $app manifest mountSettings $provider {}] master_template]
    dict merge $settings [dict getdef $app manifest contentLayouts $provider {}] $binding
}

proc ::ttrek::web::host::mount_package {package router context} {
    package require $package
    set manifest [::ttrek::web::core::manifest $package]
    set spec [dict get $manifest mount]
    set command [dict get $spec command]
    if {![dict getdef $spec native false]} {error "Expected a native mount for $package"}
    set provider [dict get $context provider]
    if {[lindex [split $provider @] 0] ne $package} {error "Unexpected provider $provider for $package"}
    set options [dict getdef $context options {}]
    set app [dict getdef $context app {}]
    set config [mount_config $app $provider [dict getdef $options -config {}]]
    if {[dict exists $manifest inputs settings.master_template]} {
        set default [dict getdef $app layout {}]
        if {$default eq {} && [dict exists $app manifest templates layout-base.jinja]} {
            set default layout-base.jinja
        }
        set name [dict getdef $app manifest mountSettings $provider master_template $default]
        if {$name ne {} && [dict exists $context layouts]} {
            set callback [[dict get $context layouts] callback $name]
            if {$package eq "ttrek-web-payments"} {
                dict set config layout_context $callback
            } else {
                dict set options -layout-context $callback
            }
        }
        if {$package eq "ttrek-web-files"} {
            if {[dict exists $config master_template]} {
                dict set options -master-template [dict get $config master_template]
                dict set options -templates [dict get $config templates]
            }
            set config [dict remove $config master_template templates]
        }
    }
    if {$package ne "ttrek-web-prefs" && [dict size $config]} {dict set options -config $config}
    # Validate only this provider's trusted options. Never copy secrets to app,
    # layout data or the dictionaries shared with other mounts.
    ::ttrek::web::core::mount_secrets $package $options
    dict set context options $options
    set result [{*}$command $router $context]
    if {![dict exists $result service]} {error "Missing service from $provider mount"}
    return $result
}

# Standalone launchers prepare stores locally and supply the same resolved
# templates and dependencies as a project revision.
proc ::ttrek::web::host::site_mount {siteVar provider prefix options {install true}} {
    upvar 1 $siteVar site
    set package [lindex [split $provider @] 0]
    package require $package
    set manifest [::ttrek::web::core::manifest $package]
    set app [dict get $site app]
    if {[dict exists $site mounts $provider]} {error "Duplicate mount: $provider"}
    set dependencies [mount_dependencies [dict getdef $manifest mount requires {}] [dict getdef $site mounts {}]]
    if {[dict exists $manifest inputs settings.master_template]} {
        set config [dict getdef $options -config {}]
        set id [lindex [split $provider @] 1]
        set fallback [dict getdef $site config mount_settings $id master_template [dict getdef $app layout {}]]
        set name [dict getdef $config master_template $fallback]
        dict set app manifest mountSettings $provider master_template $name
        set config [dict remove $config master_template]
        if {$name ne {}} {
            set layout [::ttrek::web::adapters::mount_layout $package [dict get $site templates] $name]
            if {[dict exists $config templates]} {
                dict set config templates [dict merge [dict get $layout templates] [dict get $config templates]]
            }
            dict set app manifest contentLayouts $provider $layout
        }
        if {[dict size $config]} {dict set options -config $config} else {dict unset options -config}
    }
    set context [dict create provider $provider prefix $prefix dependencies $dependencies options $options app $app]
    if {[dict exists $site layouts]} {dict set context layouts [dict get $site layouts]}
    set router {}
    if {$install} {set router [dict get $site router]}
    set result [mount_package $package $router $context]
    dict set site mounts $provider $result
    if {[dict exists $result member]} {dict set site member_mounts $provider [dict get $result member]}
    return [dict get $result service]
}

proc ::ttrek::web::host::release_mounts {mounted} {
    release_resources [dict values $mounted]
}

# Unwind all acquired services even when one cleanup callback fails.
proc ::ttrek::web::host::release_resources {resources} {
    set failed false
    foreach resource [lreverse $resources] {
        if {[dict exists $resource release] &&
            [catch {{*}[dict get $resource release]} message options] && !$failed} {
            set failed true
            set failure $message
            set details $options
        }
    }
    if {$failed} {return -options $details $failure}
}
