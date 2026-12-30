# A downloaded app declares procedure names, never trusted command prefixes,
# middleware, provider bindings or privileges. Reuse the package route grammar
# for types, verbs, operation references and access rules.
proc ::ttrek::web::host::application_routes {root document} {
    lassign [dict getdef [lindex $document 1] routes {L {}}] type entries
    if {$type ne "L"} {error "Expected an array of application routes"}
    set routes {}
    set ids {}
    set seen {}
    foreach entry $entries {
        ::ttrek::web::core::fields $entry {id S summary S methods L path S handler L} {access M operations M}
        set parsed [::ttrek::web::core::parse_route $entry {router {strict true}}]
        set id [dict get $parsed id]
        if {[dict exists $ids $id]} {error "Duplicate route ID: $id"}
        dict set ids $id true
        set path [dict get $parsed path]
        if {($path ne "/" && ![regexp {^(?:/(?:[A-Za-z0-9_.-]+|:[A-Za-z_][A-Za-z0-9_]*))+$} $path]) ||
            [regexp {(^|/)\.\.?(/|$)|^/_ttrek(/|$)} $path]} {error "Invalid application route: $path"}
        lassign [dict get $parsed handler] words
        if {[llength $words] != 1 || ![regexp {^::app(?:::[A-Za-z_][A-Za-z0-9_-]*)+$} [lindex $words 0]]} {
            error "Expected one ::app:: procedure on route $id"
        }
        set shape [regsub -all {:[A-Za-z_][A-Za-z0-9_]*} $path :]
        foreach method [dict get $parsed methods] {
            if {$method ni {GET POST} || [dict exists $seen $method $shape]} {
                error "Invalid or duplicate application route: $method $path"
            }
            dict set seen $method $shape true
            set route [dict create id $id summary [dict get $parsed summary] method $method path $path \
                handler [lindex $words 0] access [dict getdef $parsed access {}]]
            if {[dict exists $parsed operations $method]} {
                set file [dict get $parsed operations $method]
                if {![regexp {^api/[A-Za-z0-9_][A-Za-z0-9_-]*\.json$} $file] ||
                    [file type [file join $root api]] ne "directory" || [file type [file join $root $file]] ne "file"} {
                    error "Expected a local api/<name>.json operation on route $id"
                }
                dict set route operation_file $file
            }
            lappend routes $route
        }
    }
    return $routes
}

# The trusted wrapper receives the route record as a single argument.
proc ::ttrek::web::host::install_routes {router routes handlerPrefix} {
    foreach route $routes {
        $router add [dict get $route method] [dict get $route path] [list {*}$handlerPrefix $route] -strict true
    }
}

# Validate only application inputs. Never pass request headers, cookies or
# credentials to a handler, even through an OpenAPI parameter declaration.
proc ::ttrek::web::host::route_validator {root route} {
    set path [file join $root [dict get $route operation_file]]
    if {[file size $path] > 32768} {error "Application operation is too large"}
    set source [::ttrek::web::core::read_text $path]
    set document [::tjson::json_to_typed -maxbytes 32768 -maxdepth 16 $source]
    set fields [::ttrek::web::core::fields $document {} {parameters L requestBody M summary S description S}]
    if {[dict exists $fields requestBody]} {
        if {[dict get $route method] eq "GET"} {error "GET operations cannot declare a body"}
        set body [::ttrek::web::core::fields [dict get $fields requestBody] {content M} {required BOOL description S}]
        set types [dict keys [lindex [dict get $body content] 1]]
        if {![llength $types]} {error "Expected a request body media type"}
        foreach mime $types {
            if {$mime ni {application/json application/x-www-form-urlencoded}} {error "Unsupported request format: $mime"}
        }
    }
    set seen {}
    foreach parameter [lindex [dict getdef $fields parameters {}] 1] {
        lassign $parameter kind values
        set spec [::ttrek::web::core::fields [list $kind [dict remove $values example]] {name S in S schema M} {required BOOL description S}]
        set in [lindex [dict get $spec in] 1]
        set name [lindex [dict get $spec name] 1]
        if {$in ni {path query} || ![regexp {^[A-Za-z_][A-Za-z0-9_-]*$} $name] || [dict exists $seen $in $name]} {
            error "Invalid or duplicate application parameter: $in $name"
        }
        if {$in eq "path" && (":$name" ni [split [dict get $route path] /] || ![lindex [dict getdef $spec required {BOOL 0}] 1])} {
            error "Expected a required path parameter from the route: $name"
        }
        dict set seen $in $name true
    }
    return [::topenapi::compile $source]
}

# All validators belong to the site, including during a failed open. Custom
# executors check handlers within their own isolation boundary.
proc ::ttrek::web::host::prepare_application_routes {siteVar} {
    upvar 1 $siteVar site
    set routes [dict getdef $site app app_routes {}]
    if {![llength $routes]} {return}
    if {[dict getdef $site config executor {}] eq {}} {
        set child [app_interp [dict get $site runtime]]
    }
    try {
        foreach route $routes {
            set path [dict get $route path]
            foreach mount [dict getdef $site config mount_entries {}] {
                set prefix [dict get $mount prefix]
                if {[dict getdef $route package {}] eq [dict get $mount package] ||
                    ($prefix eq "/" && [dict exists $site app handler_mounts [dict get $mount package]])} continue
                if {$path eq $prefix || [string first "$prefix/" $path] == 0} {
                    error "Application route overlaps mount: $path"
                }
            }
            if {[dict size [dict get $route access]] && ![dict exists $site auth]} {
                error "Protected route $path requires ttrek-web-user"
            }
            if {[info exists child]} {::ttrek::web::adapters::check_handler $child [dict get $route handler]}
            if {[dict exists $route operation_file]} {
                set key [list [dict get $route id] [dict get $route method]]
                dict set site validators $key [route_validator [dict get $site app root] $route]
            }
        }
    } finally {if {[info exists child]} {interp delete $child}}
}

proc ::ttrek::web::host::application_input {site route request params} {
    set method [dict get $route method]
    set path [dict get $request path]
    set query [dict getdef $request queryString {}]
    set body [dict getdef $request body {}]
    if {[string length [encoding convertto utf-8 $query]] > 8192 || [string length [encoding convertto utf-8 $body]] > 65536} {
        fail 413 "Application request is too large."
    }
    if {![dict exists $route operation_file]} {
        return [dict create method $method path $path queryString $query body $body]
    }
    package require twebserver
    set validator [dict get $site validators [list [dict get $route id] $method]]
    set mime [string tolower [string trim [lindex [split [::ttrek::web::core::header $request content-type] {;}] 0]]]
    set http [dict filter $request key queryStringParameters multiValueQueryStringParameters isBase64Encoded]
    if {$query ne {} && ![dict exists $http queryStringParameters]} {
        set http [dict merge $http [::twebserver::parse_query $query]]
    }
    dict set http httpMethod $method
    dict set http headers [dict create content-type $mime]
    dict set http body $body
    dict for {key value} $params {
        dict set http pathParameters $key [::ttrek::web::core::decode [string map {+ %2B} $value]]
    }
    set args {}
    set mapping {pathValues params queryValues query}
    if {$body ne {}} {
        if {$mime eq "application/x-www-form-urlencoded"} {
            lappend args [::twebserver::get_form $http]
        } elseif {$mime ne "application/json"} {fail 415 "Unsupported request format."}
        lappend mapping bodyValue body
    }
    $validator bind [::topenapi::from_twebserver $http {*}$args] $mapping
    set input [dict create params $pathValues query $queryValues]
    if {[info exists bodyValue]} {dict set input body $bodyValue}
    return [dict create method $method path $path input $input]
}

proc ::ttrek::web::host::handle_application {site route request context params user grants} {
    set method [dict get $route method]
    set access [dict get $route access]
    set uid [dict getdef $user id {}]
    if {[dict size $access] && $uid eq {}} {
        if {$method eq "GET" && [dict getdef $site config local_services false]} {
            set path [::twebserver::encode_uri_component [dict get $request path]]
            return [response [list 303 [dict get $site auth -prefix]/login?return_to=$path]]
        }
        fail 401 "Sign in to continue."
    }
    if {[dict exists $access permission] && ![::ttrek::web::user::permission_granted $grants [dict get $access permission]]} {
        fail 403 "Permission required."
    }
    if {$method eq "POST"} {
        set origin [::ttrek::web::core::header $request origin]
        if {$origin eq {} || $origin ne [dict get $site config origin]} {fail 403 "Expected a same-origin POST."}
    }
    try {
        set input [application_input $site $route $request $params]
    } trap {TTREK DATA} {message opts} {
        return -options $opts $message
    } on error {} {fail 400 "Invalid request."}
    set params [dict merge $params [dict getdef $input input params {}]]
    set write [expr {$uid ne {} && $method eq "POST"}]
    if {$write} {
        if {[dict exists $route operation_file]} {
            if {[catch {dict get $input input body csrf} token]} {fail 403 "Invalid form token."}
        } else {
            set token [dict getdef [::ttrek::web::core::form $request 65536] csrf {}]
        }
        if {$token eq {} || ![::ttrek::web::user::csrf [dict get $site auth] verify $request $context $token]} {
            fail 403 "Invalid form token."
        }
    }
    if {[dict getdef $site config local_services false]} {
        return [standalone::invoke_route $site $route $request $context $input $params $user $grants $write]
    }
    invoke_http $site [dict get $route handler] $request $context $input $params $user $grants {} $write request \
        [dict getdef $site config executor {}]
}
