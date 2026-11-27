# ttrek-web-host

A private Tcl 9.1 host for standalone web apps. The trusted launcher owns the server, database connection, provider objects and keys. Application procedures execute in fresh safe Tcl interpreters with commands supplied by `ttrek-web-adapters`.

## A public application

Place this procedure in `library/cards.tcl`.

```tcl
proc ::app::home {request params user} {
    return [respond 200 "Welcome"]
}
```

The trusted launcher declares the modules and routes. This example can run without accounts, payment keys, or a schema.

```tcl
package require ttrek-web-host 0.1.0
set root [file dirname [file normalize [info script]]]
set app [dict create package cards root $root modules cards database cards.sqlite3 \
    public home routes {GET / home} handler ::app::home]
proc open_cards {config initialize} {
    ::ttrek::web::host::open_site $::app $config $initialize
}
proc configure_cards {file} {::ttrek::web::host::configuration $::app $file}
```

In a separate entry script, source the launcher above, then call
`::ttrek::web::host::serve Cards $launcher configure_cards open_cards $argv`.
The launcher path must be safe to source in each worker. Its `etc/config.ini` supplies
`[site]` options `origin`, `listen_host`, `port`, and `data_directory`. Pass
`--config file` to override them. Relative data paths resolve against the working directory.

## Handler execution

`initialize modulePaths templates ?schemaPath?` reads the app modules and declared table definitions once. `run runtime handler request params user ?db? ?write? ?bindings? ?lockStatement? ?transactionMode? ?finishPrefix?` creates a safe child in the caller's Tcl process, installs the adapters and execution limits, loads the module definitions, checks the three required arguments, and binds the capabilities for this invocation. An optional trusted finish prefix converts the result before a request transaction commits. The host deletes the child on completion. Supply binding names and trusted command prefixes from the launcher.

The standalone router builds the handler's request with `method`, `path`, `action`, `csrf` and `input body`. Raw cookies, server configuration and DB handles stay in the parent. `respond`, `respond_json`, `redirect` and `render` produce the HTTP result. The host authorizes and resolves returned widget plans through the registry.

Declare a tpersist JSON file under `schema` to enable app queries. The persistence broker checks table and column references against that schema. SELECT operations return up to 100 rows per page. Apply the authenticated owner's predicates in the handler for private data. Only an authenticated same-origin POST receives request write access. By default a writable invocation runs in one transaction. List actions that perform provider I/O under `scoped_transactions` to commit short local operations independently. In scoped mode the broker permits writes only inside `atomic`. The safe command `atomic [list ::app::procedure arg ...]` executes the child procedure inside a host-owned transaction. Errors roll back before returning to the caller. A configured `mode_guard` also acquires SQLite's write lock before the child reads.

## Mounted services

An application can opt into `accounts_enabled` and `payments_enabled`, register widget providers, supply OpenAPI operations and declare required permissions per action. The host binds each provider's manifest-declared handler command for the current user. The `capabilities` dictionary selects additional operations per route. A `record` declaration names the table, owner, key, encrypted field and purpose. An optional sharing table authorizes other readers. A `billing` declaration relates an app record and buyer to their provider checkout. Routes request only the operations they use.

The `refresh` and `job` declarations select separate safe invocations for provider reconciliation. The periodic job selects records, then the host binds each invocation to its buyer and checkout. A provider request runs outside app transactions. The application applies verified outcomes in a short `atomic` call.

See the `example-shop` launcher for the complete storefront configuration. Run `make test TCLSH=/path/to/tclsh9.1` with the dependencies on Tcl’s package path.
