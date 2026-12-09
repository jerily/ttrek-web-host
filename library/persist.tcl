proc ::ttrek::web::host::fail {code message} {
    return -code error -errorcode [list TTREK DATA $code] $message
}

proc ::ttrek::web::host::alias {name} {
    if {$name eq {} || [string first \x00 $name] >= 0 || [string match -nocase ttrek_* $name] ||
        [string length [encoding convertto utf-8 $name]] > 63} {fail 400 "Invalid app query alias"}
    return $name
}

# Resolve table aliases against this revision before examining any expression.
proc ::ttrek::web::host::bind_table {tables table bindingsVar} {
    upvar 1 $bindingsVar bindings
    set name [dict get $table name]
    if {[dict exists $table schema] || ![dict exists $tables $name]} {fail 400 "Unknown app table: $name"}
    set alias [alias [dict getdef $table alias $name]]
    if {[dict exists $bindings $alias]} {fail 400 "Duplicate table alias: $alias"}
    dict set bindings $alias [dict get $tables $name]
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
        foreach table $tables {
            foreach col [dict keys [dict get $bindings $table columns]] {lappend result [::tpersist::db_col $col -table $table]}
        }
    }
    if {[llength $result] > 128} {fail 400 "Too many result columns"}
    return $result
}

proc ::ttrek::web::host::columns {table names {message "Unknown app column"}} {
    foreach name $names {
        if {![dict exists $table $name]} {fail 400 "$message: $name"}
    }
}

proc ::ttrek::web::host::statement {tables write query} {
    set kind [dict get $query kind]
    if {$kind ni {select insert delete update}} {fail 400 "Unsupported app statement"}
    if {$kind ne "select" && !$write} {fail 403 "This invocation is read-only"}
    if {[dict exists $query insert_select]} {fail 400 "Unsupported app statement source"}
    set bindings {}
    set source [dict get $query table]
    bind_table $tables $source bindings
    set table [dict get $tables [dict get $source name] columns]
    set joins {}
    if {[llength [dict getdef $query joins {}]] > 4} {fail 400 "Too many joins"}
    foreach join [dict getdef $query joins {}] {
        bind_table $tables [dict get $join table] bindings
        dict set join on [expression [dict get $join on] $bindings]
        lappend joins $join
    }
    if {[llength $joins]} {dict set query joins $joins}
    if {$kind eq "select"} {
        if {![llength [dict getdef $query columns {}]]} {dict set query columns [list [::tpersist::db_star]]}
        set limit [dict getdef $query limit 100]
        if {![string is integer -strict $limit] || $limit < 0 || $limit > 100} {fail 400 "Invalid page limit"}
        dict set query limit $limit
    }
    foreach key {columns returning} {
        if {[dict exists $query $key]} {dict set query $key [projections [dict get $query $key] $bindings]}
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
    if {$write && [dict exists $runtime workspaceStore]} {
        tailcall ::ttrek::web::user::workspace_persist [dict get $runtime workspaceStore] [::tpersist::db_table team_memberships] $broker $operation {*}$args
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
        db_execute {
            set options [lassign $args query]
            if {[llength $options] % 2} {fail 400 "Expected execution options"}
            foreach {key value} $options {
                if {$key ni {-nulls -params}} {fail 400 "Unsupported execution option"}
            }
            set query [statement $tables $write $query]
            return [{*}[dict get $callbacks db_execute] $query {*}$options]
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
