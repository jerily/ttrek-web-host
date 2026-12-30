proc ::ttrek::web::host::register {package root} {::ttrek::web::core::register $package $root}

# Schema paths come from the trusted launcher. Preserve singular paths
# verbatim (they may contain spaces); the plural option is an ordered Tcl list.
proc ::ttrek::web::host::schema_paths {app} {
    if {[dict exists $app schema] && [dict exists $app schemas]} {error "Choose one launcher option: schema or schemas"}
    set paths [dict getdef $app schemas {}]
    if {[dict exists $app schema]} {set paths [list [dict get $app schema]]}
    return [lmap path $paths {file join [dict get $app root] $path}]
}

proc ::ttrek::web::host::apply_schemas {db paths} {
    foreach path $paths {::tpersist::db_apply_schema $db $path -additive true}
    ::ttrek::web::support_ids::initdb $db
}

proc ::ttrek::web::host::app_runtime {app templates} {
    set root [dict get $app root]
    set modules [lmap module [dict get $app modules] {file join $root library $module.tcl}]
    foreach plan [lreverse [dict values [dict getdef $app handler_mounts {}]]] {
        set dir [dict get $plan root]
        set modules [concat [lsort [glob -directory [file join $dir library] *.tcl]] $modules]
        set templates [dict merge [read_templates [file join $dir defaults templates]] \
            [read_templates [file join $dir templates]] $templates]
    }
    set paths [schema_paths $app]
    variable definitions
    set key [list $modules $paths [dict getdef $app mode_guard {}]]
    set cache [expr {![dict getdef $app manifest_driven false]}]
    if {$cache && [info exists definitions($key)]} {
        set runtime $definitions($key)
    } else {
        set runtime [initialize $modules {} {*}$paths]
        if {[dict exists $app mode_guard]} {dict unset runtime tables [lindex [dict get $app mode_guard] 0]}
        if {$cache} {set definitions($key) $runtime}
    }
    set templates [dict merge $templates [dict get $runtime templates]]
    dict set templates icons.jinja [::ttrek::web::components::icon_template]
    return [dict replace $runtime templates $templates appScope [dict get $app package]]
}

# Only policy inputs declared by the account package are public configuration.
proc ::ttrek::web::host::account_policy_inputs {values} {
    set inputs [dict get [::ttrek::web::core::manifest ttrek-web-user] inputs]
    set keys [lmap name [dict keys $inputs policy.*] {lindex [split $name .] 1}]
    dict filter $values key {*}$keys
}

# Load site and declared service sections using the trusted launcher defaults.
proc ::ttrek::web::host::configuration {app {file {}}} {
    package require tconfig::decrypt 1.0.2
    set root [dict get $app root]
    set sections [::tconfig::read_config [file join $root etc config.ini]]
    variable interp_defaults
    set siteDefaults $interp_defaults
    if {[dict exists $app mount_manifest]} {dict set siteDefaults manifest [dict get $app mount_manifest]}
    dict set sections site [dict merge $siteDefaults [dict get $sections site]]
    dict set sections database [dict merge {dialect sqlite} [dict getdef $sections database {}]]
    if {[dict getdef [array get ::env ENV] ENV LOCAL] eq "LOCAL"} {
        dict for {section defaults} [dict getdef $app local_defaults {}] {
            dict set sections $section [dict merge [dict get $sections $section] $defaults]
        }
    }
    if {$file ne {}} {
        set overrides [::tconfig::read_config $file]
        if {[dict exists $overrides tconfig]} {set overrides [::tconfig::load_config $file]}
        dict for {section properties} $overrides {
            if {$section eq "valkey" || ([dict exists $app mount_manifest] && [string match mount@* $section])} {
                dict set sections $section [dict merge [dict getdef $sections $section {}] $properties]
                continue
            }
            if {![dict exists $sections $section]} {error "Unknown configuration section: $section"}
            set defaults [dict get $sections $section]
            if {$section eq "user"} {
                set optional [dict filter $properties key enabled_flows default_flow login_after_email_verification \
                    registration_captcha registration_honeypot captcha_ttl captcha_length captcha_letters login_captcha_after login_captcha_window \
                    google_client_id google_redirect_uri google_client_secret]
                set defaults [dict merge $optional $defaults]
            }
            if {$section in {groups database}} {
                if {$section eq "database" && [dict exists $properties dialect] &&
                    [dict get $properties dialect] ne [dict get $defaults dialect]} {
                    set allowed [database_fields [dict get $properties dialect]]
                    set defaults [dict filter $defaults key {*}$allowed]
                }
                dict set sections $section [dict merge $defaults $properties]
            } else {
                dict set sections $section [::ttrek::web::core::options $defaults {*}$properties]
            }
        }
    }
    set config [dict merge [dict get $sections site] [dict getdef $sections payments {}] [dict getdef $sections user {}]]
    if {[dict exists $sections account]} {
        set config [dict merge $config [account_policy_inputs [dict get $sections account]]]
    }
    foreach section [dict getdef $app config_sections {}] {dict set config $section [dict get $sections $section]}
    if {[dict exists $app mount_manifest]} {
        set manifest [file join $root [dict get $config manifest]]
        set overrides [dict filter $sections key mount@*]
        if {[dict getdef $app manifest_driven false]} {
            dict set config mount_overrides $overrides
        } else {
            set config [dict merge $config [composition $manifest $overrides]]
        }
    }
    dict set config valkey [dict getdef $sections valkey {}]
    dict set config database [dict get $sections database]
    dict set config groups [dict getdef $sections groups {}]
    set mode local
    if {[dict getdef $app payments_enabled false]} {
        package require ttrek-web-payments 0.2.1
        # Only the standalone launcher may resolve environment defaults.
        foreach key {stripe_secret_key stripe_publishable_key stripe_webhook_secret} {
            if {[dict getdef $config $key {}] eq {}} {
                set name [string toupper $key]
                dict set config $key [dict getdef [array get ::env $name] $name {}]
            }
        }
        set config [dict merge $config [::ttrek::web::payments::stripe_keys [dict get $config stripe_publishable_key] [dict get $config stripe_secret_key]]]
        set mode [dict get $config mode]
    }
    set origin [dict get $config origin]
    set local [expr {$mode in {test local} && [dict get $config listen_host] in {127.0.0.1 ::1} &&
        [regexp {^http://(localhost|127\.0\.0\.1)(:[0-9]+)?$} $origin]}]
    if {!$local && ![string match https://* $origin]} {error "Set an HTTPS origin, or use loopback with test keys."}
    dict set config local $local
    dict set config data_directory [file normalize [dict get $config data_directory]]
    if {[dict getdef $app accounts_enabled false]} {
        package require ttrek-web-user 3.0.6
        ::ttrek::web::user::access_config [dict get $config groups] [dict getdef $app permissions {}]
    }
    return $config
}

# Keep public mount settings separate from native connection and policy options.
proc ::ttrek::web::host::composition {manifest overrides {options legacy}} {
    set document [::tjson::json_to_typed [::ttrek::web::core::read_text $manifest]]
    compose_mounts [file dirname $manifest] $document $overrides $options
}

proc ::ttrek::web::host::compose_mounts {root document overrides options} {
    lassign [dict get [lindex $document 1] mounts] type items
    if {$type ne "L"} {error "Expected a list of mounts"}
    set entries {}
    set settings {}
    foreach item $items {
        set fields [::ttrek::web::core::fields $item {package S} {prefix S id S settings M}]
        set package [lindex [dict get $fields package] 1]
        if {$package in {ttrek-web-reqmon ttrek-web-ratelimit}} {error "$package is reserved for the host"}
        if {$options ne "legacy"} {check_mount_package $package $options}
        set entry [dict create package $package]
        if {[dict exists $fields prefix]} {
            dict set entry prefix [lindex [dict get $fields prefix] 1]
        } elseif {$options eq "legacy"} {
            error "missing manifest field: prefix"
        }
        if {[dict exists $fields id]} {
            set id [lindex [dict get $fields id] 1]
            if {![regexp {^[a-z][a-z0-9_]{0,31}$} $id] || $id eq "default" || [dict exists $settings $id]} {
                error "Invalid or duplicate mount ID: $id"
            }
            dict set entry id $id
            set values {}
            if {[dict exists $fields settings]} {
                set values [::ttrek::web::core::mount_settings $package [dict get $fields settings]]
            }
            if {[dict exists $overrides mount@$id]} {
                set ini [::ttrek::web::core::mount_ini_settings $package [dict get $overrides mount@$id]]
                set values [dict merge $values $ini]
                dict unset overrides mount@$id
            }
            dict set settings $id $values
        } elseif {[dict exists $fields settings]} {error "Mount settings require an explicit ID for $package"}
        lappend entries $entry
    }
    if {[dict size $overrides]} {error "Unknown mount section: [lindex [dict keys $overrides] 0]"}
    if {$options ne "legacy"} {
        set entries [resolve_mounts $entries $options]
        foreach entry $entries {
            set package [dict get $entry package]
            set mount [dict get [::ttrek::web::core::manifest $package] mount]
            if {[dict getdef $options local_services false] && [dict getdef $mount handlerRoutes false]} continue
            if {$package ne "ttrek-web-shop" && ![dict getdef $mount native false]} {
                error "No standalone route installer for $package"
            }
        }
    }
    set packages [lmap entry $entries {dict get $entry package}]
    set context [component_context $root]
    set bundles [with_components $context {
        ::ttrek::web::core::bundle_selection $document $packages
    }]
    return [dict create mount_entries $entries mount_settings $settings layoutContexts [::ttrek::web::adapters::layout_contexts $document] \
        assetBundles $bundles]
}

# Resolve assets and data declared by a downloaded revision when opening the site.
proc ::ttrek::web::host::open_revision {siteVar runtimeVar app} {
    upvar 1 $siteVar site $runtimeVar runtime
    set root [dict get $app root]
    set path [file join $root [dict getdef $site config manifest [dict getdef $app mount_manifest app.json]]]
    if {[dict exists $app revision_document]} {
        set tree [dict get $app revision_document]
    } elseif {[file isfile $path]} {
        set tree [::tjson::json_to_typed -maxbytes 65536 [::ttrek::web::core::read_text $path]]
    } elseif {[dict exists $app operational_mounts]} {
        set tree {M {mounts {L {}}}}
    } else {return}
    set document [lindex $tree 1]
    if {[dict getdef $app manifest_driven false]} {
        # Include the resolved companions in placement and asset planning.
        set entries [dict get $site config mount_entries]
    } else {
        set entries [dict getdef [::tjson::typed_to_simple $tree] mounts {}]
    }
    if {![dict exists $site config assetBundles]} {
        set packages [lmap mount $entries {dict get $mount package}]
        dict set site config assetBundles [::ttrek::web::core::bundle_selection $tree $packages]
    }
    set mounts {}
    set settings {}
    set services {}
    foreach entry $entries {
        set package [dict get $entry package]
        set provider [mount_provider $entry]
        set id [dict getdef $entry id {}]
        dict set mounts $provider [dict get $entry prefix]
        set config [dict getdef $site config mount_settings $id [dict getdef $entry settings {}]]
        dict set settings $provider $config
        if {$package in {ttrek-web-reqmon ttrek-web-ratelimit}} {error "$package is reserved for the host"}
        if {$package eq "ttrek-web-admin-console"} {
            dict set services $provider [dict merge $entry [dict create settings $config]]
        }
    }
    foreach entry [dict getdef $app operational_mounts {}] {
        set package [dict get $entry package]
        if {$package ni {ttrek-web-reqmon ttrek-web-ratelimit}} {error "Unknown operational mount: $package"}
        set prefix [dict getdef $entry prefix /[string range $package 10 end]]
        set config [dict getdef $entry settings {}]
        dict set services $package [dict create package $package prefix $prefix settings $config]
        if {[dict getdef $app accounts_enabled false]} {
            dict set mounts $package $prefix
            dict set settings $package $config
        }
    }
    # Resolve declarations for this router only. Deployment configuration
    # comes from a trusted launcher, never from the application's manifest.
    set files [::ttrek::web::cdn::declarations [dict getdef $document cdn {}]]
    ::ttrek::web::cdn::validate_files $root $files
    set delivery [dict getdef $site config cdn {}]
    dict set runtime cdn [::ttrek::web::cdn::context $files $mounts [dict getdef $delivery packages {}] \
        [dict getdef $delivery origin {}] [dict getdef $delivery appPrefix {}]]
    dict set site cdnFiles $files
    dict set site placement_plan [::ttrek::web::core::placement_plan $tree $mounts $settings $root]
    # Monitoring surrounds the rate limiter, including its early 429 responses.
    if {[dict exists $services ttrek-web-ratelimit]} {
        set limiter [dict get $services ttrek-web-ratelimit]
        dict unset services ttrek-web-ratelimit
        dict set services ttrek-web-ratelimit $limiter
    }
    dict set site operational_mounts [dict values $services]
    if {[dict exists $document paymentSettled]} {
        dict set site paymentSettled [::ttrek::web::packs::node [dict get $document paymentSettled] S]
    }
    if {![dict exists $document referenceData] && ![dict exists $document presets]} {return}
    set refs [::ttrek::web::packs::node [dict getdef $document referenceData {M {}}] M]
    set presets [::ttrek::web::packs::node [dict getdef $document presets {M {}}] M]
    if {[dict size $presets] && [dict exists $runtime receiptNameDeclared]} {
        error "Preset-enabled apps reserve ttrek_preset_receipts for setup receipts"
    }
    set tables [dict get $runtime tables]
    set packs [::ttrek::web::packs::prepare $root $refs $presets $tables [dict keys $tables]]
    if {$packs eq {}} {return}
    dict set runtime packs $packs
    if {![dict size $presets]} {return}
    set router [::tpathexp::router]
    dict set site packRoutes $router
    foreach entry [::ttrek::web::packs::node [dict get $document routes] L] {
        set route [::tjson::typed_to_simple $entry]
        if {"POST" in [dict get $route methods] && [dict exists $route access permission]} {
            $router add POST [dict get $route path] [dict get $route access permission] -strict true
        }
    }
}

# Native account and payment services each have one installation per site.
proc ::ttrek::web::host::service_settings {config package} {
    foreach entry [dict getdef $config mount_entries {}] {
        if {[dict get $entry package] eq $package && [dict exists $entry id]} {
            return [dict get $config mount_settings [dict get $entry id]]
        }
    }
    return {}
}

proc ::ttrek::web::host::service_prefix {config package default} {
    foreach entry [dict getdef $config mount_entries {}] {
        if {[dict get $entry package] eq $package} {return [dict get $entry prefix]}
    }
    return $default
}

# Read application preferences once when opening a site. A catalog mount can
# supply its configured language tags as the choices for a locale preference.
proc ::ttrek::web::host::open_prefs {siteVar config} {
    upvar 1 $siteVar site
    set mounts {}
    foreach entry [dict getdef $config mount_entries {}] {
        dict lappend mounts [dict get $entry package] [dict get $entry prefix]
    }
    if {![dict exists $mounts ttrek-web-prefs]} {return}
    set prefixes [dict get $mounts ttrek-web-prefs]
    if {[llength $prefixes] != 1} {error "A site may declare only one preferences mount."}
    package require ttrek-web-prefs 0.2.0
    set sources {}
    if {[dict exists $mounts ttrek-web-i18n]} {
        package require ttrek-web-i18n
        set settings [service_settings $config ttrek-web-i18n]
        set locales [lmap tag [split [dict getdef $settings i18n_locales {}] ,] {
            ::ttrek::web::i18n::locale_tag [string trim $tag]
        }]
        dict set sources i18n_locales $locales
    }
    set path [file join [dict get $site app root] etc prefs.json]
    set definitions [::ttrek::web::prefs::definitions [::ttrek::web::core::read_text $path] \
        [service_settings $config ttrek-web-prefs] $sources]
    dict set site prefs [site_mount site ttrek-web-prefs [lindex $prefixes 0] [dict create \
        -origin [dict get $config origin] -definitions $definitions]]
}

proc ::ttrek::web::host::database_fields {dialect} {
    switch -- $dialect {
        sqlite {return {path timeout}}
        postgresql {return {host port database user password sslmode timeout encoding}}
        mysql {return {host port database user password socket ssl_ca ssl_capath ssl_cert ssl_key ssl_cipher}}
        default {error "Database dialect must be sqlite, postgresql or mysql."}
    }
}

# Adapt the trusted [database] configuration to the selected tpersist driver.
proc ::ttrek::web::host::database_options {app config initialize} {
    set settings [dict getdef $config database {}]
    set dialect [dict getdef $settings dialect sqlite]
    set allowed [database_fields $dialect]
    set options {}
    dict for {key value} [dict remove $settings dialect] {
        if {$key ni $allowed} {error "Unknown $dialect database option: $key"}
        if {$value ne {}} {dict set options -$key $value}
    }
    if {$dialect eq "sqlite"} {
        set path [dict getdef $options -path [dict getdef $app database {}]]
        if {$path eq {}} {error "Configure a SQLite database path."}
        return [dict create db_dialect sqlite sqlite_path [file join [dict get $config data_directory] $path] \
            sqlite_timeout [dict getdef $options -timeout 5000] sqlite_wal $initialize]
    }
    if {![dict exists $options -database]} {error "Configure the $dialect database name."}
    if {$dialect eq "mysql"} {dict set options -isolation readcommitted}
    return [dict create db_dialect $dialect $dialect $options]
}

proc ::ttrek::web::host::keys {directory db existingFile initialize} {
    set file [file join $directory accounts.keys]
    if {$initialize && ![file exists $file]} {
        if {$existingFile || [llength [::tpersist::db_tables $db]]} {error "Restore the account key file for this database."}
        set bundle [dict create aead [::tink::aead::create_keyset AES256_GCM] mac [::tink::mac::create_keyset HMAC_SHA256] \
            email_hash_salt [::ttrek::web::user::random_token]]
        set fd [open $file {WRONLY CREAT EXCL} 0600]
        try {puts $fd $bundle} finally {close $fd}
    }
    return [::ttrek::web::core::read_text $file]
}

proc ::ttrek::web::host::install_guard {siteVar app config initialize} {
    upvar 1 $siteVar site
    set db [dict get $site db]
    if {[dict exists $app mode_guard]} {
        lassign [dict get $app mode_guard] table key value field
        set condition [::tpersist::db_eq [::tpersist::db_col $key] [::tpersist::db_value $value]]
        set update [::tpersist::db_values [::tpersist::db_update $table] [list $key $value]]
        dict set site lock [::tpersist::db_where $update $condition]
        if {$initialize} {
            ::tpersist::db_transaction $db {
                set insert [::tpersist::db_values [::tpersist::db_insert $table] [list $key $value $field [dict get $config mode]]]
                if {[::tpersist::db_dialect $db] eq "mysql"} {
                    # A duplicate is acceptable only if the requested guard already exists.
                    try {::tpersist::db_execute $db $insert} trap {TDBC CONSTRAINT_VIOLATION 23000 MYSQL 1062} {} {}
                } else {
                    ::tpersist::db_execute $db [::tpersist::db_on_conflict $insert [list $key] {}]
                }
                set q [::tpersist::db_where [::tpersist::db_select $table -columns $field] $condition]
                set row [lindex [dict get [::tpersist::db_execute $db $q] rows] 0]
                if {[dict get $row $field] ne [dict get $config mode]} {error "Use a separate database for each Stripe mode."}
            }
        }
    }
}

proc ::ttrek::web::host::open_accounts {siteVar config initialize bundle} {
    upvar 1 $siteVar site
    set app [dict get $site app]
    set db [dict get $site db]
    set templates [dict get $site templates]
    set policy [dict create tenant [dict get $app package] db_dialect [::tpersist::db_dialect $db]]
    set secrets [dict create aead_keyset [dict get $bundle aead] mac_keyset [dict get $bundle mac] \
        email_hash_salt [dict get $bundle email_hash_salt] google_client_secret [dict getdef $config google_client_secret {}]]
    if {[dict get $config local]} {
        set policy [dict merge $policy {require_https_origin false secure_cookies false
            require_email_delivery false show_verification_codes true}]
    }
    set policy [dict merge $policy [dict get $app accountPolicy] [dict filter $config key registration_honeypot registration_captcha captcha_ttl captcha_length captcha_letters login_captcha_after login_captcha_window]]
    set users [dict create account_home [dict get $app account_home] origin [dict get $config origin] title [dict get $app title] issuer [dict get $app title] \
        email_from [dict get $config email_from] \
        email_region [dict get $config email_region] email_enabled [expr {[dict get $config email_from] ne {}}]]
    set users [dict merge [dict filter $config key enabled_flows default_flow login_after_email_verification google_client_id google_redirect_uri] \
        $users [service_settings $config ttrek-web-user]]
    set prefix [service_prefix $config ttrek-web-user [dict getdef $app shopMounts ttrek-web-user /user]]
    if {[dict exists $app account_menu_template]} {
        dict set users templates menu.html.jinja [dict get $templates [dict get $app account_menu_template]]
    }
    set options [dict create -connection $db -policy $policy -config $users -secret_config $secrets]
    if {[service_prefix $config ttrek-web-team {}] ne {}} {
        package require ttrek-web-team 0.3.4
        set tables [::ttrek::web::team::tables $db]
        dict set site teamTables $tables
        dict lappend options -membership-providers [list ::ttrek::web::team::membership_provider $tables]
    }
    set auth [site_mount site ttrek-web-user $prefix $options]
    dict set site auth $auth
    dict set site store [dict get $auth -store]
    if {[dict exists $site teamTables]} {
        dict set site runtime teamPersist [list ::ttrek::web::team::workspace_persist [dict get $site store] $tables]
    }
    if {$initialize} {::ttrek::web::user::sync_access [dict get $site store] [dict get $config groups] [dict getdef $app permissions {}]}
}

# Mount application-owned copy and merge overrides for package-owned pages.
proc ::ttrek::web::host::open_catalog {siteVar initialize packages} {
    upvar 1 $siteVar site
    package require ttrek-web-i18n 0.2.0
    set app [dict get $site app]
    set db [dict get $site db]
    set store [::ttrek::web::i18n::create -connection $db -domain [dict get $app package] -title [dict get $app title]]
    if {$initialize} {
        ::ttrek::web::i18n::initdb $db
        ::ttrek::web::i18n::sync $store [file join [dict get $app root] i18n] [concat $packages {ttrek-web-i18n ttrek-web-core ttrek-web-host ttrek-web-adapters ttrek-web-widgets}]
    }
    set config [dict get $site config]
    set settings [dict merge {i18n_locales en} [service_settings $config ttrek-web-i18n]]
    set prefix [service_prefix $config ttrek-web-i18n /i18n]
    set mount [site_mount site ttrek-web-i18n $prefix [dict create -store $store \
        -widget-templates [dict get $site templates] -config $settings]]
    dict set site catalog_mount $mount
    if {[dict exists $site widgets]} {
        [dict get $site widgets] register ttrek-web-i18n $mount
        dict set site elements [dict merge [dict get $site elements] [::ttrek::web::widgets::catalog {ttrek-web-i18n}]]
    }
}

proc ::ttrek::web::host::settle_payment {runtime db handler uid checkout} {
    if {[dict exists $runtime shopMounts]} {
        ::ttrek::web::shop::settled [list ::ttrek::web::host::request_data $db $runtime true] [dict create id $uid] $checkout
    }
    if {$handler eq {}} return
    set result [run $runtime $handler {method POST} [dict create checkout_id $checkout status succeeded] [dict create id $uid] $db true]
    if {([dict exists $result statusCode] && [dict get $result statusCode] >= 400) ||
        ([string is integer -strict [lindex $result 0]] && [lindex $result 0] >= 400)} {
        error "Application payment settlement failed"
    }
}

proc ::ttrek::web::host::open_payments {siteVar config} {
    upvar 1 $siteVar site
    set app [dict get $site app]
    set store [dict get $site store]
    dict set site public_key [dict get $config stripe_publishable_key]
    set paymentConfig [dict merge [service_settings $config ttrek-web-payments] \
        [dict filter $config key stripe_publishable_key stripe_usage checkout_fields]]
    if {[dict get $config custom_fields] ne {} || [dict get $config checkout_fields] eq "custom"} {
        dict set paymentConfig custom_fields [dict get $config custom_fields]
    }
    if {[dict exists $site member_mounts ttrek-web-address-book]} {
        dict set paymentConfig billing_addresses [list ::ttrek::web::address_book::billing_choices $store]
    }
    dict set paymentConfig title [dict get $app title]
    set callbacks {}
    if {[dict exists $site paymentSettled] || [dict exists $app shopMounts]} {
        dict set callbacks -payment_settled [list ::ttrek::web::host::settle_payment [dict get $site runtime] [dict get $site db] [dict getdef $site paymentSettled {}]]
    }
    set prefix [service_prefix $config ttrek-web-payments [dict getdef $app shopMounts ttrek-web-payments /billing]]
    dict set site payments [site_mount site ttrek-web-payments $prefix [dict create {*}$callbacks \
        -store $store -config $paymentConfig -secret_config [dict filter $config key stripe_secret_key stripe_webhook_secret]] \
        [expr {[dict exists $app shopMounts] || [dict getdef $app manifest_driven false]}]]
}

proc ::ttrek::web::host::layout_fragments {registry request context plan} {
    $registry fragments $plan $request $context
}

proc ::ttrek::web::host::read_templates {directory {prefix {}}} {
    set templates {}
    foreach tail [glob -nocomplain -tails -directory $directory *] {
        set path [file join $directory $tail]
        set name $prefix$tail
        if {[file type $path] eq "directory"} {
            set templates [dict merge $templates [read_templates $path $name/]]
        } elseif {[file isfile $path] && [file extension $tail] eq ".jinja"} {
            dict set templates $name [::ttrek::web::core::read_text $path]
        }
    }
    return $templates
}

# Bind each router to the assets included with its own app download.
proc ::ttrek::web::host::component_context {appRoot} {
    set directory [file join [file normalize $appRoot] ttrek-export components]
    if {![file isdirectory $directory]} {set directory {}}
    list $directory [::ttrek::web::core::component_version $appRoot]
}

proc ::ttrek::web::host::with_components {context script} {
    lassign $context directory version
    tailcall ::ttrek::web::components::with_root $directory [list ::ttrek::web::components::with_version $version $script]
}

# Open account, database and application services before installing routes.
proc ::ttrek::web::host::open_site {app config initialize} {
    set context [component_context [dict get $app root]]
    # Keep expanded launcher credentials out of Tcl's errorInfo.
    with_components $context {open_site_version $app $config $initialize $context}
}

# Keep the catalog bound for native preparation, including custom launcher mounts.
proc ::ttrek::web::host::open_site_version {app config initialize componentContext} {
    variable widgetLimit
    package require ttrek-web-user 3.0.6
    package require ttrek-web-widgets 0.2.0
    package require tpathexp 1.2
    package require topenapi 0.2.0
    variable interp_defaults
    set limits [interp_limits {*}[dict filter $config key {*}[dict keys $interp_defaults]]]
    set root [dict get $app root]
    set directory [dict get $config data_directory]
    set accounts [dict getdef $app accounts_enabled false]
    set payments [dict getdef $app payments_enabled false]
    if {$payments && !$accounts} {error "The payments mount requires accounts."}
    if {$payments} {package require ttrek-web-payments 0.2.1}
    set paths {}
    set mountSettings {}
    foreach entry [dict getdef $config mount_entries {}] {
        dict set paths [dict get $entry package] [dict get $entry prefix]
        set id [dict getdef $entry id {}]
        dict set mountSettings [mount_provider $entry] [dict getdef $config mount_settings $id [dict getdef $entry settings {}]]
    }
    set accountPolicy [account_policy_inputs $config]
    set policies [dict create ttrek-web-user $accountPolicy]
    dict set app manifest inputRequirements [::ttrek::web::core::validate_mount_inputs $mountSettings $policies]
    # Keep the standalone registration default for apps without a profile configuration.
    if {![dict size $accountPolicy]} {dict set accountPolicy collect_names true}
    dict set app accountPolicy $accountPolicy
    if {[dict exists $paths ttrek-web-shop]} {
        package require ttrek-web-shop
        set shopRoot [::ttrek::web::core::directory ttrek-web-shop]
        if {![dict exists $app handler_mounts ttrek-web-shop]} {
            dict set app schemas [concat [schema_paths $app] [list [file join $shopRoot sql shop.json]]]
            dict unset app schema
        }
        dict set app shopMounts $paths
        dict set app shopSettings [service_settings $config ttrek-web-shop]
    }
    set options [database_options $app $config $initialize]
    set dialect [dict get $options db_dialect]
    if {$accounts} {
        # Resolve the session backend before creating files or applying any schema.
        ::tsession::require_backend [dict create db_dialect $dialect]
    }
    if {![file isdirectory $directory]} {
        file mkdir $directory
        file attributes $directory -permissions 0700
    }
    set existingFile false
    if {$dialect eq "sqlite"} {
        package require tpersist-sqlite 0.1.9
        set existingFile [file exists [dict get $options sqlite_path]]
    }
    try {
        set db [::tpersist::db_connect_config $options]
    } trap {TPERSIST DRIVER} {message opts} {
        return -options $opts $message
    } on error {message opts} {
        # Native drivers may include connection properties in their diagnostic.
        if {$dialect ne "sqlite"} {error "Could not open the configured $dialect database."}
        return -options $opts $message
    }
    # A launcher may bind credentials to its one-time preparation callback.
    set prepare [dict getdef $app prepare_site {}]
    dict unset app prepare_site
    dict unset app local_defaults
    set site [dict create app [dict remove $app revision_document] db $db config [dict remove $config \
        stripe_secret_key stripe_webhook_secret google_client_secret database valkey account_keys mount_options providers prepare_site local_defaults]]
    try {
        set endpoint [dict getdef $config valkey {}]
        if {[dict getdef $endpoint host {}] ne {} || [dict getdef $endpoint path {}] ne {}} {
            package require ttrek-web-host::valkey
            dict set site valkey [::ttrek::web::host::Valkey new $endpoint]
            set appId [dict getdef $endpoint app_id {}]
            set backend [list [dict get $site valkey] execute]
            foreach scope {a m r} {
                if {$appId eq {}} {
                    # Existing standalone installations use their package tenant.
                    set name [binary encode hex [encoding convertto utf-8 [dict get $app package]]]
                    set cache [list ::ttrek::web::adapters::safe_interp_cache $backend "standalone:$name:$scope:" [dict get $app package]]
                } else {
                    if {$appId eq "0"} {error "app_id must be positive"}
                    set cache [::ttrek::web::adapters::cache_binding $backend $appId $scope [dict get $app package]]
                }
                dict set site cache $scope $cache
            }
        }
        set runtime [app_runtime $app [read_templates [file join $root templates]]]
        if {[dict exists $app shopMounts]} {
            dict set runtime shopMounts [dict get $app shopMounts]
            set schema [::tpersist::db_read_schema [file join $shopRoot sql shop.json]]
            dict set runtime shopTables [lmap table [dict get $schema tables] {dict get $table name}]
            if {![dict exists $app handler_mounts ttrek-web-shop]} {
                set views [dict merge [read_templates [file join $shopRoot defaults templates]] [read_templates [file join $shopRoot templates]] [dict get $runtime templates] [::ttrek::web::widgets::presentation_templates]]
                dict set runtime templates $views
                set routes [::ttrek::web::core::read_text [file join $shopRoot library shop-routes.tcl]]
                dict append runtime source "\n" $routes "\n" [list set ::app::mount_paths [dict get $app shopMounts]]
            }
        }
        if {[dict exists $app mount_paths]} {
            dict append runtime source "\n" [list set ::app::mount_paths [dict get $app mount_paths]]
        }
        dict set runtime interp_limits $limits
        open_revision site runtime $app
        if {$accounts} {
            if {[dict exists $config account_keys]} {
                set bundle [dict get $config account_keys]
            } else {set bundle [keys $directory $db $existingFile $initialize]}
        }
        if {$initialize} {
            if {$accounts} {::ttrek::web::user::initdb $db [dict create db_dialect $dialect]}
            if {$payments} {::ttrek::web::payments::initdb $db}
            set paths [schema_paths $app]
            if {$dialect in {sqlite postgresql}} {
                ::tpersist::db_transaction $db {
                    if {[dict exists $app protected]} {standalone::create_tables $db $app $runtime}
                    apply_schemas $db $paths
                }
            } else {apply_schemas $db $paths}
        }
        install_guard site $app $config $initialize
        set router [RevisionRouter new $componentContext [dict getdef $runtime cdn {}]]
        dict set site router $router
        set templates [dict get $runtime templates]
        set bundles [dict getdef $site config assetBundles {}]
        ::ttrek::web::core::install_component_routes $router
        dict set runtime assetBundles $bundles
        dict set runtime componentContext $componentContext
        set providers [dict getdef $config layoutContexts {}]
        if {[dict size $providers]} {
            set templates [dict merge $templates [::ttrek::web::widgets::presentation_templates]]
        }
        dict set site templates $templates
        dict set runtime templates $templates
        set images [bundled_images $root]
        if {[dict size $images]} {
            dict set runtime imageUrls [dict get $images urls]
            dict set site imageFiles [dict get $images files]
        }
        if {[dict exists $config mount_settings]} {
            dict append runtime source "\n" [list set ::app::mount_settings [dict get $config mount_settings]] "\n"
        }
        if {[dict size $providers]} {
            dict set runtime pageProviders [::ttrek::web::adapters::layout_pages $providers $templates]
            if {[dict getdef $config executor {}] ne {}} {
                set runLayout [dict get $config providers layout]
                if {$runLayout eq {}} {error "A custom executor requires a layout provider"}
            } else {
                set child [app_interp $runtime]
                try {
                    foreach provider [lsort -unique [dict values $providers]] {
                        ::ttrek::web::adapters::check_handler $child $provider
                    }
                } finally {interp delete $child}
                set runLayout [list ::ttrek::web::host::run_layout $runtime $db]
            }
            dict set site layouts [::ttrek::web::adapters::LayoutContexts new [dict get $runtime pageProviders] $runLayout $widgetLimit]
        }
        dict set site runtime $runtime
        dict for {action spec} [dict getdef $app assets {}] {
            lassign $spec filename mime
            dict set site assets $action [list $mime [::ttrek::web::core::read_text [file join $root $filename]]]
        }
        if {$accounts} {open_accounts site $config $initialize $bundle}
        foreach entry [dict getdef $config mount_entries {}] {
            if {[dict get $entry package] ne "ttrek-web-address-book"} continue
            package require ttrek-web-address-book
            if {!$accounts} {error "The address book requires accounts."}
            if {$initialize} {::ttrek::web::address_book::initdb $db}
            set prefix [dict get $entry prefix]
            set settings [service_settings $config ttrek-web-address-book]
            set options {}
            if {[dict size $settings]} {set options [list -config $settings]}
            site_mount site ttrek-web-address-book $prefix $options
        }
        if {$payments} {
            open_payments site $config
        }
        open_prefs site $config
        if {[dict getdef $app manifest_driven false]} {open_companions site $config $initialize}
        if {[dict exists $app operations]} {
            set operations [::ttrek::web::core::read_operations [file join $root [dict get $app operations]] {}]
            dict for {action operation} $operations {
                dict set site validators $action [::topenapi::compile $operation]
            }
        }
        set auth [dict getdef $site auth {}]
        set authorize {}
        if {$accounts} {set authorize [list ::ttrek::web::user::widget_access $auth]}
        set registry [::ttrek::web::widgets::Registry new $authorize]
        dict set site widgets $registry
        set widgetPackages [dict getdef $app widgets {}]
        # Register native widget exports with their own mounted service.
        dict for {provider mount} [dict getdef $site mounts {}] {
            set package [lindex [split $provider @] 0]
            if {$provider ni $widgetPackages && [dict exists [::ttrek::web::core::manifest $package] widgets]} {
                lappend widgetPackages $provider
            }
        }
        foreach provider $widgetPackages {
            if {$provider eq "ttrek-web-user"} {
                $registry register $provider $auth -templates [dict get $auth -templates]
            } elseif {[dict exists $site mounts $provider]} {
                set mount [dict get $site mounts $provider]
                $registry register $provider [dict get $mount service] -connection [dict getdef $mount connection $db] \
                    -templates [dict getdef $mount templates {}]
            } else {
                $registry register $provider $auth -connection $db -templates $templates
            }
        }
        dict set site elements [::ttrek::web::widgets::catalog $widgetPackages]
        if {[dict exists $app shopMounts]} {
            $registry register ttrek-web-shop {}
            dict set site elements [dict merge [dict get $site elements] [::ttrek::web::widgets::mounted_elements ttrek-web-shop]]
        }
        if {$prepare ne {}} {set site [{*}$prepare $site $initialize]}
        foreach entry [dict getdef $site operational_mounts {}] {
            set package [dict get $entry package]
            set prefix [dict get $entry prefix]
            set settings [dict get $entry settings]
            if {$package eq "ttrek-web-admin-console"} {
                package require $package
                if {$auth eq {}} {error "$package requires an account mount"}
                site_mount site $package@[dict getdef $entry id admin] $prefix [dict create -settings $settings]
            } else {
                set ns ::ttrek::web::[string range $package 10 end]
                package require $package 0.4.0
                if {![dict exists $site valkey]} {error "Configure a cache endpoint for $package"}
                set scope [expr {$package eq "ttrek-web-reqmon" ? "m" : "r"}]
                set service [${ns}::mount $router -prefix $prefix -settings $settings -user $auth -cache [dict get $site cache $scope]]
                if {$auth eq {}} continue
                $registry register $package $service
                dict set site elements [dict merge [dict get $site elements] [::ttrek::web::widgets::mounted_elements $package]]
            }
        }
        set placementRender [list ::ttrek::web::host::layout_fragments $registry]
        if {[dict exists $app shopMounts]} {set placementRender [list ::ttrek::web::host::shop_layout $site]}
        $router placement_context [dict create placement_plan [dict getdef $site placement_plan {}] placement_render $placementRender placement_elements [dict get $site elements]]
        if {[dict exists $site layouts]} {
            set widget {}
            set fragments {}
            if {[dict exists $site widgets]} {
                set widget [list ::ttrek::web::adapters::widget_command [dict get $site elements]]
                set fragments [list ::ttrek::web::host::layout_fragments [dict get $site widgets]]
                if {[dict exists $app shopMounts]} {set fragments [list ::ttrek::web::host::shop_layout $site]}
            }
            set currentUser {}
            set checkPermission {}
            if {[dict exists $site auth]} {
                set currentUser [list ::ttrek::web::user::current_user [dict get $site auth]]
                set checkPermission [list ::ttrek::web::user::has_permission [dict get $site auth -store]]
            }
            [dict get $site layouts] bind $currentUser [dict getdef $site prefs {}] $widget $fragments $checkPermission
        }
        if {[dict exists $app shopMounts] && ![dict exists $app handler_mounts ttrek-web-shop]} {install_shop_routes site}
        if {[dict getdef $app manifest_driven false]} {prepare_application_routes site}
        routes $site $router
    } on error {message opts} {
        close_site $site
        return -options $opts $message
    }
    return $site
}

# Release application mounts and all host-owned resources.
proc ::ttrek::web::host::close_site {site} {
    if {[dict getdef $site embedded false]} {return}
    if {[dict exists $site valkey]} {[dict get $site valkey] destroy}
    if {[dict exists $site packRoutes]} {[dict get $site packRoutes] destroy}
    if {[dict exists $site layouts]} {[dict get $site layouts] destroy}
    if {[dict exists $site app release_site]} {{*}[dict get $site app release_site] $site}
    if {[dict exists $site router]} {[dict get $site router] destroy}
    if {[dict exists $site widgets]} {[dict get $site widgets] destroy}
    foreach validator [dict values [dict getdef $site validators {}]] {$validator destroy}
    set failed [catch {release_mounts [dict getdef $site mounts {}]} message opts]
    unset -nocomplain ::ttrek::web::host::shopExpiryCursor([dict get $site db])
    ::tpersist::db_disconnect [dict get $site db]
    if {$failed} {return -options $opts $message}
}

# The server logs errorInfo on worker startup failures. Set the private
# arguments separately so the failing command contains only a variable name.
proc ::ttrek::web::host::worker_script {bootstrap open config} {
    set load [expr {$bootstrap eq {} ? [list package require -exact ttrek-web-host [package provide ttrek-web-host]] : [list source $bootstrap]}]
    join [list [list set auto_path $::auto_path] $load \
        [list set ::ttrek::web::host::startup [list $open $config]] ::ttrek::web::host::worker] \n
}

proc ::ttrek::web::host::worker {} {
    variable startup
    lassign $startup open config
    unset startup
    variable site [{*}$open $config false]
}

proc ::ttrek::web::host::dispatch_request {site request context {prepare {}}} {
    if {[llength $prepare]} {
        if {[dict exists $site router]} {error "A standalone site already owns a router"}
        return [dispatch_embedded $site $request $context $prepare]
    }
    if {[dict getdef $site embedded false]} {error "An embedded application needs a request plan provider"}
    set router [dict get $site router]
    if {![dict exists $site catalog_mount]} {
        return [::ttrek::web::user::with_request [dict get $request method] [list $router dispatch $request $context]]
    }
    set mount [dict get $site catalog_mount]
    set context [dict merge $context [::ttrek::web::i18n::request_context $mount $request [dict getdef $site prefs {}]]]
    ::ttrek::web::user::with_request [dict get $request method] {
        try {
            set context [::ttrek::web::i18n::page_context $mount $request $context]
            set response [$router dispatch $request $context]
            if {[dict exists $context i18n_placements]} {
                set response [::ttrek::web::i18n::page_result [dict get $context i18n_placements] $response]
            }
            return $response
        } trap {WEB I18N 403} {message} {
            return [::ttrek::web::core::response 403 $message text/plain]
        } finally {
            if {[dict exists $context i18n_placements]} {[dict get $context i18n_placements] destroy}
        }
    }
}

proc ::ttrek::web::host::respond {context request} {
    variable site
    set origin [dict get $site config origin]
    if {![string equal -nocase [::ttrek::web::core::header $request host] [lindex [split $origin /] 2]]} {
        set result [::ttrek::web::core::response 403 [::ttrek::web::i18n::display_message ttrek-web-host {} {Use the configured origin.}] text/plain]
    } else {
        dict set request method [dict get $request httpMethod]
        try {
            set result [dispatch_request $site $request $context]
        } on error {message options} {
            puts stderr "web host: request failed\n[dict get $options -errorinfo]"
            set result [::ttrek::web::core::response 500 [::ttrek::web::i18n::display_message ttrek-web-host {} {Internal server error.}] text/plain]
        }
    }
    # A native mount can take ownership of the connection with open_stream.
    if {[dict getdef $result streamed false]} {return}
    ::twebserver::return_response [dict get $context conn] $result
}

# Reconcile the app's scheduled job and independently retry its background work.
proc ::ttrek::web::host::tick {site} {
    if {[dict exists $site payments] && [dict getdef $site app shopSettings expire_reservations false] && [catch {expire_shop_orders $site}]} {
        puts stderr {web host: shop reservation expiry failed}
    }
    if {[dict exists $site app job] && [catch {run_job $site}]} {
        puts stderr {web host: scheduled job failed}
    }
    if {[dict exists $site maintenance] && [catch {{*}[dict get $site maintenance]}]} {
        puts stderr {web host: background maintenance failed}
    }
    variable timer [after 60000 [list ::ttrek::web::host::tick $site]]
}

proc ::ttrek::web::host::startup_message {title site} {
    set config [dict get $site config]
    set origin [dict get $config origin]
    set message "$title is listening at $origin"
    if {![dict exists $site payments] || ![dict getdef $config local false] || [dict getdef $config mode {}] ne "test"} {
        return $message
    }
    foreach mount [dict getdef $config mount_entries {}] {
        if {[dict get $mount package] ne "ttrek-web-payments"} {continue}
        set path "[string trimright [dict get $mount prefix] /]/webhook"
        set route [[dict get $site router] match POST $path]
        if {[dict getdef $route expression {}] ne $path} {continue}
        append message "\nTo receive Stripe sandbox events, keep this running in another terminal with STRIPE_SECRET_KEY set to the app's test key.\n"
        append message [format {  STRIPE_API_KEY="$STRIPE_SECRET_KEY" stripe listen --forward-to %s%s} $origin $path]
        append message "\n" {Use the listener's signing secret for STRIPE_WEBHOOK_SECRET or the INI's [payments] stripe_webhook_secret override. Restart the app if you change it.}
        break
    }
    return $message
}

proc ::ttrek::web::host::serve {title bootstrap configure open argv} {
    if {$argv eq {--help}} {puts "$title ?--config file?"; return}
    set options [::ttrek::web::core::options {--config {}} {*}$argv]
    set config [{*}$configure [dict get $options --config]]
    serve_config $title $bootstrap $open $config
}

proc ::ttrek::web::host::serve_config {title bootstrap open config} {
    package require twebserver 1.47.60
    set master [{*}$open $config true]
    try {
        set init [worker_script $bootstrap $open $config]
        set server [::twebserver::create_server [dict create rootdir [pwd]] ::ttrek::web::host::respond $init]
        try {
            ::twebserver::listen_server -http -host [dict get $config listen_host] -num_threads 2 $server [dict get $config port]
            if {[dict exists $master app job] || [dict exists $master maintenance] || [dict getdef $master app shopSettings expire_reservations false]} {variable timer [after 0 [list ::ttrek::web::host::tick $master]]}
            puts [startup_message $title $master]
            flush stdout
            ::twebserver::wait_signal
        } finally {
            if {[info exists timer]} {after cancel $timer}
            ::twebserver::destroy_server $server
        }
    } finally {close_site $master}
}
