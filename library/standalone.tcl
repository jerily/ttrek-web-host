# This policy is loaded only by a local launcher, after the embedded host
# has taken its own path. Package commands come from installed manifests.
namespace eval ::ttrek::web::host::standalone {
    namespace path ::ttrek::web::host
}

proc ::ttrek::web::host::standalone::configure {configVar appVar fields} {
    upvar 1 $configVar config $appVar app
    set protected {}
    foreach item [lindex [dict getdef $fields memberWriteProtectedTables {}] 1] {
        lassign $item type name
        if {$type ne "S" || ![regexp {^[a-z][a-z0-9_]*$} $name] || $name in $protected} {
            error "Invalid or duplicate protected table: $name"
        }
        lappend protected $name
    }
    if {[llength $protected] && ![dict get $app accounts_enabled]} {
        error "Member-write protection requires accounts"
    }
    dict set app protected $protected
    if {[dict size [dict get $config layoutContexts]] && ![dict exists $app layout]} {
        dict set app layout [lindex [dict keys [dict get $config layoutContexts]] 0]
    }
    dict set config collect_names true
    if {[dict get $app payments_enabled]} {
        set enabled false
        foreach key {stripe_publishable_key stripe_secret_key stripe_webhook_secret} {
            set envName [string toupper $key]
            if {[info exists ::env($envName)] && $::env($envName) ne {}} {
                dict set config $key $::env($envName)
                set enabled true
            }
        }
        dict set app payments_enabled $enabled
    }
}

# Keep all declared mounts for route validation, assets and localization.
# Only the native providers with a usable backend go to the companion installer.
proc ::ttrek::web::host::standalone::plan {configVar appVar} {
    upvar 1 $configVar config $appVar app
    set files {}
    set native {}
    set editors {}
    set paths {}
    set routes [dict get $app app_routes]
    dict set app application_schemas [schema_paths $app]
    foreach entry [dict get $config mount_entries] {
        set package [dict get $entry package]
        set provider [mount_provider $entry]
        set prefix [dict get $entry prefix]
        set id [dict getdef $entry id default]
        set manifest [::ttrek::web::core::manifest $package]
        set mount [dict get $manifest mount]
        dict set paths $provider $prefix
        if {[dict getdef $mount handlerRoutes false]} {
            package require $package
            set plan [[dict get $mount command] -prefix $prefix]
            dict set app handler_mounts $package $plan
            set root [dict get $plan root]
            dict lappend app schemas {*}[lsort [glob -nocomplain -directory [file join $root sql] *.json]]
            foreach route [dict get $plan routes] {
                foreach method [dict get $route methods] {
                    set spec [dict create id [list $package [dict get $route id]] package $package method $method \
                        path [dict get $route path] handler [lindex [dict get $route handler] 0] access [dict getdef $route access {}]]
                    if {[dict exists $route operations $method]} {
                        dict set spec operation_file [file join $root [dict get $route operations $method]]
                    }
                    lappend routes $spec
                }
            }
        } elseif {$package eq "ttrek-web-payments" && ![dict get $app payments_enabled]} {
            dict set app unavailable $provider [dict get $mount hooks unavailable]
        } elseif {$package eq "ttrek-web-files"} {
            lappend files $entry
        } else {
            if {[dict exists $mount editor] && [dict exists $manifest inputs settings.content_dir]} {
                dict set editors $prefix $provider
                set settings [dict merge [dict create content_dir [dict get $manifest inputs settings.content_dir default]] \
                    [dict getdef $config mount_settings $id {}]]
                dict set app manifest mountSettings $provider $settings
            }
            lappend native $entry
        }
    }
    foreach file $files {
        set parent [file dirname [dict get $file prefix]]
        if {![dict exists $editors $parent]} continue
        set editor [dict get $editors $parent]
        if {[dict exists $app manifest editorLibraries $editor]} {error "Multiple file libraries for $editor"}
        set provider [mount_provider $file]
        dict set app manifest editorLibraries $editor $provider
        dict set app manifest fileParents $provider $editor
    }
    dict set app mount_paths $paths
    dict set app app_routes $routes
    dict set app prepare_site ::ttrek::web::host::standalone::prepare
    dict set app release_site ::ttrek::web::host::standalone::release
    dict set app bind_services ::ttrek::web::host::standalone::bindings
    dict set config companion_entries [concat $files $native]
    dict set config providers mount_options ::ttrek::web::host::standalone::options
}

# Use the editor's provision and filePolicy hooks with the same store as its routes.
proc ::ttrek::web::host::standalone::content_store {site provider} {
    package require thashlib
    set package [lindex [split $provider @] 0]
    package require $package
    set kind [string range $package 10 end]
    set domain [::thashlib::sha256 -hex [list [dict get $site app package] $provider]]
    ::ttrek::web::${kind}::create -connection [dict get $site db] -domain $domain
}

proc ::ttrek::web::host::standalone::options {site provider} {
    lassign [split $provider @] package id
    set app [dict get $site app]
    set options {}
    if {$package eq "ttrek-web-files"} {
        if {$id eq {}} {set id default}
        set store [::ttrek::web::files::create -connection [dict get $site db] -scope $id \
            -storage-id local -bucket files -data-directory [dict get $site config data_directory]]
        dict set options -store $store
        if {[dict exists $app manifest fileParents $provider]} {
            set parent [dict get $app manifest fileParents $provider]
            set hooks [mount_hooks $parent {contentStore ::ttrek::web::host::standalone::content_store}]
            dict set options -read-authorize [{*}[dict get $hooks filePolicy] $site $parent [dict get $site auth] $store]
        }
    }
    if {[dict exists $app manifest editorLibraries $provider]} {
        set library [dict get $app manifest editorLibraries $provider]
        dict set options -files [dict get $site mounts $library service]
        dict set options -navigation [list [list my_files [dict get $app mount_paths $library]]]
    }
    return $options
}

proc ::ttrek::web::host::standalone::provision {site provider} {
    set app [dict get $site app]
    set root [dict get $app root]
    set dir $root
    foreach part [file split [dict get $app manifest mountSettings $provider content_dir]] {
        if {$part in {. ..} || [file pathtype $part] ne "relative"} {error "Invalid content directory"}
        set dir [file join $dir $part]
        if {[file exists $dir] && [file type $dir] eq "link"} {error "Unexpected content directory link"}
    }
    set hooks [mount_hooks $provider {contentStore ::ttrek::web::host::standalone::content_store}]
    set import [{*}[dict get $hooks provision] $app $site $provider]
    if {$import ne {}} {{*}$import}
}

proc ::ttrek::web::host::standalone::prepare {site initialize} {
    set app [dict get $site app]
    set router [dict get $site router]
    if {$initialize} {
        foreach provider [dict keys [dict getdef $app manifest mountSettings {}]] {provision $site $provider}
    }
    dict for {provider mount} [dict getdef $site member_mounts {}] {
        if {[lindex [split $provider @] 0] eq "ttrek-web-files"} {
            set service [dict get $site mounts $provider service]
            dict set site member_mounts $provider request_service [list ::ttrek::web::host::standalone::files $service]
        }
    }
    dict for {package plan} [dict getdef $app handler_mounts {}] {
        dict for {path handler} [dict getdef $plan stylesheets {}] {
            $router add {GET HEAD} $path $handler -strict true
        }
        if {[dict exists [::ttrek::web::core::manifest $package] mount hooks widgetRender]} continue
        if {![dict exists [::ttrek::web::core::manifest $package] widgets]} continue
        dict set site elements [dict merge [dict get $site elements] [::ttrek::web::widgets::mounted_elements $package]]
        [dict get $site widgets] register $package [list ::ttrek::web::host::standalone::widget $site $package]
    }
    dict for {provider unavailable} [dict getdef $app unavailable {}] {
        package require [lindex [split $provider @] 0]
        set prefix [dict get $app mount_paths $provider]
        set handler [list ::ttrek::web::host::standalone::unavailable $unavailable]
        $router add ANY $prefix $handler -strict true
        $router add ANY $prefix/:path(.*) $handler -strict true
    }
    if {![llength [dict get $app app_routes]] && [dict size [dict get $app mount_paths]] &&
        [dict get [$router match GET /] statusCode] == 404} {
        $router add GET / [list ::ttrek::web::host::standalone::index $site] -strict true
    }
    if {[dict exists $app mount_paths ttrek-web-mail-sender]} {
        set mail {scope app from noreply@example.test region us-east-1 local_ses_endpoint http://127.0.0.1:3116}
        set queue [::ttrek::web::mail::queue [dict get $site db] $mail $initialize]
        dict set site mail_queue $queue
        dict set site maintenance [list $queue drain]
    }
    return $site
}

proc ::ttrek::web::host::standalone::release {site} {
    if {[dict exists $site mail_queue]} {[dict get $site mail_queue] destroy}
}

proc ::ttrek::web::host::standalone::unavailable {command request context params} {
    ::ttrek::web::core::response 503 [{*}$command] text/plain
}

proc ::ttrek::web::host::standalone::widget {site package action request context} {
    foreach route [dict get $site app app_routes] {
        if {[dict getdef $route package {}] eq $package && [dict get $route method] eq "GET" &&
            [namespace tail [dict get $route handler]] eq $action} {
            return [dispatch $site $route $request $context {}]
        }
    }
    error "Unknown widget handler: $action"
}

proc ::ttrek::web::host::standalone::bindings {site user grants capabilities id write} {
    set mounts [dict get $site app mount_paths]
    set commands {}
    ::ttrek::web::adapters::route_packages commands $mounts
    if {[dict exists $site app unavailable ttrek-web-payments]} {
        ::ttrek::web::adapters::bind commands $mounts $mounts ttrek-web-payments {expr false} false {}
    }
    if {$write && [dict exists $site pending_mail]} {
        ::ttrek::web::adapters::bind commands $mounts $mounts ttrek-web-mail-sender [dict get $user id] \
            [dict create ttrek-web-mail-sender [list [dict get $site pending_mail] add]]
    }
    return $commands
}

# Called after the route's account, permission, origin and CSRF checks.
proc ::ttrek::web::host::standalone::invoke_route {site route request context input params user grants write} {
    set capabilities {}
    if {$write} {
        dict set site runtime rollback_errors true
        set protected [dict get $site app protected]
        if {[llength $protected]} {
            set db [dict get $site db]
            set callbacks [dict create db_dialect [list ::tpersist::db_dialect $db] \
                db_execute [list ::ttrek::web::host::standalone::execute $db $protected [dict get $user id]] \
                db_increment [list ::ttrek::web::host::standalone::increment $db $protected]]
            dict set site runtime write_broker [list ::ttrek::web::host::persist_with [dict get $site runtime tables] true $callbacks]
        }
        if {[dict getdef $route access permission {}] eq "payments.publish"} {lappend capabilities create_offer}
        if {[dict exists $site mail_queue]} {
            set mail [::ttrek::web::mail::Request new]
            dict set site pending_mail $mail
        }
    }
    try {
        # handle_application has already checked the member, origin and CSRF.
        if {$write && [dict size [dict get $route access]] &&
            [llength [info commands ::ttrek::web::files::pdf_form]] &&
            [dict size [set form [::ttrek::web::files::pdf_form $request]]]} {
            set selection [::ttrek::web::files::PdfSelection new [dict get $user id] [dict get $form file_id]]
            dict set context pdfSelection $selection
        }
        set response [invoke_http $site [dict get $route handler] $request $context $input $params $user $grants $capabilities $write request]
        if {[info exists mail] && [dict get $response statusCode] < 400} {
            $mail submit [dict get $site mail_queue] self
        }
        return $response
    } finally {
        if {[info exists selection]} {$selection destroy}
        if {[info exists mail]} {$mail destroy}
    }
}

# A mount-only application has no home handler. Link only to registered GET
# endpoints, leaving access checks and page rendering to each native mount.
proc ::ttrek::web::host::standalone::index {site request context params} {
    set title [::ttrek::web::i18n::escape_label [dict get $site app title]]
    set html "<!doctype html><meta charset=utf-8><title>$title</title><h1>$title</h1><ul>"
    foreach entry [dict get $site config mount_entries] {
        set prefix [dict get $entry prefix]
        if {$prefix eq "/" || [dict get [[dict get $site router] match GET $prefix] statusCode] != 200} continue
        set id [dict getdef $entry id default]
        set name [dict getdef $site config mount_settings $id title $prefix]
        append html [format {<li><a href="%s">%s</a></li>} \
            [::ttrek::web::i18n::escape_label $prefix] [::ttrek::web::i18n::escape_label $name]]
    }
    ::ttrek::web::core::response 200 $html</ul>
}

proc ::ttrek::web::host::standalone::files {mount request context write operation owner args} {
    if {!$write} {
        tailcall ::ttrek::web::files::request_files $mount $request $context false $operation $owner {*}$args
    }
    dict set mount -read-request $request
    dict set mount -read-context $context
    if {[dict exists $context pdfSelection]} {dict set mount -pdf-selection [dict get $context pdfSelection]}
    dict set mount -resize-command [list ::ttrek::web::files::resize [dict get $mount -store]]
    tailcall ::ttrek::web::files::member_write $mount $operation $owner {*}$args
}

# Keep the owner column out of the logical schema used to validate queries.
proc ::ttrek::web::host::standalone::create_tables {db app runtime} {
    if {![llength [dict get $app protected]]} return
    set names {}
    foreach path [dict get $app application_schemas] {
        foreach table [dict get [::tpersist::db_read_schema $path] tables] {
            lappend names [dict get $table name]
        }
    }
    foreach name [dict get $app protected] {
        if {$name ni $names} {error "Unknown protected application table: $name"}
        set definition [dict get $runtime tables $name]
        if {[lsearch -nocase -exact [dict keys [dict get $definition columns]] ttrek_owner_id] >= 0} {
            error "Reserved column ttrek_owner_id in $name"
        }
        dict set definition columns ttrek_owner_id {type varchar length 255 not_null true}
        ::tpersist::db_create_table $db $definition -if_not_exists true
        # An existing unprotected table needs an explicit ownership migration.
        set check [::tpersist::db_select $name -columns [list [::tpersist::db_col ttrek_owner_id -table $name]]]
        ::tpersist::db_execute $db [::tpersist::db_limit $check 1]
    }
}

proc ::ttrek::web::host::standalone::execute {db protected uid query args} {
    set kind [dict get $query kind]
    if {$kind ne "select" && [dict get $query table name] in $protected} {
        if {$uid eq {}} {fail 403 "Sign in to write to this table."}
        if {[dict exists $query on_conflict] || [dict exists $query rows] || [dict exists $query values id]} {
            fail 403 "Unsupported protected table write."
        }
        set owner [::tpersist::db_value $uid -type text]
        if {$kind eq "insert"} {
            dict set query values ttrek_owner_id $owner
        } else {
            set query [::tpersist::db_where $query [::tpersist::db_eq [::tpersist::db_col ttrek_owner_id] $owner]]
        }
    }
    ::tpersist::db_execute $db $query {*}$args
}

proc ::ttrek::web::host::standalone::increment {db protected table args} {
    if {$table in $protected} {fail 403 "Unsupported protected table counter."}
    ::tpersist::db_increment $db $table {*}$args
}

package provide ttrek-web-host::standalone 0.3.14
