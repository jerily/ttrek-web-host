# ttrek-web-host

A private Tcl 9.1 host for standalone web apps. The trusted launcher owns the server, database connection, provider objects and keys. Application procedures execute in fresh safe Tcl interpreters with commands supplied by `ttrek-web-adapters`.

## A public application

Place this procedure in `library/cards.tcl`.

```tcl
proc ::app::home {request params user} {
    return [respond 200 "Welcome"]
}
```

Declare `tpersist-sqlite` in the application's `ttrek.json` for this example. The trusted launcher declares the modules and routes. This example can run without accounts, payment keys, or a schema.

```tcl
package require ttrek-web-host 0.1.21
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

When a local app has a Stripe sandbox webhook enabled, startup prints the
`stripe listen` command for its configured origin and webhook path. Keep the
listener running in a second terminal with the app's test key in
`STRIPE_SECRET_KEY`. Use the listener's signing secret for the app's
`STRIPE_WEBHOOK_SECRET`. A nonempty `[payments] stripe_webhook_secret` in the
INI takes precedence. Restart the app after changing its signing secret.

## Account sign-in

Set `enabled_flows` and `default_flow` on the named `ttrek-web-user` mount. A standalone configuration can override them in `[mount@accounts]` when the mount ID is `accounts`. The trusted `[user]` section provides mail delivery and registration policies, including `registration_captcha` and `registration_honeypot` for the email entry form. For a Google client, supply `google_client_id`, `google_redirect_uri` and `google_client_secret` through the launcher's private configuration. The callback URL is the site's exact origin followed by its account prefix and `/google/callback`. [Account mounting guide](https://github.com/jerily/ttrek-web-user/blob/main/MOUNTING.md)

## Safe interpreter limits

Set any of these properties in the trusted `[site]` section or the configuration dictionary passed to `open_site`. Each handler invocation on that site gets a fresh set of limits. Values must be positive integers.

```ini
[site]
safe_interp_command_limit = 500000
safe_interp_time_limit = 15
safe_interp_recursion_limit = 150
```

These defaults allow 500,000 Tcl commands, 15 seconds, and 150 levels of recursion. To set interpreter-wide defaults, call `::ttrek::web::host::configure safe_interp_time_limit 30` in the trusted launcher loaded by each worker. Site settings override those defaults. Direct calls to `run` with a runtime from `initialize` use the current interpreter-wide defaults.

## Database configuration

The host opens one connection per worker and one on the master for startup and scheduled jobs. By default SQLite uses the app's `database` filename under `data_directory`, a 5000 ms busy timeout and WAL. Override the filename with `path` and the timeout with `timeout` in `[database]`.

For PostgreSQL or MySQL, supply the connection properties in a private `[database]` INI section or as the nested `database` dictionary passed to `open_site`:

```tcl
dict set config database [dict create dialect postgresql host localhost port 5432 \
    database cards user cards password $password]
```

Use `dialect mysql` and the MySQL endpoint. Server drivers use their default port when it is omitted. PostgreSQL accepts `sslmode`, `encoding` and `timeout`. MySQL accepts `socket` and the TDBC `ssl_ca`, `ssl_capath`, `ssl_cert`, `ssl_key` and `ssl_cipher` options. Declare the packages for the selected dialect in the application’s `ttrek.json`. SQLite uses `tpersist-sqlite`, PostgreSQL uses `tpersist-postgresql` and `libpq`, and MySQL uses `tpersist-mysql` and `libmysqlclient`. Applications with accounts also need the matching `tsession-sqlite`, `tsession-postgres`, or `tsession-mysql` package. On glibc systems, MySQL launchers should load `tpersist-mysql` before Tink. Create the target database and grant the application user permission to create its tables and indexes.

Provision the MySQL database with character set `utf8mb4` and collation `utf8mb4_0900_bin` so account, session and billing tables compare opaque IDs exactly, including case and trailing spaces. Existing tables retain their column collations when the database default changes.

The account mount selects the matching session adapter. Account sessions and billing share the app connection on all three dialects. The optional Google OAuth store supports SQLite and PostgreSQL. Keep `accounts.keys` with the database backup and use the same keys on every worker. The master generates keys when initializing a fresh account database.

## Handler execution

`initialize modulePaths templates ?schemaPath ...?` reads the app modules and declared table definitions once. `run runtime handler request params user ?db? ?write? ?bindings? ?lockStatement? ?transactionMode? ?finishPrefix?` creates a safe child in the caller's Tcl process, installs the adapters and execution limits, loads the module definitions, checks the three required arguments, and binds the capabilities for this invocation. An optional trusted finish prefix converts the result before a request transaction commits. The host deletes the child on completion. Supply binding names and trusted command prefixes from the launcher.

The standalone host provisions the core support ID table and uses the app package name as its sequence scope. An embedding launcher that builds runtimes with `initialize` can set `appScope` on each runtime to distinguish applications sharing a database. Initialize that database with `::ttrek::web::support_ids::initdb $db` before invoking writable handlers.

The standalone router builds the handler's request with `method`, `path`, `action`, `csrf` and `input body`. Raw cookies, server configuration and DB handles stay in the parent. `respond`, `respond_json`, `redirect` and `render` produce the HTTP result. The host authorizes and resolves returned widget plans through the registry.

### Embedding callbacks

The following procedures in `::ttrek::web::host` accept trusted Tcl command prefixes. A launcher constructs these in the parent process.

* `persist_with tables write callbacks operation ?arg ...?` checks operations against the supplied logical tables. Its `db_execute` callback receives the resolved statement and execution options. Its `db_increment` callback receives the table, keys, counter and options. Its `db_dialect` callback takes no arguments. An optional trusted `read_table table` callback maps each validated physical SELECT source into storage. It receives the logical table reference and returns a storage table reference preserving the logical qualifier. CTE references retain their declared names. An optional `db_execute_select` callback receives the resolved read query and its execution options. The broker answers `db_tables` from the visible schema. The standalone `persist` procedure supplies the connection's ordinary tpersist commands.
* `member_bindings mounts uid write ?request? ?context?` returns the safe-command bindings for prepared mount instances. Each entry supplies its prefix and a trusted `service`, `write_service`, or `request_service` as described below. Pass the access granted for this invocation.
* `invoke site handler input params user write commands ?transactions? ?finish? ?executor?` runs standalone handlers in a fresh safe Tcl interpreter. An embedding caller can explicitly pass an executor as the last argument to run in its own isolation boundary. It receives the preceding arguments, including the finish prefix. The executor owns execution and transaction scope and calls a supplied finish prefix with the raw result before committing. Standalone HTTP routes and scheduled jobs use the built-in safe runner.
* `handler_response templates maxWidgets fragments render result` returns the validated `statusCode`, `headers`, and `body`. A terminal widget page calls `fragments plan` and then `render templates name fields`. Supply empty prefixes for handlers that return ordinary responses only. The standalone `response` procedure also applies the site's HTTP headers.

Register shared masters in the app manifest, for example `"layoutContexts": {"layout-studio.jinja": "::app::studio_layout"}`. A generated page inherits the provider with `extends`. When mounting a native page with an app master, pass `-layout-context [::ttrek::web::host::layout_callback $site $master]` along with the selected master template. Account and billing setup do this automatically for the configured app layout. Both handlers and providers can call `asset add studio /style.css`. The master can iterate over `layout.css` and `layout.js`. [Layout provider and asset reference](https://github.com/jerily/ttrek.ai/blob/main/docs/render.md#shared-layout-context)

Declare a tpersist JSON file under `schema` to enable app queries. The persistence broker checks table and column references against that schema. SELECT operations return up to 100 rows per page. The broker checks every CTE and UNION branch against the visible schema, including the recursive term of a WITH RECURSIVE query. Its default page limit applies to the outer query. Apply the authenticated owner's predicates in the handler for private data. Only an authenticated same-origin POST receives request write access. By default a writable invocation runs in one transaction. List actions that perform provider I/O under `scoped_transactions` to commit short local operations independently. In scoped mode the broker permits writes only inside `atomic`. The safe command `atomic [list ::app::procedure arg ...]` executes the child procedure inside a host-owned transaction. Errors roll back before returning to the caller. A configured `mode_guard` also locks the guard row before the child reads (SQLite takes a database write lock).

For a generated app with several schema files, set the launcher's `schemas` to an ordered list of paths relative to its root. A launcher importing the generated layout can use the following. Filenames order the definitions so a parent table precedes children in other files. The single-file `schema` option also accepts paths containing spaces.

```tcl
set schemaFiles [lsort [glob -nocomplain -tails -directory [file join $root sql] *.json]]
dict set app schemas [lmap name $schemaFiles {file join sql $name}]
```

### Offline reference data and presets

Point the launcher's `root` at the unpacked revision, including `app.json`, `sql/` and `data/`. Set its writable `data_directory` outside the bundled `data/` directory. When `open_site` opens the app, it validates the declared JSONL archives and stages them privately. Reference data and preset previews are available before the app creates any records. Use `pack list alias table ?offset? ?limit?` and `pack lookup alias table column key` to read reference rows. Use `pack presets ?purpose?` and `pack preview preset sourceTable ?offset? ?limit?` to show the setup choices. The files travel with the revision and the launcher can use them offline.

For setup, enable accounts, bind the POST form's OpenAPI operation, and authorize its declared `access.permission` in the launcher. Submit the session's CSRF token under `csrf`. On an authenticated same-origin POST in request transaction mode, call `pack apply preset` for application scope or `pack apply preset organization` for organization scope. The launcher checks the declared route permission and current organization membership. The apply transaction inserts the selected records and writes the result in its private `ttrek_preset_receipts` table. Retrying returns the recorded receipt. [Data declaration and handler examples](https://github.com/jerily/ttrek.ai/blob/main/docs/data-packs.md)

Preset application supports SQLite and PostgreSQL. MySQL sites can list presets, preview their rows and read reference data offline. On MySQL, `pack apply` returns an error before executing any database commands.

## Browser bundles

In `app.json`, add `"assetBundles": ["markdown-editor"]` to use the editor from a standalone application. Mounted packages contribute their own requirements. A safe handler can call `asset use markdown-editor` before rendering an editing page. Add `{% include "page-assets.jinja" %}` to its master’s head. The host serves the catalog's prebuilt files at `/_ttrek/components/`.

Downloaded revisions can pin a catalog release through an exact `ttrek-web-components` dependency in `ttrek.json`. Each site's router resolves and serves files from that release.

## Bundled catalog images

For a ttrek.ai source download, point the launcher's `root` at the unpacked app. The host checks `ttrek-images.json` against the keys and widths in `app.json` at startup. Handlers and layout providers can use `cdn get_image_url key width`. The router serves the corresponding `ttrek-export/images/<digest>/<width>.webp` file from the app's origin.

## Mounted services

On HTTP routes with accounts enabled, the host passes the account mount and request to `ttrek-web-adapters`. Render custom forms with a token from `csrf issue`. In each POST handler, call `csrf verify [dict getdef $request input body csrf {}]` before changing state. The standalone host also verifies form POSTs before dispatch.

An application can opt into `accounts_enabled` and `payments_enabled`, register widget providers, supply OpenAPI operations and declare required permissions per action. The host binds each provider's manifest-declared handler command for the current user. The `capabilities` dictionary selects additional operations per route. A `record` declaration names the table, owner, key, encrypted field and purpose. An optional sharing table authorizes other readers. A `billing` declaration relates an app record and buyer to their provider checkout. Routes request only the operations they use.

The `refresh` and `job` declarations select separate safe invocations for provider reconciliation. The periodic job selects records, then the host binds each invocation to its buyer and checkout. A provider request runs outside app transactions. The application applies verified outcomes in a short `atomic` call.

See the `example-shop` launcher for the complete storefront configuration. Run `make test TCLSH=/path/to/tclsh9.1` with the dependencies on Tcl’s package path.

A launcher may declare extra `config_sections` to retain named INI sections in the site configuration. A trusted `prepare_site` command receives the site dictionary and initialization flag after widget registration and before app routes capture the site. It returns the site with additional mounts. The matching `release_site` command accepts the site during cleanup. A launcher may supply a stable `account_keys` dictionary when account keys are provided by its deployment.

For member-scoped safe-interpreter services, place `prefix` and a trusted `service` command under `site member_mounts <package>@<instance>`. The host binds the package manifest's safe command to the current owner. An optional `write_service` supplies its writable operations on an authenticated same-origin POST. For private patch tasks, set `site patch_tasks <alias>` to a dictionary with a trusted Lambda `target`, registered `task`, permitted `modes` and optional AWS client `options`. Declare `patch:<alias>` in the capabilities of a signed-in POST action to enable `patch invoke <alias> ?Event|RequestResponse? ?typedArguments?`. A trusted `bind_services` command may supply additional app-specific aliases. It receives the site, user, grants, action capabilities, route record ID and write flag.

A mounted package can supply `request_service` under its `member_mounts` entry. Bind the package service procedure and its prepared mount, for example `[list ::ttrek::web::wiki::member_wiki $wikiMount]`. The host appends the original HTTP request, context, and writable flag before exposing the package command. For installed safe route modules, call `::ttrek::web::adapters::route_packages commands $mountPrefixes` in the launcher’s bindings. This connects team and ticket commands to the current app policies and database transaction.

Set `mount_manifest app.json` on a standalone launcher to configure named mounts. The manifest's `mounts[].settings` provides public values. A section such as `[mount@lounge]` in `etc/config.ini` or the launcher's INI override sets individual values for the mount with `"id": "lounge"`. The host checks types and bounds against that package's declared inputs. Unnamed installations use package defaults. Native launchers can read the composition from `config mount_entries` and the merged settings from `config mount_settings $id`. Safe handlers can read the same public values in `$::app::mount_settings`.

To remember a visitor’s choices, declare one `ttrek-web-prefs` mount and define the allowed keys and values in the app’s `etc/prefs.json`. The host binds `prefs` for HTTP handlers on that site. A form can POST `key`, `value`, and an optional local `return_to` to the mount prefix (for example `/prefs`). This endpoint accepts signed-out visitors and checks the configured origin. App route POSTs retain their account and CSRF checks. Use `prefs get theme` on the next request to render the selected theme. The installed package manual `docs/ttrek-web-prefs.md` describes the file format and safe commands.

For request monitoring and rate limiting, supply a trusted `[valkey]` INI section with `host` and `port`, or a Unix socket `path`. TLS accepts `ssl=true` and `ssl_ca_file`. Set ACL credentials in the private configuration override. Each worker shares one lazy connection across both mounts.
