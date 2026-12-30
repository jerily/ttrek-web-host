# Portable revision data. Only the trusted launcher reads the archive or receives
# a database handle. Generated handlers see named resources and a paged row API.
# Keep this file identical in ttrek.ai/shared/library and ttrek-web-host/library.
package require tpersist 0.1.14
package require tjson 1.0.30

namespace eval ::ttrek::web::packs {
    namespace import ::tpersist::db_*
    variable maxPresetRows 16384
}

proc ::ttrek::web::packs::fail {code reason} {
    return -code error -errorcode [list TTREK DATA $code] $reason
}

proc ::ttrek::web::packs::identifier {name} {
    if {![regexp {^[a-z][a-z0-9_]{0,39}$} $name] || [regexp {^(sqlite_|pg_|ttrek_)} $name]} {
        error "Invalid data identifier: $name"
    }
    return $name
}

proc ::ttrek::web::packs::node {entry type} {
    if {[lindex $entry 0] ne $type} {error "Expected a $type data declaration"}
    return [lindex $entry 1]
}

proc ::ttrek::web::packs::fields {entry required {optional {}}} {
    set result {}
    dict for {key field} [node $entry M] {
        if {[dict exists $required $key]} {
            set type [dict get $required $key]
        } elseif {[dict exists $optional $key]} {
            set type [dict get $optional $key]
        } else {error "Unknown data declaration field: $key"}
        if {$type eq "any"} {dict set result $key $field} else {dict set result $key [node $field $type]}
    }
    foreach key [dict keys $required] {
        if {![dict exists $result $key]} {error "Missing data declaration field: $key"}
    }
    return $result
}

# Reject links at each level, hidden files, nested directories, and files that
# the manifest does not declare. This also applies to revisions without packs.
proc ::ttrek::web::packs::check_files {root paths} {
    set dir [file join $root data]
    try {set type [file type $dir]} trap {POSIX ENOENT} {} {
        if {[llength $paths]} {error "Missing data/ directory"}
        return
    }
    if {$type ne "directory"} {error "Expected a regular data/ directory"}
    set found {}
    foreach part [glob -directory $dir -tails -nocomplain * .*] {
        if {$part in {. ..}} continue
        set sub [file join $dir $part]
        if {$part ni {reference presets} || [file type $sub] ne "directory"} {
            error "Unexpected entry under data/: $part"
        }
        foreach tail [glob -directory $sub -tails -nocomplain * .*] {
            if {$tail in {. ..}} continue
            set path data/$part/$tail
            if {$path ni $paths || [file type [file join $sub $tail]] ne "file"} {
                error "Undeclared or irregular data file: $path"
            }
            lappend found $path
        }
    }
    foreach path $paths {
        if {$path ni $found} {error "Missing declared pack: $path"}
    }
}

# Check the transport schema before tpersist creates any staging object. The
# archive carries values and ordinary portable keys; the live app supplies its
# own schema, constraints and ownership. No archive DDL runs on the app store.
proc ::ttrek::web::packs::archive_schema {bytes} {
    set newline [string first "\n" $bytes]
    if {$newline < 0} {error "JSONL archive has no row or completion footer"}
    set first [encoding convertfrom -profile strict utf-8 [string range $bytes 0 $newline]]
    set header [node [::tjson::json_to_typed -maxbytes 1048576 -maxdepth 32 $first] M]
    set document [::tpersist::_schemaDocument [::tjson::typed_to_json [dict get $header schema]]]
    set tables {}
    foreach spec [dict get $document tables] {
        set name [identifier [dict get $spec name]]
        if {[dict exists $spec schema] || [dict exists $spec virtual] || [dict exists $tables $name]} {
            error "Unexpected or duplicate archive table: $name"
        }
        set columns [dict get $spec columns]
        if {[dict size $columns] > 64} {error "Too many archive columns: $name"}
        dict for {column field} $columns {
            identifier $column
            if {[dict get $field type] ni {integer bigint boolean real double decimal date timestamp text varchar}} {
                error "Unsupported archive column type: $name.$column"
            }
        }
        dict set tables $name $columns
    }
    if {![dict size $tables] || [dict size $tables] > 16} {
        error "An archive requires 1 to 16 tables"
    }
    if {[llength [dict get $document indexes]] > 64} {error "Too many archive indexes"}
    return $tables
}

proc ::ttrek::web::packs::read_archive {path expected} {
    variable maxPresetRows
    package require thashlib
    # Only pinned reference archives carry an expected digest.
    set limit [expr {$expected eq {} ? 1048576 : 262144}]
    set rowLimit [expr {$expected eq {} ? $maxPresetRows : 8192}]
    set file [open $path rb]
    try {set bytes [read $file [expr {$limit+1}]]} finally {close $file}
    if {[string length $bytes] > $limit} {error "Data archive exceeds [expr {$limit/1024}] KiB"}
    set digest [::thashlib::sha256 -hex $bytes]
    if {$expected ne {} && $expected ne $digest} {error "Reference archive digest mismatch"}
    set tables [archive_schema $bytes]
    # The parsed, hashed bytes are the ones we import, including for a zipfs
    # revision. A concurrent edit cannot change the contents between the checks.
    set temp [file tempfile archive]
    try {
        try {
            chan configure $temp -translation binary
            puts -nonewline $temp $bytes
        } finally {close $temp}
        set db [db_connect -dialect sqlite -database :memory: -autobegin false]
        try {
            set deadline [expr {[clock milliseconds]+3000}]
            set counts [db_import_jsonl $db $archive -max_bytes $limit -deadline $deadline]
            set rowCount 0
            set contents {}
            dict for {name columns} $tables {
                if {[incr rowCount [dict get $counts $name]] > $rowLimit} {error "Data archive exceeds $rowLimit rows"}
                set rows [dict get [db_execute $db [db_select $name -columns [dict keys $columns]]] rows]
                dict set contents $name [dict create columns $columns rows $rows]
            }
        } finally {db_disconnect $db}
    } finally {file delete $archive}
    return [dict create digest $digest tables $contents]
}

proc ::ttrek::web::packs::require_table {tables projectTables name} {
    identifier $name
    if {$name ni $projectTables || ![dict exists $tables $name]} {error "Expected an app-owned table: $name"}
    return [dict get $tables $name]
}

proc ::ttrek::web::packs::column {table columns name} {
    identifier $name
    if {![dict exists $columns $name]} {error "Unknown column: $table.$name"}
    return [dict get $columns $name]
}

proc ::ttrek::web::packs::scope {entry tables projectTables} {
    if {$entry eq {S app}} {return {}}
    set scope [fields $entry {membershipTable S organizationColumn S memberColumn S roleColumn S roles L}]
    set name [dict get $scope membershipTable]
    set table [require_table $tables $projectTables $name]
    set seen {}
    foreach field {organizationColumn memberColumn roleColumn} {
        set key [dict get $scope $field]
        column $name [dict get $table columns] $key
        if {$key in $seen} {error "Membership columns must be distinct"}
        lappend seen $key
    }
    set roles {}
    foreach role [dict get $scope roles] {
        set value [node $role S]
        if {[string trim $value] eq {} || [string length $value] > 128 || $value in $roles} {
            error "Invalid preset membership role"
        }
        lappend roles $value
    }
    if {![llength $roles] || [llength $roles] > 32} {error "Specify 1 to 32 preset membership roles"}
    dict set scope roles $roles
    return $scope
}

# Validate bindings when the revision is prepared, including dialect differences
# (SQLite accepts a string in an INTEGER column and ignores VARCHAR lengths).
proc ::ttrek::web::packs::mapped_column {sourceSpec destination rows source targetName} {
    set from [dict get $sourceSpec type]
    set to [dict get $destination type]
    if {$from ne $to && !($from in {text varchar} && $to in {text varchar decimal}) &&
        !($from in {integer bigint} && $to in {integer bigint}) && !($from in {real double} && $to in {real double})} {
        error "Incompatible preset types: $source ($from) -> $targetName ($to)"
    }
    foreach row $rows {
        if {![dict exists $row $source]} {
            if {[dict getdef $destination not_null false]} {error "NULL is not allowed: $targetName"}
            continue
        }
        set value [dict get $row $source]
        if {[string length [encoding convertto utf-8 $value]] > 16384 || [string first \x00 $value] >= 0} {
            error "Invalid preset value: $targetName"
        }
        switch -- $to {
            varchar {if {[string length $value] > [dict get $destination length]} {error "Preset value exceeds $targetName length"}}
            boolean {if {![string is boolean -strict $value]} {error "Invalid preset boolean: $targetName"}}
            integer - bigint {
                if {![regexp {^-?(0|[1-9][0-9]*)$} $value] || ![string is wideinteger -strict $value] ||
                    ($to eq "integer" && ($value < -2147483648 || $value > 2147483647))} {error "Invalid preset integer: $targetName"}
            }
            real - double {
                if {![regexp {^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$} $value]} {error "Invalid preset number: $targetName"}
            }
            decimal {
                if {![regexp {^-?([0-9]+)(?:\.([0-9]+))?$} $value -> whole fraction]} {error "Invalid preset decimal: $targetName"}
                if {[dict exists $destination precision]} {
                    set scale [dict getdef $destination scale 0]
                    if {[string length [string trimleft $whole 0]] > [dict get $destination precision]-$scale ||
                        [string length [string trimright $fraction 0]] > $scale} {
                        error "Preset value exceeds $targetName precision or scale"
                    }
                }
            }
        }
    }
}

# Order rows for insertion when a binding maps local IDs within its own table.
# Process each edge once. Only insertion order changes, so previews and
# reference readers still see the archive in its original order.
proc ::ttrek::web::packs::parent_first {source rows key columns} {
    set children {}
    set order {}
    set index 0
    foreach row $rows {
        set pending($index) 0
        foreach col $columns {
            if {![dict exists $row $col]} continue
            dict lappend children [dict get $row $col] $index
            incr pending($index)
        }
        if {!$pending($index)} {lappend order $index}
        incr index
    }
    for {set head 0} {$head < [llength $order]} {incr head} {
        set row [lindex $rows [lindex $order $head]]
        foreach child [dict getdef $children [dict get $row $key] {}] {
            if {[incr pending($child) -1] == 0} {lappend order $child}
        }
    }
    if {[llength $order] != [llength $rows]} {error "Cyclic parent references in preset table $source"}
    return $order
}

proc ::ttrek::web::packs::bind_preset {preset archive tables projectTables} {
    variable maxPresetRows
    set bindings {}
    set keys {}
    set referenced {}
    set dests {}
    set total 0
    set memberships [dict get $preset scope]
    foreach entry [dict get $preset tables] {
        set binding [fields $entry {source S target S key S columns M} {scopeColumn S references M}]
        dict with binding {}
        if {![dict exists $archive tables $source] || [dict exists $bindings $source] || $target in $dests} {
            error "Unknown or repeated preset table binding: $source -> $target"
        }
        lappend dests $target
        if {$memberships ne {} && $target eq [dict get $memberships membershipTable]} {
            error "A preset cannot populate its authorization table: $target"
        }
        set dest [require_table $tables $projectTables $target]
        set sourceSpec [dict get $archive tables $source]
        set srcCols [dict get $sourceSpec columns]
        set destCols [dict get $dest columns]
        column $source $srcCols $key
        set available {}
        foreach row [dict get $sourceSpec rows] {
            set value [dict getdef $row $key {}]
            if {$value eq {} || [string length $value] > 256 || [dict exists $available $value]} {
                error "Pack keys in $source.$key must be nonempty and unique"
            }
            dict set available $value 1
        }
        if {[incr total [dict size $available]] > $maxPresetRows} {error "A preset can apply at most $maxPresetRows rows"}
        set assigned {id ttrek_owner_id}
        if {$memberships ne {}} {
            if {![dict exists $binding scopeColumn]} {error "Organization preset needs scopeColumn for $target"}
            set col [dict get $binding scopeColumn]
            set orgType [dict get $tables [dict get $memberships membershipTable] columns [dict get $memberships organizationColumn] type]
            set dstType [dict get [column $target $destCols $col] type]
            if {$dstType ne $orgType && !($orgType in {text varchar} && $dstType in {text varchar})} {
                error "Organization column type differs for $target.$col"
            }
            if {$col in $assigned} {error "Invalid preset scope column: $target.$col"}
            lappend assigned $col
        } elseif {[dict exists $binding scopeColumn]} {error "scopeColumn requires organization scope"}
        set fieldMap {}
        dict for {src value} $columns {
            set dst [node $value S]
            if {$dst in $assigned} {error "Repeated or reserved preset destination: $target.$dst"}
            mapped_column [column $source $srcCols $src] [column $target $destCols $dst] \
                [dict get $sourceSpec rows] $src "$target.$dst"
            lappend assigned $dst
            dict set fieldMap $src $dst
        }
        dict set binding columns $fieldMap
        dict set keys $source $available
        set refs {}
        set selfColumns {}
        dict for {dst value} [dict getdef $binding references {}] {
            set ref [fields $value {table S column S}]
            set parent [dict get $ref table]
            dict set referenced $parent 1
            set src [dict get $ref column]
            column $source $srcCols $src
            if {[dict get [column $target $destCols $dst] type] ne "integer" ||
                $dst in $assigned || ![dict exists $keys $parent]} {
                error "Expected a local ID reference to this table or a preceding table: $target.$dst"
            }
            foreach row [dict get $sourceSpec rows] {
                if {![dict exists $row $src] && [dict getdef $destCols $dst not_null false]} {
                    error "Missing required parent key: $source.$src"
                }
                if {[dict exists $row $src] && ![dict exists $keys $parent [dict get $row $src]]} {
                    error "Unknown parent key for $source.$src"
                }
            }
            if {$parent eq $source} {
                set parentTarget $target
                lappend selfColumns $src
            } else {
                set parentTarget [dict get $bindings $parent target]
            }
            set fkFound 0
            foreach fk [dict getdef $dest foreign_keys {}] {
                if {[dict get $fk columns] eq [list $dst] && [dict get $fk referenced_columns] eq {id} &&
                    [dict get $fk table name] eq $parentTarget} {set fkFound 1}
            }
            if {!$fkFound} {error "$target.$dst requires a foreign key to $parentTarget.id"}
            lappend assigned $dst
            dict set refs $dst $ref
        }
        foreach fk [dict getdef $dest foreign_keys {}] {
            foreach col [dict get $fk columns] {
                if {$col in [dict values $fieldMap]} {error "Map foreign key $target.$col with references or scopeColumn"}
            }
        }
        dict set binding references $refs
        dict for {col spec} $destCols {
            if {[dict getdef $spec not_null false] && $col ni $assigned && ![dict exists $spec default]} {
                error "Missing required preset binding: $target.$col"
            }
        }
        if {[llength $selfColumns]} {
            dict set binding rowOrder [parent_first $source [dict get $sourceSpec rows] $key $selfColumns]
        }
        dict set bindings $source $binding
    }
    if {![dict size $bindings]} {error "A preset requires a table binding"}
    # RETURNING order is unspecified. A mapped key can correlate generated
    # IDs only when writing it preserves its exact representation.
    foreach source [dict keys $referenced] {
        set binding [dict get $bindings $source]
        set mapped [dict getdef $binding columns [dict get $binding key] {}]
        if {$mapped ne {} && [dict get $tables [dict get $binding target] columns $mapped type] in {text varchar}} {
            dict set bindings $source returnKey $mapped
        } else {
            dict set bindings $source returnKey {}
        }
    }
    dict set preset tables $bindings
    dict set preset row_count $total
    return $preset
}

proc ::ttrek::web::packs::prepare {root refEntries presetEntries tables projectTables} {
    if {[dict size $refEntries]+[dict size $presetEntries] > 48} {error "Too many declared packs"}
    set refs {}
    set digests {}
    dict for {alias entry} $refEntries {
        identifier $alias
        set ref [fields $entry {id S release S sha256 S}]
        foreach field {id release} {
            if {![regexp {^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$} [dict get $ref $field]]} {error "Invalid reference $field"}
        }
        set digest [dict get $ref sha256]
        if {![regexp {^[a-f0-9]{64}$} $digest]} {error "Invalid reference digest"}
        set path data/reference/$alias.jsonl
        dict set refs $alias $path
        dict set digests $path $digest
    }
    set presets {}
    dict for {id entry} $presetEntries {
        identifier $id
        set preset [fields $entry {purpose S label S version S permission S scope any tables L} {file S reference S}]
        identifier [dict get $preset purpose]
        foreach key {label version} {
            set value [dict get $preset $key]
            if {[string trim $value] eq {} || [string length $value] > 160} {error "Invalid preset $key"}
        }
        if {![regexp {^[a-z][a-z0-9_.:-]{0,127}$} [dict get $preset permission]]} {error "Invalid preset permission"}
        dict set preset scope [scope [dict get $preset scope] $tables $projectTables]
        if {[dict exists $preset file] == [dict exists $preset reference]} {error "Specify either file or reference for preset $id"}
        if {[dict exists $preset file]} {
            set path [dict get $preset file]
            if {![regexp {^data/presets/([a-z][a-z0-9_]{0,39})\.jsonl$} $path -> name]} {error "Invalid preset file: $path"}
            identifier $name
            dict set digests $path {}
        } else {
            set reference [dict get $preset reference]
            if {![dict exists $refs $reference]} {error "Unknown reference pack: $reference"}
            set path [dict get $refs $reference]
        }
        dict set preset file $path
        dict set presets $id $preset
    }
    check_files $root [dict keys $digests]
    if {![dict size $digests]} {return {}}
    set archives {}
    set totalBytes 0
    dict for {path digest} $digests {
        set absolute [file join $root $path]
        if {[incr totalBytes [file size $absolute]] > 4194304} {error "Data exceeds 4 MiB"}
        if {[catch {read_archive $absolute $digest} archive]} {error "$path: $archive"}
        dict set archives $path $archive
    }
    dict for {id preset} $presets {
        if {[catch {bind_preset $preset [dict get $archives [dict get $preset file]] $tables $projectTables} bound]} {
            error "Preset $id: $bound"
        }
        dict set presets $id $bound
    }
    return [dict create archives $archives references $refs presets $presets]
}

# Staged NULLs are represented by absent dict keys, as in normal tpersist
# result rows. Keep reads paged independently of the handler channel budget.
proc ::ttrek::web::packs::page {rows {offset 0} {limit 100}} {
    if {![string is entier -strict $offset] || $offset < 0 ||
        ![string is entier -strict $limit] || $limit < 1 || $limit > 100} {
        fail 400 "Expected a nonnegative offset and a page size from 1 to 100"
    }
    set items [lrange $rows $offset [expr {$offset+$limit-1}]]
    if {[string length [encoding convertto utf-8 $items]] > 262144} {fail 422 "Choose a smaller data page"}
    return $items
}

proc ::ttrek::web::packs::source_table {plan path table} {
    if {![dict exists $plan archives $path tables $table]} {fail 400 "Unknown archive table"}
    return [dict get $plan archives $path tables $table]
}

# Resolve scope from the verified route, user and current membership, never
# from a value in the archive. A same-origin, CSRF-checked writable invocation
# is bound by the launcher before passing POST here.
proc ::ttrek::web::packs::authorize {preset persist method user permission args} {
    if {$method ne "POST" || [dict getdef $user id {}] eq {} ||
        $permission ne [dict get $preset permission]} {fail 403 "Preset setup requires its authorized POST route"}
    set scope [dict get $preset scope]
    if {$scope eq {}} {
        if {[llength $args]} {fail 400 "This preset uses application scope"}
        return {}
    }
    if {[llength $args] != 1} {fail 400 "Specify the organization for preset setup"}
    set org [lindex $args 0]
    if {[string trim $org] eq {} || [string length $org] > 256 || [string first \x00 $org] >= 0} {
        fail 400 "Invalid organization"
    }
    set roles [lmap role [dict get $scope roles] {db_value $role}]
    set orgColumn [dict get $scope organizationColumn]
    set query [db_select [dict get $scope membershipTable] -columns [list $orgColumn]]
    set query [db_where $query [db_eq [db_col [dict get $scope memberColumn]] [db_value [dict get $user id]]]]
    set query [db_where $query [db_eq [db_col [dict get $scope organizationColumn]] [db_value $org]]]
    set query [db_where $query [db_in [db_col [dict get $scope roleColumn]] $roles]]
    set rows [dict get [{*}$persist db_execute [db_limit $query 1]] rows]
    if {![llength $rows]} {
        fail 403 "Preset setup requires an authorized organization member"
    }
    # Use the stored representation (e.g. integer 1 even if the request used
    # "01") for both destination writes and the unique receipt key.
    return [dict get [lindex $rows 0] $orgColumn]
}

# The broker excludes tables beginning with ttrek_. Even a generated handler
# that can edit its target rows cannot accidentally delete the setup receipt.
proc ::ttrek::web::packs::claim {db prefix schema receipt} {
    set name ttrek_preset_receipts
    if {$schema eq {}} {set table [db_table $name]} else {set table [db_table $name -schema $schema]}
    set definition [db_define_table $name {
        purpose {type varchar length 40 not_null true} scope {type varchar length 256 not_null true} preset {type text not_null true}
        version {type text not_null true} digest {type text not_null true} actor {type text not_null true}
        row_count {type integer not_null true}
    } -primary_key {purpose scope}]
    if {$schema ne {}} {dict set definition schema $schema}
    set opts {}
    if {$prefix ne {}} {set opts [list -prefix $prefix]}
    # Concurrent CREATE TABLE IF NOT EXISTS in PostgreSQL can race on catalog
    # entries on the very first setup. Serialize first use in the same schema.
    if {[db_dialect $db] eq "postgresql"} {
        ::tpersist::_raw $db {SELECT pg_advisory_xact_lock(hashtextextended(:resource, 42))} \
            [dict create resource [list $schema $prefix $name]]
    }
    db_create_table $db $definition -if_not_exists true {*}$opts
    set insert [db_values [db_insert $table] $receipt]
    set insert [db_returning [db_on_conflict $insert {purpose scope} {}] purpose]
    if {[llength [dict get [db_execute $db $insert {*}$opts] rows]]} {return {}}
    set query [db_where [db_select $table] -expr {purpose = :purpose AND scope = :scope}]
    set existing [lindex [dict get [db_execute $db $query {*}$opts \
        -params [dict create purpose [dict get $receipt purpose] scope [dict get $receipt scope]]] rows] 0]
    if {[dict get $existing preset] ne [dict get $receipt preset]} {
        fail 409 "A different preset already initialized this setup purpose"
    }
    return $existing
}

# Flush at a self-reference boundary so every parent ID is available before
# building its children. Keep individual inserts for default-only rows,
# older tpersist versions and parent keys without an exact stored representation.
proc ::ttrek::web::packs::insert_batch {persist src binding deadline} {
    upvar 1 batch batch pending pending localIDs localIDs
    if {[clock milliseconds] >= $deadline} {fail 422 "Preset exceeded the apply deadline"}
    set target [dict get $binding target]
    set count [llength $batch]
    set key [dict getdef $binding returnKey {}]
    if {$count == 1} {
        set query [db_returning [db_values [db_insert $target] [lindex $batch 0] -expressions] id]
        set result [{*}$persist db_execute $query]
    } else {
        set result [{*}$persist preset_insert $target $batch $key]
    }
    if {[clock milliseconds] >= $deadline} {fail 422 "Preset exceeded the apply deadline"}
    set created [dict get $result rows]
    if {[llength $created] != $count} {fail 409 "Incomplete preset insert"}
    if {[dict exists $binding returnKey]} {
        foreach record $created {
            if {$count == 1} {
                set value [lindex [dict keys $pending] 0]
            } else {
                set value [dict get $record $key]
                if {![dict exists $pending $value]} {fail 409 "Inconsistent preset key"}
                dict unset pending $value
            }
            dict set localIDs $src $value [dict get $record id]
        }
    }
    set batch {}
    set pending {}
}

proc ::ttrek::web::packs::copy_preset {db prefix schema persist actor org id preset archive} {
    set receipt [dict create purpose [dict get $preset purpose] scope $org preset $id version [dict get $preset version] \
        digest [dict get $archive digest] actor $actor row_count [dict get $preset row_count]]
    set existing [claim $db $prefix $schema $receipt]
    if {$existing ne {}} {return $existing}
    set deadline [expr {[clock milliseconds]+5000}]
    set localIDs {}
    dict for {src binding} [dict get $preset tables] {
        set target [dict get $binding target]
        set existingRows [db_select $target -columns {id}]
        if {$org ne {}} {
            set existingRows [db_where $existingRows [db_eq [db_col [dict get $binding scopeColumn]] [db_value $org]]]
        }
        if {[llength [dict get [{*}$persist db_execute [db_limit $existingRows 1]] rows]]} {
            fail 409 "Preset target $target already contains records in this scope"
        }
        set rows [dict get $archive tables $src rows]
        if {[dict exists $binding rowOrder]} {
            set rows [lmap index [dict get $binding rowOrder] {lindex $rows $index}]
        }
        set batch {}
        set pending {}
        set limit 64
        if {![llength [info commands ::tpersist::db_insert_rows]] ||
            ([dict exists $binding returnKey] && [dict get $binding returnKey] eq {})} {set limit 1}
        foreach row $rows {
            if {[clock milliseconds] >= $deadline} {fail 422 "Preset exceeded the apply deadline"}
            set values {}
            dict for {from to} [dict get $binding columns] {
                if {[dict exists $row $from]} {
                    dict set values $to [db_value [dict get $row $from]]
                } else {dict set values $to [db_null]}
            }
            if {$org ne {}} {dict set values [dict get $binding scopeColumn] [db_value $org]}
            dict for {to ref} [dict get $binding references] {
                set from [dict get $ref column]
                if {[dict exists $row $from]} {
                    if {[dict get $ref table] eq $src && [dict exists $pending [dict get $row $from]]} {
                        insert_batch $persist $src $binding $deadline
                    }
                    set parent [dict get $localIDs [dict get $ref table] [dict get $row $from]]
                    dict set values $to [db_value $parent]
                } else {dict set values $to [db_null]}
            }
            lappend batch $values
            dict set pending [dict get $row [dict get $binding key]] 1
            if {[llength $batch] >= $limit || ![dict size $values]} {
                insert_batch $persist $src $binding $deadline
            }
        }
        if {[llength $batch]} {insert_batch $persist $src $binding $deadline}
    }
    return $receipt
}

proc ::ttrek::web::packs::command {plan persist db prefix schema method user permission operation args} {
    switch -- $operation {
        presets {
            if {[llength $args] > 1} {fail 400 "Expected pack presets ?purpose?"}
            set list {}
            dict for {id preset} [dict getdef $plan presets {}] {
                if {[llength $args] && [dict get $preset purpose] ne [lindex $args 0]} continue
                lappend list [dict create id $id purpose [dict get $preset purpose] label [dict get $preset label] \
                    version [dict get $preset version]]
            }
            return $list
        }
        list - lookup {
            set paging [lassign $args alias table]
            if {![dict exists $plan references $alias]} {fail 400 "Unknown reference data"}
            set source [source_table $plan [dict get $plan references $alias] $table]
            if {$operation eq "list"} {
                if {[llength $paging] > 2} {fail 400 "Expected pack list alias table ?offset? ?limit?"}
                return [page [dict get $source rows] {*}$paging]
            }
            lassign $paging col key
            if {[llength $paging] != 2 || ![dict exists $source columns $col]} {fail 400 "Expected pack lookup alias table column key"}
            set match {}
            foreach row [dict get $source rows] {
                if {[dict exists $row $col] && [dict get $row $col] eq $key} {
                    if {$match ne {}} {fail 409 "Lookup matches multiple reference rows"}
                    set match $row
                }
            }
            return $match
        }
        preview - apply {
            set other [lassign $args id]
            if {![dict exists $plan presets $id]} {fail 400 "Unknown preset"}
            set preset [dict get $plan presets $id]
            set path [dict get $preset file]
            if {$operation eq "preview"} {
                set paging [lassign $other table]
                if {![dict exists $preset tables $table] || [llength $paging] > 2} {
                    fail 400 "Expected pack preview preset sourceTable ?offset? ?limit?"
                }
                return [page [dict get [source_table $plan $path $table] rows] {*}$paging]
            }
            if {$persist eq {} || $db eq {} || ![dict get [::tpersist::_connection $db] transaction]} {
                fail 403 "Preset application needs a writable request transaction"
            }
            # The receipt DDL must roll back with the request and tpersist must
            # return each inserted ID to resolve references. MySQL lacks both.
            if {[db_dialect $db] ni {sqlite postgresql}} {
                fail 422 "Preset application requires SQLite or PostgreSQL"
            }
            return [db_transaction $db {
                set org [authorize $preset $persist $method $user $permission {*}$other]
                copy_preset $db $prefix $schema $persist [dict get $user id] $org $id $preset [dict get $plan archives $path]
            }]
        }
        default {fail 400 "Unknown pack operation: $operation"}
    }
}
