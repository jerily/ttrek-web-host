proc ::ttrek::web::host::fail {code message} {
    return -code error -errorcode [list TTREK DATA $code] $message
}

proc ::ttrek::web::host::alias {name} {
    if {$name eq {} || [string first \x00 $name] >= 0 || [string match -nocase ttrek_* $name] ||
        [string length [encoding convertto utf-8 $name]] > 63} {fail 400 "Invalid app query alias"}
    return $name
}

proc ::ttrek::web::host::query_fields {value allowed} {
    foreach key [dict keys $value] {
        if {$key ni $allowed} {fail 400 "Unsupported app query field: $key"}
    }
}

# Bind against logical names before the optional trusted storage mapper runs.
# An empty scope entry reserves the name of a CTE which is not yet visible.
proc ::ttrek::web::host::bind_table {tables scope table bindingsVar readTable} {
    upvar 1 $bindingsVar bindings
    query_fields $table {node name alias}
    if {[dict get $table node] ne "table"} {fail 400 "Expected an app table"}
    set name [dict get $table name]
    set alias [alias [dict getdef $table alias $name]]
    if {[lsearch -nocase -exact [dict keys $bindings] $alias] >= 0} {fail 400 "Duplicate table alias: $alias"}
    set key [string tolower $name]
    if {[dict exists $scope $key]} {
        set derived [dict get $scope $key]
        if {$derived eq {} || [dict get $derived name] ne $name} {fail 400 "Unavailable CTE: $name"}
        dict set bindings $alias $derived
    } else {
        if {![dict exists $tables $name]} {fail 400 "Unknown app table: $name"}
        dict set bindings $alias [dict get $tables $name]
        if {[llength $readTable]} {set table [{*}$readTable $table]}
    }
    return $table
}

# The tpersist compiler validates syntax. Here we resolve every column reference,
# including those inside expressions constructed directly as Tcl dictionaries.
proc ::ttrek::web::host::expression {node bindings {depth 0} {excluded {}}} {
    if {$depth > 32} {fail 400 "Expression nesting exceeds 32 levels"}
    set kind [dict get $node node]
    if {$kind ni {col star null value param alias eq ne lt le gt ge like add sub mul div in not_in
        and or not is_null is_not_null asc desc sum avg min max count coalesce match match_score}} {fail 400 "Unsupported expression"}
    switch -- $kind {
        col {
            set col [dict get $node name]
            if {[dict getdef $node table {}] eq "excluded" && [dict exists $excluded $col]} {return $node}
            set tables [dict keys $bindings]
            if {[dict exists $node table]} {set tables [list [dict get $node table]]}
            set matches {}
            foreach table $tables {
                if {[dict exists $bindings $table columns $col]} {lappend matches $table}
            }
            if {[llength $matches] != 1} {fail 400 "Unknown or ambiguous app column: $col"}
            dict set node table [lindex $matches 0]
        }
        match - match_score {
            set field [dict get $node left]
            if {[dict getdef $field node {}] ne "col"} {fail 400 "Expected a full-text field"}
            # tpersist resolves an unqualified search field on the base table.
            set table [dict getdef $field table [lindex [dict keys $bindings] 0]]
            set name [dict get $field name]
            if {[dict getdef $bindings $table virtual $name type {}] ne "fulltext"} {
                fail 400 "Unknown full-text field: $name"
            }
            dict set node left table $table
            if {[dict getdef $node right node {}] ni {param value null}} {
                fail 400 "Expected a text literal or parameter for full-text search"
            }
            return $node
        }
        star {
            if {[dict size $node] != 1} {fail 400 "Qualified wildcard requires a projection"}
        }
        alias {alias [dict get $node name]}
    }
    foreach key {left right expr} {
        if {[dict exists $node $key]} {
            dict set node $key [expression [dict get $node $key] $bindings [expr {$depth+1}] $excluded]
        }
    }
    if {[dict exists $node items]} {
        dict set node items [lmap item [dict get $node items] {expression $item $bindings [expr {$depth+1}] $excluded}]
    }
    return $node
}

proc ::ttrek::web::host::projections {nodes bindings} {
    set result {}
    foreach node $nodes {
        if {[dict get $node node] ne "star"} {
            lappend result [expression $node $bindings]
            continue
        }
        set tables [dict keys $bindings]
        if {[dict exists $node table]} {set tables [list [dict get $node table]]}
        if {![llength $tables]} {fail 400 "A wildcard requires a table"}
        foreach table $tables {
            if {![dict exists $bindings $table]} {fail 400 "Unknown wildcard qualifier"}
            foreach col [dict keys [dict get $bindings $table columns]] {lappend result [::tpersist::db_col $col -table $table]}
        }
    }
    if {[llength $nodes] && ![llength $result]} {fail 400 "Projection has no visible columns"}
    if {[llength $result] > 128} {fail 400 "Too many result columns"}
    return $result
}

proc ::ttrek::web::host::columns {table names {message "Unknown app column"}} {
    foreach name $names {
        if {![dict exists $table $name]} {fail 400 "$message: $name"}
    }
}

# Return the ordered names in a bound SELECT (wildcards have already been expanded).
proc ::ttrek::web::host::result_columns {query} {
    while {[dict exists $query union]} {set query [dict get $query union left]}
    return [lmap node [dict get $query columns] {dict get $node name}]
}

# A derived relation exposes only its selected columns. Full-text virtual fields
# belong to physical tables and are never introduced into a CTE's output schema.
proc ::ttrek::web::host::cte_schema {definition query} {
    set output [result_columns $query]
    if {[dict exists $definition columns]} {
        set names [dict get $definition columns]
        if {![llength $names] || [llength $names] != [llength $output]} {fail 400 "CTE column count does not match its query"}
    } else {
        set names $output
    }
    set columns {}
    foreach name $names {
        alias $name
        if {[lsearch -nocase -exact [dict keys $columns] $name] >= 0} {fail 400 "Duplicate CTE column: $name"}
        dict set columns $name {}
    }
    return [dict create name [dict get $definition name] columns $columns]
}

proc ::ttrek::web::host::select_statement {tables scope query readTable budgetVar depth {definition {}} {self {}}} {
    upvar 1 $budgetVar budget
    if {[incr budget -1] < 0} {fail 400 "Too many SELECT blocks"}
    if {$depth > 32} {fail 400 "Query nesting exceeds 32 levels"}
    if {[dict get $query version] ne "1" || [dict get $query kind] ne "select"} {fail 400 "Expected an app SELECT"}
    set nested [expr {$depth + 1}]
    set declared {}
    set recursive [dict getdef $query recursive false]
    if {![string is boolean -strict $recursive] || ($recursive && ![dict exists $query with])} {fail 400 "Invalid recursive query"}
    if {[dict exists $query with]} {
        set definitions [dict get $query with]
        if {![llength $definitions]} {fail 400 "Expected a CTE definition"}
        foreach cte $definitions {
            query_fields $cte {name query columns}
            set name [alias [dict get $cte name]]
            set key [string tolower $name]
            if {[dict exists $declared $key]} {fail 400 "Duplicate CTE: $name"}
            dict set declared $key 1
            dict set scope $key {}
        }
        set resolved {}
        foreach cte $definitions {
            set body [select_statement $tables $scope [dict get $cte query] $readTable budget $nested \
                [expr {$recursive ? $cte : {}}]]
            dict set scope [string tolower [dict get $cte name]] [cte_schema $cte $body]
            lappend resolved [dict replace $cte query $body]
        }
        dict set query with $resolved
    }
    # The page bound applies only to the complete query. Limiting an anchor or
    # a definition would silently change aggregates, joins and recursive output.
    foreach clause {limit offset} {
        if {[dict exists $query $clause]} {
            set count [dict get $query $clause]
            if {![string is wideinteger -strict $count] || $count < 0 || $count > 9223372036854775807} {
                fail 400 "Invalid page $clause"
            }
        }
    }
    if {!$depth} {
        set limit [dict getdef $query limit 100]
        if {![string is integer -strict $limit] || $limit < 0 || $limit > 100} {fail 400 "Invalid page limit"}
        dict set query limit $limit
    }
    if {[dict exists $query union]} {
        query_fields $query {version kind with recursive union order_by limit offset}
        set union [dict get $query union]
        query_fields $union {left right all}
        if {![string is boolean -strict [dict get $union all]]} {fail 400 "Invalid UNION operator"}
        set left [select_statement $tables $scope [dict get $union left] $readTable budget $nested]
        set rightSelf {}
        if {[dict size $definition]} {set rightSelf [cte_schema $definition $left]}
        set right [select_statement $tables $scope [dict get $union right] $readTable budget $nested {} $rightSelf]
        dict set query union [dict replace $union left $left right $right]
        set names [result_columns $left]
        if {[llength $names] != [llength [result_columns $right]]} {fail 400 "UNION column counts differ"}
        foreach node [dict getdef $query order_by {}] {
            if {[dict get $node node] in {asc desc}} {set node [dict get $node expr]}
            if {[dict get $node node] ne "col" || [dict exists $node table] || [dict get $node name] ni $names} {
                fail 400 "Order a UNION by an output column"
            }
        }
        return $query
    }
    query_fields $query {version kind with recursive table columns joins where group_by having order_by limit offset distinct}
    if {[dict size $self]} {
        set name [dict get $self name]
        set key [string tolower $name]
        if {![dict exists $declared $key]} {
            set references [expr {[dict getdef $query table name {}] eq $name}]
            foreach join [dict getdef $query joins {}] {
                if {[dict get $join table name] eq $name} {
                    if {[dict get $join type] eq "left"} {fail 400 "Recursive reference on nullable side of a join"}
                    incr references
                }
            }
            if {$references > 1} {fail 400 "Multiple recursive references"}
            dict set scope $key $self
        }
    }
    return [flat_statement $tables $scope $query $readTable $depth]
}

proc ::ttrek::web::host::statement {tables write query {readTable {}}} {
    try {
        set kind [dict get $query kind]
        if {$kind eq "select"} {
            # Count visits as well as depth for direct Tcl dictionaries which share subtrees.
            set budget 4096
            return [select_statement $tables {} $query $readTable budget 0]
        }
        switch -- $kind {
            insert {set allowed {version kind table values returning on_conflict}}
            update {set allowed {version kind table values where returning}}
            delete {set allowed {version kind table where returning}}
            default {fail 400 "Unsupported app statement"}
        }
        if {!$write} {fail 403 "This invocation is read-only"}
        query_fields $query $allowed
        if {[dict get $query version] ne "1"} {fail 400 "Unsupported app statement version"}
        return [flat_statement $tables {} $query {} 0]
    } trap {TCL LOOKUP DICT} {} {
        fail 400 "Incomplete app query"
    } trap {TCL VALUE} {} {
        fail 400 "Malformed app query"
    }
}

proc ::ttrek::web::host::flat_statement {tables scope query readTable depth} {
    set kind [dict get $query kind]
    set bindings {}
    if {$kind ne "select" || [dict exists $query table]} {
        set source [dict get $query table]
        dict set query table [bind_table $tables $scope $source bindings $readTable]
        if {$kind ne "select"} {set table [dict get $tables [dict get $source name] columns]}
    } elseif {[llength [dict getdef $query joins {}]]} {
        fail 400 "A join requires a FROM table"
    }
    set joins {}
    if {[llength [dict getdef $query joins {}]] > 4} {fail 400 "Too many joins"}
    foreach join [dict getdef $query joins {}] {
        query_fields $join {table type on}
        dict set join table [bind_table $tables $scope [dict get $join table] bindings $readTable]
        dict set join on [expression [dict get $join on] $bindings]
        lappend joins $join
    }
    if {[llength $joins]} {dict set query joins $joins}
    if {$kind eq "select" && ![llength [dict getdef $query columns {}]]} {dict set query columns [list [::tpersist::db_star]]}
    foreach key {columns returning} {
        if {![dict exists $query $key]} continue
        set terms [projections [dict get $query $key] $bindings]
        dict set query $key $terms
    }
    set aliases {}
    foreach term [dict getdef $query columns {}] {
        if {[dict get $term node] eq "alias"} {dict set aliases [dict get $term name] [dict get $term expr]}
    }
    if {[dict exists $query order_by]} {
        set ordering {}
        foreach node [dict get $query order_by] {
            set sorted [expr {[dict get $node node] in {asc desc}}]
            set term [expr {$sorted ? [dict get $node expr] : $node}]
            if {[dict get $term node] eq "col" && ![dict exists $term table] && [dict exists $aliases [dict get $term name]]} {
                set term [dict get $aliases [dict get $term name]]
                if {$sorted} {dict set node expr $term} else {set node $term}
            }
            lappend ordering $node
        }
        dict set query order_by $ordering
    }
    foreach key {where having group_by order_by} {
        if {[dict exists $query $key]} {
            dict set query $key [lmap node [dict get $query $key] {expression $node $bindings}]
        }
    }
    if {$depth} {
        # Bind references such as ORDER BY column_1 before generating names
        # for any computed terms that a consuming query may reference.
        set index 0
        dict set query columns [lmap node [dict get $query columns] {
            incr index
            if {[dict get $node node] ni {alias col}} {set node [::tpersist::db_alias $node column_$index]}
            set node
        }]
    }
    foreach path {values {on_conflict values}} {
        if {![dict exists $query {*}$path]} continue
        set assignments [dict get $query {*}$path]
        columns $table [dict keys $assignments] "Cannot assign app field"
        dict for {name node} $assignments {
            dict set query {*}$path $name [expression $node $bindings 0 $table]
        }
    }
    if {[dict exists $query on_conflict]} {columns $table [dict get $query on_conflict columns]}
    return $query
}

# Request commands share the invocation's write gate, including scoped atomic blocks.
proc ::ttrek::web::host::request_data {db runtime write operation args} {
    if {$operation eq "support_id"} {
        if {!$write || $db eq {}} {fail 403 "Support IDs require a writable invocation"}
        return [::ttrek::web::support_ids::allocate $db [dict getdef $runtime appScope {}] {} {*}$args]
    }
    set broker [list ::ttrek::web::host::persist $db [dict get $runtime tables] $write]
    if {$write && [dict exists $runtime write_broker]} {set broker [dict get $runtime write_broker]}
    if {$write && [dict exists $runtime teamPersist]} {
        tailcall {*}[dict get $runtime teamPersist] $broker $operation {*}$args
    }
    tailcall {*}$broker $operation {*}$args
}

proc ::ttrek::web::host::persist {db tables write operation args} {
    if {$db eq {}} {fail 403 "No database bound to this invocation"}
    set callbacks [dict create db_dialect [list ::tpersist::db_dialect $db] \
        db_execute [list ::tpersist::db_execute $db] db_increment [list ::tpersist::db_increment $db]]
    persist_with $tables $write $callbacks $operation {*}$args
}

# The launcher supplies the visible schema and execution prefixes. Only a
# validated logical operation is passed on to the backend.
proc ::ttrek::web::host::persist_with {tables write callbacks operation args} {
    switch -exact -- $operation {
        db_tables - db_dialect {
            if {[llength $args]} {fail 400 "Unexpected arguments"}
            if {$operation eq "db_tables"} {return [dict keys $tables]}
            return [{*}[dict get $callbacks db_dialect]]
        }
        preset_insert {
            # Only the trusted pack loader calls this operation. Handler
            # db_execute statements still reject a rows clause.
            if {!$write} {fail 403 "This invocation is read-only"}
            lassign $args name rows key
            if {[llength $args] != 3 || ![dict exists $tables $name] ||
                [llength $rows] < 1 || [llength $rows] > 64} {fail 400 "Invalid preset batch"}
            set table [dict get $tables $name columns]
            set returning {id}
            if {$key ne {}} {lappend returning $key}
            columns $table $returning
            foreach row $rows {
                columns $table [dict keys $row] "Cannot assign app field"
                dict for {field node} $row {
                    if {$field in {id ttrek_owner_id} || [dict get $node node] ni {value null}} {
                        fail 400 "Invalid preset assignment"
                    }
                }
            }
            set query [::tpersist::db_insert_rows [::tpersist::db_insert $name] $rows -expressions]
            return [{*}[dict get $callbacks db_execute] [::tpersist::db_returning $query {*}$returning]]
        }
        db_execute {
            set options [lassign $args query]
            if {[llength $options] % 2} {fail 400 "Expected execution options"}
            foreach {key value} $options {
                if {$key ni {-nulls -params}} {fail 400 "Unsupported execution option"}
            }
            set query [statement $tables $write $query [dict getdef $callbacks read_table {}]]
            set command [dict get $callbacks db_execute]
            if {[dict get $query kind] eq "select" && [dict exists $callbacks db_execute_select]} {
                set command [dict get $callbacks db_execute_select]
            }
            return [{*}$command $query {*}$options]
        }
        db_increment {
            if {!$write} {fail 403 "This invocation is read-only"}
            set options [lassign $args name keys counter]
            if {![dict exists $tables $name] || [llength $options] % 2} {fail 400 "Invalid counter"}
            set table [dict get $tables $name columns]
            if {![dict exists $table $counter] || [dict get $table $counter type] ni {integer bigint} ||
                ![dict getdef $table $counter not_null false]} {fail 400 "Expected a non-null integer counter"}
            columns $table [concat [dict keys $keys] [list $counter]]
            foreach {key fields} $options {
                if {$key ni {-initial -types}} {fail 400 "Unsupported counter option"}
                columns $table [dict keys $fields]
            }
            return [{*}[dict get $callbacks db_increment] $name $keys $counter {*}$options]
        }
        default {fail 400 "Unknown persist operation"}
    }
}
