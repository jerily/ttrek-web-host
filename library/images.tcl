# The download index binds manifest image names to prepared WebPs. Build the route
# list from declared widths so every registered URL resolves to a local asset.
proc ::ttrek::web::host::bundled_images {root} {
    set index [file join $root ttrek-images.json]
    if {![file exists $index]} {return {}}
    set data {}
    foreach name {ttrek-images.json app.json} {
        set path [file join $root $name]
        if {[file type $path] ne "file" || [file size $path] > 65536} {error "Invalid bundled image metadata: $name"}
        lassign [::tjson::json_to_typed -maxbytes 65536 [::ttrek::web::core::read_text $path]] kind fields
        if {$kind ne "M"} {error "Invalid bundled image metadata: $name"}
        dict set data $name $fields
    }
    set index [dict get $data ttrek-images.json]
    lassign [dict get $data app.json images] kind images
    if {$kind ne "M" || [dict size $images] > 32 || [lsort [dict keys $images]] ne [lsort [dict keys $index]]} {
        error "Image index does not match app.json"
    }
    set result {}
    dict for {key digestNode} $index {
        lassign $digestNode type digest
        if {$type ne "S" || ![regexp {^[a-z][a-z0-9_-]{0,63}$} $key] || ![regexp {^[a-f0-9]{64}$} $digest]} {
            error "Invalid image index entry"
        }
        set selection [::ttrek::web::core::fields [dict get $images $key] {id S widths L}]
        lassign [dict get $selection widths] kind widths
        if {[llength $widths] < 1 || [llength $widths] > 8} {error "Invalid bundled widths for $key"}
        foreach item $widths {
            lassign $item kind width
            if {$kind ne "N" || ![regexp {^[1-9][0-9]{0,4}$} $width] || $width > 16384} {error "Invalid bundled width for $key"}
            set path $root
            foreach part [list ttrek-export images $digest $width.webp] {
                set path [file join $path $part]
                if {[file type $path] eq "link"} {error "Linked bundled image path"}
            }
            if {[file type $path] ne "file" || [file size $path] > 67108864} {error "Invalid bundled image file"}
            set url "/_ttrek/images/$digest/$width.webp"
            dict set result urls $key $width $url
            dict set result files $url $path
        }
    }
    return $result
}

proc ::ttrek::web::host::bundled_url {images cdn operation key args} {
    if {$operation eq "get_file_url" && ![llength $args]} {
        return [::ttrek::web::cdn::with_context $cdn {::ttrek::web::cdn::file_url $key}]
    }
    if {$operation eq "get_image_url" && [llength $args] == 1} {
        return [bundled_image_url $images $operation $key [lindex $args 0]]
    }
    error "Expected cdn get_file_url path or cdn get_image_url key width"
}

proc ::ttrek::web::host::bundled_image_url {urls operation key width} {
    if {$operation ne "get_image_url" || ![dict exists $urls $key $width]} {error "Undeclared image key or width"}
    return [dict get $urls $key $width]
}

proc ::ttrek::web::host::bundled_image {path request context params} {
    set headers [dict create content-type image/webp content-length [file size $path] x-content-type-options nosniff]
    if {[dict get $request method] eq "HEAD"} {return [dict create statusCode 200 headers $headers body {}]}
    set fd [open $path rb]
    try {
        return [dict create statusCode 200 headers $headers isBase64Encoded true body [binary encode base64 -maxlen 0 [read $fd]]]
    } finally {close $fd}
}
