# The installed shop package runs its reads and writes on the same connection
# as the route and billing mount. The public payments binding owns provider access.
proc ::ttrek::web::host::shop_app_data {broker write operation args} {
    ::ttrek::web::shop::app_data [list {*}$broker $write] $operation {*}$args
}
# The shop has already scoped a pending checkout to its authenticated buyer.
proc ::ttrek::web::host::shop_payment {service buyer operation args} {
    if {$operation ni {order_checkout close_checkout}} {fail 403 "Payment operation unavailable."}
    $service $operation $buyer {*}$args
}
proc ::ttrek::web::host::shop_session {site input user commands write} {
    set broker [list ::ttrek::web::host::request_data [dict get $site db] [dict get $site runtime] $write]
    set app [dict get $site app]
    if {$write && [dict exists $site payments] && [dict exists $user id]} {
        set paths [dict get $app shopMounts]
        ::ttrek::web::adapters::bind commands $paths $paths ttrek-web-payments [list expr true] true \
            [list ::ttrek::web::host::shop_payment [dict get $site payments] [dict get $user id]]
    }
    if {![dict exists $commands payments]} {dict set commands payments [list apply {{op args} {
        if {$op eq "availability"} {return 0}
        throw {TTREK DATA 409} "Checkout is temporarily unavailable."
    }}]}
    ::ttrek::web::shop::Request new $broker $commands [dict get $app shopMounts] [dict getdef $app shopSettings {}] $input $user
}
proc ::ttrek::web::host::shop_finish {session finish result} {
    $session check
    if {$finish eq {}} {return $result}
    {*}$finish $result
}
proc ::ttrek::web::host::shop_layout {site request context plan} {
    set registry [dict get $site widgets]
    foreach instance [dict values [dict get $plan instances]] {
        if {![string match shop/* [lindex $instance 0]]} continue
        set user [::ttrek::web::user::current_user [dict get $site auth] $request $context]
        set grants {}
        if {$user ne {}} {set grants [::ttrek::web::user::permissions [dict get $site store] [dict get $user id]]}
        set commands [bindings $site $user $grants {} {} false $request $context]
        ::ttrek::web::adapters::bind_http commands [dict get $site auth] $request $context
        set session [shop_session $site {method GET} $user $commands false]
        try {return [::ttrek::web::shop::within $session [list $registry fragments $plan $request $context]]} finally {$session destroy}
    }
    $registry fragments $plan $request $context
}
proc ::ttrek::web::host::install_shop_routes {siteVar} {
    upvar 1 $siteVar site
    set prefix [dict get $site app shopMounts ttrek-web-shop]
    set plan [::ttrek::web::shop::mount -prefix $prefix]
    set router [dict get $site router]
    dict for {path handler} [dict get $plan stylesheets] {$router add {GET HEAD} $path $handler -strict true}
    foreach route [dict get $plan routes] {
        set method [lindex [dict get $route methods] 0]
        set action shop.[dict get $route id]
        if {[dict exists $route operations $method]} {
            set schema [file join [dict get $plan root] [dict get $route operations $method]]
            dict set site validators $action [::topenapi::compile [::ttrek::web::core::read_text $schema]]
        }
        set local $site
        dict set local app handler [lindex [dict get $route handler] 0]
        if {[dict exists $route access permission]} {
            dict set local app permission_routes [dict create [dict get $route access permission] [list $action]]
        }
        $router add $method [dict get $route path] [list ::ttrek::web::host::dispatch $local $action] -strict true
    }
}
