proc ::ttrek::web::host::routes {site router} {
    foreach file [dict getdef $site cdnFiles {}] {
        set url [string range $file 6 end]
        set root [dict get $site app root]
        $router add {GET HEAD} $url [list ::ttrek::web::host::registered_file $root $file] -strict true
    }
    dict for {url file} [dict getdef $site imageFiles {}] {
        $router add {GET HEAD} $url [list ::ttrek::web::host::bundled_image $file] -strict true
    }
    if {[dict exists $site widgets]} {
        foreach name {widgets.css widgets.js} {
            set asset [::ttrek::web::widgets::asset $name]
            $router add GET /_ttrek/widgets/$name [list ::ttrek::web::host::asset $asset] -strict true
            $router add GET /$name [list ::ttrek::web::host::asset $asset] -strict true
        }
    }
    if {[dict getdef $site app manifest_driven false]} {
        install_routes $router [dict getdef $site app app_routes {}] [list ::ttrek::web::host::dispatch $site]
    }
    foreach {methods path action} [dict get $site app routes] {
        if {[dict exists $site prefs] && $path eq [dict get $site prefs -prefix] &&
            ("ANY" in $methods || "POST" in $methods)} {
            error "App route conflicts with the preferences endpoint: POST $path"
        }
        $router add $methods $path [list ::ttrek::web::host::dispatch $site $action] -strict true
    }
}

proc ::ttrek::web::host::registered_file {root file request context params} {
    set bytes [::ttrek::web::cdn::read_file $root $file]
    set type [::ttrek::web::cdn::mime $file]
    set headers [dict create content-type $type content-length [string length $bytes] x-content-type-options nosniff]
    if {[dict get $request method] eq "HEAD"} {return [dict create statusCode 200 headers $headers body {}]}
    if {$type in {text/javascript text/css image/svg+xml}} {
        return [dict create statusCode 200 headers $headers body [encoding convertfrom utf-8 $bytes]]
    }
    dict create statusCode 200 headers $headers isBase64Encoded true body [binary encode base64 -maxlen 0 $bytes]
}

proc ::ttrek::web::host::asset {asset request context params} {
    ::ttrek::web::core::response 200 [dict get $asset body] [dict get $asset type]
}

# Widgets are also callable by a different mounted registry, with its own account store.
proc ::ttrek::web::host::widget_query {app handler auth props request context} {
    set user [::ttrek::web::user::current_user $auth $request $context]
    set runtime [app_runtime $app {}]
    set query [run $runtime $handler {} $props $user]
    if {[dict get $query kind] ne "select" || ![dict exists $query limit]} {error "Expected a bounded widget query"}
    statement [dict get $runtime tables] false $query
}
proc ::ttrek::web::host::widget_fields {app handler rows} {
    run [app_runtime $app {}] $handler {} $rows {}
}

proc ::ttrek::web::host::row {db table keys} {
    set q [::tpersist::db_select $table]
    dict for {column value} $keys {
        set q [::tpersist::db_where $q [::tpersist::db_eq [::tpersist::db_col $column] [::tpersist::db_value $value]]]
    }
    lindex [dict get [::tpersist::db_execute $db [::tpersist::db_limit $q 1]] rows] 0
}

# The host looks up ciphertext by record ID and checks access before decryption.
proc ::ttrek::web::host::open_record {site user grants id} {
    set spec [dict get $site app record]
    set db [dict get $site db]
    set uid [dict get $user id]
    set row [row $db [dict get $spec table] [list [dict get $spec key] $id]]
    if {$row eq {}} {fail 404 "Record not found."}
    if {[dict get $row [dict get $spec owner]] ne $uid} {
        if {![dict exists $spec shares] || ![::ttrek::web::user::permission_granted $grants [dict get $spec grant]] ||
            [row $db [dict get $spec shares] [list [dict get $spec reference] $id [dict get $spec member] $uid]] eq {}} {
            fail 404 "Record not found."
        }
    }
    ::ttrek::web::user::unseal [dict get $site store] [dict get $row [dict get $spec field]] [list [dict get $spec purpose] $id]
}
proc ::ttrek::web::host::seal_record {store purpose id value} {
    ::ttrek::web::user::seal $store $value [list $purpose $id]
}
proc ::ttrek::web::host::review_tag {store purpose uid terms} {
    if {[lindex $terms 0] ne $uid} {fail 403 "Invalid review owner."}
    ::ttrek::web::user::tag $store $terms $purpose
}

proc ::ttrek::web::host::payment_call {service uid allowed checkout operation args} {
    if {$operation in {catalog saved_cards billing_summary checkout_details group_status} && $uid ne {}} {
        return [::ttrek::web::payments::read_account $service $uid $operation {*}$args]
    }
    if {$operation ni $allowed} {fail 403 "Payment operation unavailable."}
    if {$operation ni {order_checkout offer_checkout setup_checkout create_offer update_card_expiry pay_invoice confirm_reload switch_plan cancel_subscription open_document reload_preferences} && ($checkout eq {} || [lindex $args 0] ne $checkout)} {fail 404 "Checkout not found."}
    switch -- $operation {
        submit - close_checkout {if {[llength $args] != 1} {fail 422 "Expected one checkout ID."}}
        payment_status {
            if {[llength $args] ni {1 2} || ([llength $args] == 2 && ![string is boolean -strict [lindex $args 1]])} {
                fail 422 "Invalid checkout status arguments."
            }
        }
    }
    switch -- $operation {
        checkout_submit {set operation submit}
        checkout_recover {set operation payment_status}
    }
    $service $operation $uid {*}$args
}

# Bind services prepared by a trusted caller for this invocation.
proc ::ttrek::web::host::member_bindings {mounts uid write {request {}} {context {}}} {
    set commands {}
    set prefixes {}
    set services {}
    set catalog {}
    dict for {instance mount} $mounts {
        dict set catalog [lindex [split $instance @] 0] true
        dict set prefixes $instance [dict get $mount prefix]
        if {[dict exists $mount request_service]} {
            if {$request eq {}} {continue}
            set service [list {*}[dict get $mount request_service] $request $context [expr {$write && $uid ne {}}]]
        } elseif {$write && $uid ne {} && [dict exists $mount write_service]} {
            set service [dict get $mount write_service]
        } elseif {[dict exists $mount service]} {
            set service [dict get $mount service]
        } else {continue}
        dict set services $instance $service
    }
    ::ttrek::web::adapters::bind_instances commands $catalog $prefixes $services $uid
    return $commands
}

# Trusted code fixes the buyer and checkout before exposing any provider operations.
proc ::ttrek::web::host::bindings {site user grants capabilities id write {request {}} {context {}}} {
    set uid [dict getdef $user id {}]
    set serviceCapabilities $capabilities
    if {!$write} {
        set capabilities [lmap name $capabilities {
            if {$name ni {review_tag open_record checkout_page}} continue
            set name
        }]
    }
    set mounts {}
    set commands {}
    if {[dict exists $site cache a]} {dict set commands cache [dict get $site cache a]}
    if {[dict exists $site auth]} {
        set auth [dict get $site auth]
        dict set mounts ttrek-web-user [dict get $auth -prefix]
        set google [::ttrek::web::user::flow_enabled $auth google]
        set accountContext [dict create google_login [list string is true -strict $google] permissions $grants membership {}]
        if {$uid ne {}} {
            dict set accountContext public_profile [list ::ttrek::web::user::public_profile [dict get $auth -store]]
            dict set accountContext groups [list ::ttrek::web::user::groups [dict get $auth -store] $uid]
            set store [dict get $auth -store]
            dict set accountContext list_groups [list ::ttrek::web::user::list_groups $store $uid]
            if {$write} {dict set accountContext manage_named_group [list ::ttrek::web::user::manage_named_group $store $uid]}
        }
        ::ttrek::web::adapters::bind commands $mounts $mounts ttrek-web-user $accountContext
    }
    if {$uid ne {} && [dict exists $site teamTables]} {
        dict set mounts ttrek-web-team [service_prefix [dict get $site config] ttrek-web-team /]
        set token [::ttrek::web::user::cookie_token $auth $request]
        set service [list ::ttrek::web::team::member_service [dict get $site config origin] $user $token \
            [dict get $site store] [dict get $site teamTables] $write]
        ::ttrek::web::adapters::bind commands $mounts $mounts ttrek-web-team $uid [dict create ttrek-web-team $service]
    }
    if {[dict exists $site payments]} {
        dict set mounts ttrek-web-payments [dict getdef $site app shopMounts ttrek-web-payments /billing]
        set checkout {}
        if {$uid ne {} && $id ne {} && [dict exists $site app billing]} {
            set billing [dict get $site app billing]
            set record [row [dict get $site db] [dict get $billing table] [list [dict get $billing key] $id [dict get $billing owner] $uid]]
            set checkout [dict getdef $record [dict get $billing checkout] {}]
        }
        set backend [list ::ttrek::web::host::payment_call [dict get $site payments] $uid]
        set access [expr {$uid eq {} ? false : ($write ? true : "account_read")}]
        if {$write && $uid ne {} && [::ttrek::web::user::permission_granted $grants payments.publish] && "create_offer" in $capabilities} {set access catalog_admin}
        if {$write && $uid ne {}} {
            set actions [lsearch -all -inline -regexp $capabilities {^checkout_(submit|recover)$}]
            set access [dict create access $access checkout_actions $actions]
        }
        ::ttrek::web::adapters::bind commands $mounts $mounts ttrek-web-payments [list expr true] \
            $access [list {*}$backend $capabilities $checkout]
        foreach {name operation} {checkout_submit submit checkout_recover payment_status} {
            if {$uid ne {} && $name in $capabilities} {
                dict set commands $name [list {*}$backend [list $operation] $checkout $operation]
            }
        }
    }
    if {$uid ne {}} {
        foreach name $capabilities {
            switch -- $name {
                review_tag {dict set commands $name [list ::ttrek::web::host::review_tag [dict get $site store] [dict get $site app review_purpose] $uid]}
                seal_record {dict set commands $name [list ::ttrek::web::host::seal_record [dict get $site store] [dict get $site app record purpose]]}
                open_record {dict set commands $name [list ::ttrek::web::host::open_record $site $user $grants]}
            }
        }
    }
    # The safe widget command takes an explicit "collect" operation.
    if {[dict size [dict getdef $site elements {}]]} {
        dict set commands widget [list ::ttrek::web::adapters::widget_command [dict get $site elements]]
    }
    if {[dict exists $site member_mounts]} {
        set commands [dict merge $commands [member_bindings [dict get $site member_mounts] $uid $write $request $context]]
    }
    if {$write && $uid ne {} && [dict exists $site patch_tasks]} {
        set allowed {}
        dict for {alias spec} [dict get $site patch_tasks] {
            if {"patch:$alias" in $serviceCapabilities} {dict set allowed $alias $spec}
        }
        if {[dict size $allowed]} {
            set commands [dict merge $commands [::ttrek::web::adapters::registered_command ttrek-web-patch $allowed]]
        }
    }
    if {[dict exists $site app bind_services]} {
        set extra [{*}[dict get $site app bind_services] $site $user $grants $serviceCapabilities $id $write]
        set commands [dict merge $commands $extra]
    }
    return $commands
}

proc ::ttrek::web::host::checkout_page {site user request params result csrf {context {}}} {
    if {[llength $result] != 6} {fail 400 "Invalid checkout page."}
    lassign $result type checkout title backLabel total defaults
    set id [dict get $params id]
    set uid [dict get $user id]
    set billing [dict get $site app billing]
    set record [row [dict get $site db] [dict get $billing table] [list [dict get $billing key] $id [dict get $billing owner] $uid]]
    if {$checkout eq {} || [dict getdef $record [dict get $billing checkout] {}] ne $checkout} {fail 404 "Checkout not found."}
    set service [dict get $site payments]
    set flow [$service reserved_order $uid $checkout]
    set terms [dict get $flow terms]
    set path [dict get $request path]
    set back [string range $path 0 [expr {[string last / $path]-1}]]
    if {![local_path $path] || ![local_path $back]} {fail 400 "Invalid checkout path."}
    set amount [dict get $terms amount]
    set fields [dict create title [list S $title] id [list S $checkout] mode {S payment} \
        prefix [list S $path] back_url [list S $back] back_label [list S $backLabel] \
        key [list S [dict get $site public_key]] amount [list S $amount] currency [list S [dict get $terms currency]] \
        setup_future_usage [list S [dict getdef $terms setup_future_usage {}]] \
        allowed_payment_methods [list S [dict get $flow allowed_payment_methods]] link_wallet [list S [dict get $flow link_wallet]] \
        interval {S {}} credits {S 0} count {S 1} csrf [list S $csrf] total [list S $total] \
        controls [::ttrek::web::payments::controls [dict get $flow fields] $defaults]]
    $service page checkout $fields $uid $request $context
}

# An embedding caller may supply a trusted executor for this call. Standalone
# routes and jobs always use run, which creates a fresh safe interpreter.
proc ::ttrek::web::host::invoke {site handler input params user write commands {transactions request} {finish {}} {executor {}}} {
    if {$executor ne {}} {
        return [{*}$executor $site $handler $input $params $user $write $commands $transactions $finish]
    }
    if {[dict exists $site runtime packs]} {
        set plan [dict get $site runtime packs]
        dict set commands pack [list ::ttrek::web::packs::command $plan {} {} {} {} GET {} {}]
        if {$write && $transactions eq "request" && [dict getdef $input method {}] eq "POST" &&
            [dict exists $site packRoutes] && [dict exists $site store] && [dict exists $user id] &&
            [dict exists $commands csrf] && [dict exists $input input body csrf]} {
            set route [[dict get $site packRoutes] match POST [dict get $input path]]
            set permission [dict getdef $route handler {}]
            if {$permission ne {} && [::ttrek::web::user::has_permission [dict get $site store] [dict get $user id] $permission] &&
                [{*}[dict get $commands csrf] verify [dict get $input input body csrf]]} {
                set db [dict get $site db]
                set broker [list ::ttrek::web::host::persist $db [dict get $site runtime tables] true]
                dict set commands pack [list ::ttrek::web::packs::command $plan $broker $db {} {} POST $user $permission]
            }
        }
    }
    if {[dict exists $site app shopMounts]} {
        set session [shop_session $site $input $user $commands $write]
        try {
            dict set commands shop [list ::ttrek::web::shop::safe_interp_shop $session [expr {$write && $transactions eq "request" ? "write" : "read"}]]
            set finish [list ::ttrek::web::host::shop_finish $session $finish]
            return [::ttrek::web::shop::within $session {
                run [dict get $site runtime] $handler $input $params $user [dict get $site db] $write $commands [dict getdef $site lock {}] $transactions $finish
            }]
        } finally {$session destroy}
    }
    run [dict get $site runtime] $handler $input $params $user [dict get $site db] $write $commands [dict getdef $site lock {}] $transactions $finish
}

# Recovery gets a separate invocation, scoped to one account and one checkout.
proc ::ttrek::web::host::refresh {site handler capabilities params user} {
    if {[dict getdef $user id {}] eq {}} {fail 403 "Reconciliation requires a record owner."}
    set commands [bindings $site $user {} $capabilities [dict get $params id] true]
    invoke $site $handler {} $params $user true $commands scoped
}

proc ::ttrek::web::host::run_job {site} {
    set job [dict get $site app job]
    foreach record [invoke $site [dict get $job list] {} {} {} false {}] {
        set id [dict get $record [dict get $job key]]
        set user [dict create id [dict get $record [dict get $job owner]]]
        if {[catch {refresh $site [dict get $job run] [dict getdef $job capabilities {}] [dict replace $record id $id] $user}]} {
            puts stderr "Could not reconcile $id. Will retry."
        }
    }
}

# Translate errors from the safe handler and mounted services to HTTP responses.
proc ::ttrek::web::host::dispatch {site action request context params} {
    try {
        handle $site $action $request $context $params
    } trap {WEB CORE} {message opts} - trap {WEB USER} {message opts} - trap {WEB FILES} {message opts} - trap {WEB PAYMENTS} {message opts} - trap {TTREK DATA} {message opts} {
        set status [lindex [dict get $opts -errorcode] 2]
        ::ttrek::web::core::response $status [::ttrek::web::i18n::error_text ttrek-web-host $context $message $opts] text/plain
    } trap TOPENAPI {} {::ttrek::web::core::response 400 [::ttrek::web::i18n::display_message ttrek-web-host $context {Invalid request.}] text/plain} \
      trap STRIPE {} {::ttrek::web::core::response 502 [::ttrek::web::i18n::display_message ttrek-web-host $context {Stripe is unavailable. Your order can be retried.}] text/plain} \
      on error {message opts} {
        lassign [dict get $opts -errorcode] domain status
        if {$domain ne [dict getdef $site app error_domain {}] || $status ni {400 401 403 404 409 422}} {return -options $opts $message}
        ::ttrek::web::core::response $status $message text/plain
    }
}

proc ::ttrek::web::host::handle {site action request context params} {
    set auth [dict getdef $site auth {}]
    set app [dict get $site app]
    set method [dict get $request method]
    set user {}
    if {$auth ne {}} {set user [::ttrek::web::user::current_user $auth $request $context]}
    set uid [dict getdef $user id {}]
    set manifest [dict getdef $app manifest_driven false]
    if {!$manifest && $action ni [dict getdef $app public {}] && $uid eq {}} {
        if {$method eq "GET" && $auth ne {}} {
            set path "[dict get $auth -prefix]/login?return_to=[::twebserver::encode_uri_component [dict get $request path]]"
            return [response [list 303 $path]]
        }
        fail 401 "Sign in to continue."
    }
    set grants {}
    if {$uid ne {}} {set grants [::ttrek::web::user::permissions [dict get $site store] $uid]}
    if {$manifest} {return [handle_application $site $action $request $context $params $user $grants]}
    dict for {permission actions} [dict getdef $app permission_routes {}] {
        if {$action in $actions && ![::ttrek::web::user::permission_granted $grants $permission]} {fail 403 "Permission required."}
    }
    set form {}
    if {$method eq "POST"} {
        set form [::ttrek::web::core::form $request 24576]
        if {$auth eq {} || ![::ttrek::web::user::csrf $auth verify $request $context [dict getdef $form csrf {}]]} {fail 403 "Invalid form token."}
    }
    dict set request httpMethod $method
    dict set request pathParameters $params
    set args {}
    if {$method eq "POST"} {
        foreach key [dict getdef $app normalize trim {}] {
            if {[dict exists $form $key]} {dict set form $key [string trim [dict get $form $key]]}
        }
        foreach key [dict getdef $app normalize upper {}] {
            if {[dict exists $form $key]} {dict set form $key [string toupper [dict get $form $key]]}
        }
        lappend args [dict create fields $form]
    }
    if {[dict exists $site validators $action]} {
        set normalized [::topenapi::from_twebserver $request {*}$args]
        if {![dict get [[dict get $site validators $action] validate $normalized] valid]} {fail 400 "Invalid request fields."}
    }
    if {[dict exists $site assets $action]} {
        lassign [dict get $site assets $action] mime body
        return [::ttrek::web::core::response 200 $body $mime]
    }
    if {[dict getdef $app provider_assets $action {}] eq "payments"} {
        return [::ttrek::web::payments::dispatch [dict get $site payments] asset $request $context $params]
    }
    set write [expr {$method eq "POST" && $uid ne {} &&
        [::ttrek::web::core::header $request origin] eq [dict get $site config origin]}]
    set capabilities [dict getdef $app capabilities $action {}]
    if {$method eq "POST" && !$write} {fail 403 "Expected a signed-in same-origin POST."}
    if {[dict exists $app refresh $action]} {
        lassign [dict get $app refresh $action] handler capabilitiesForRefresh
        refresh $site $handler $capabilitiesForRefresh $params $user
    }
    set input [dict create action $action path [dict get $request path] method $method input [dict create body $form]]
    if {[dict exists $app shopMounts]} {
        dict set input input query [dict getdef $request queryStringParameters {}]
    }
    set transactions [expr {$action in [dict getdef $app scoped_transactions {}] ? "scoped" : "request"}]
    invoke_http $site [dict get $app handler] $request $context $input $params $user $grants $capabilities $write $transactions
}

# Both launcher and manifest routes use the same trusted service bindings,
# response verification and transaction finalizer.
proc ::ttrek::web::host::invoke_http {site handler request context input params user grants capabilities write transactions {executor {}}} {
    set auth [dict getdef $site auth {}]
    set commands [bindings $site $user $grants $capabilities [dict getdef $params id {}] $write $request $context]
    ::ttrek::web::adapters::bind_http commands $auth $request $context
    if {[dict exists $context layout_fields]} {dict set site runtime layoutFields [dict get $context layout_fields]}
    set prefs {}
    try {
        if {[dict exists $site prefs]} {
            set prefs [::ttrek::web::prefs::begin [dict get $site prefs] $request]
            set mount [dict create ttrek-web-prefs [dict get $site prefs -prefix]]
            ::ttrek::web::adapters::bind commands $mount $mount ttrek-web-prefs $prefs
        }
        set finish [list ::ttrek::web::host::finish $site $user $request $context $params $capabilities [dict getdef $commands csrf {}] $prefs]
        if {[dict getdef $site app manifest_driven false]} {set user [dict filter $user key id display_name]}
        invoke $site $handler $input $params $user $write $commands $transactions $finish $executor
    } finally {
        if {$prefs ne {}} {$prefs destroy}
    }
}

proc ::ttrek::web::host::finish {site user request context params capabilities csrfCommand prefs result} {
    if {[lindex $result 0] eq "checkout-page" && "checkout_page" in $capabilities} {
        set response [checkout_page $site $user $request $params $result [{*}$csrfCommand issue] $context]
    } else {
        set response [response $result [dict getdef $site widgets {}] $request $context [dict get $site templates]]
    }
    if {$prefs ne {}} {return [$prefs finish $response]}
    return $response
}
