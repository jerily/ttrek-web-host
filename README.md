# ttrek-web-host

A private Tcl 9.1 host for standalone web apps. Standalone applications and `ttrek.ai` use the same [shared mount contract](#shared-mount-contract) to install native packages. A **launcher** is trusted Tcl code that configures the host and starts the application. It owns the server, database connection, provider objects and keys. Application procedures execute in fresh safe Tcl interpreters with commands supplied by `ttrek-web-adapters`.

## Start an application from app.json

Install `ttrek-web-host` 0.3.14, `ttrek-web-forum` and the session driver
`tsession-sqlite` in the same environment. Forum brings in the User package.
Save this as `app.json` in the application directory.

```json
{
  "format": "ttrek-web-app/1",
  "mounts": [{"package": "ttrek-web-forum"}],
  "routes": []
}
```

Save this launcher as `start.tcl` next to `app.json`. It tells the host which packages the application may load.

```tcl
package require ttrek-web-host 0.3.14
::ttrek::web::host::serve_app [dict create root [pwd] \
    allowed_packages {ttrek-web-forum ttrek-web-user}]
```

From that directory, run `tclsh9.1 start.tcl` and open `http://localhost:8080/forum`. The host reads `mount.requires` from
Forum's installed manifest, opens User at `/user`, and passes that account
service to Forum before installing its routes. Add an explicit
`{"package":"ttrek-web-user","prefix":"/account"}` anywhere in the mounts
list to change the login URL to `/account/login`. Installation dependencies
in `ttrek.json` also include libraries that have no routes.

The launcher can restrict every mount, including dependencies, with
`allowed_packages`. Set `auto_companions false` to require explicit mounts.
Missing packages, cycles, ambiguous providers and duplicate prefixes fail
at startup. Operational mounts always belong to the launcher. Each package
must already be installed. By default, Files needs a trusted store and
Payments needs Stripe configuration.

Packages can also declare `mount.requiresInputs` for direct companions. Core
checks each `anyTrue` group against the companion’s declared boolean settings
and policy before the standalone host opens the database. For account policy
inputs, configure the corresponding keys under `[account]`. The standalone
registration default applies only after these requirements have been checked.

The standalone defaults are loopback, port 8080 and a SQLite database under
`data/<package>/`. Set `origin`, `listen_host`, `port`, `data_directory` and
`database` in the trusted dictionary to override them. Use a stable `package`
when moving a site. Keep state outside public assets. Provide a `bootstrap`
script that defines any custom callbacks for worker interpreters.

Declare GET and POST routes in `routes`, with one `::app::` procedure per
handler. The host reads `library/**/*.tcl`, `templates/` and `sql/*.json`.
It supports route access checks and optional `api/*.json` input validators.
Custom router middleware and task transports require an embedding host.

### Local services for experiments

On Linux, set `local_services true` in the trusted launcher's dictionary
to try an application with loopback HTTP and SQLite. Use this mode only
for learning and experimentation. Each Files mount gets a local store
scoped to its mount ID under `data_directory`. The host also loads handler
routes from installed packages. Payments stays unavailable unless you
provide Stripe test keys.

This mode supports `memberWriteProtectedTables` on new application tables.
The host records the signed-in member on insert and limits updates and
deletes to that member's rows. Reads still need application access checks.
Use a fresh data directory if an existing table has no ownership column.

### Embedding

```tcl
set site [::ttrek::web::host::open_app $config]
try {
    set response [::ttrek::web::host::dispatch_request $site $request $context]
} finally {
    ::ttrek::web::host::close_site $site
}
```

Open once, dispatch as many requests as needed, then close. For a worker
opening an initialized database, use `open_app $config false`. Trusted
`providers database` receives the initialize flag and returns database
configuration. `providers mount_options` receives the site and provider
name and returns private options for a companion mount. A custom `executor`
must also supply `providers layout` for apps with layout contexts.

## Embed an application

An embedding host can verify its own manifest once and prepare services
for each request. Pass both command prefixes from trusted code.

```tcl
proc prepare {site router request context} {
    dict create routes [dict get $site manifest routes] handler ::serve_route
}
set site [::ttrek::web::host::open_app [dict create root $root providers {manifest ::verify}]]
try {
    set response [::ttrek::web::host::dispatch_request $site $request $context ::prepare]
} finally {
    ::ttrek::web::host::close_site $site
}
```

`verify` receives the root and returns the verified manifest. The host
selects its component version and creates a fresh router for each request.
`prepare` may install trusted middleware and native mounts on that router.
It returns a dictionary with the following optional entries.

- `response` ends processing immediately. All registered cleanup still runs.
- `mounted` maps provider names to mount results in installation order.
- `pages` lists command prefixes that receive the request and context.
  Each returns `context` for the next hook or `response` to stop, plus
  optional `finish` and `release` commands.
- `routes` contains records with `method` and `path`. Supply `handler`
  with it. The host installs strict routes and calls the handler with the
  route, request, context and path parameters. A `fallback` receives the
  request, context and parameters only when the router finds no match.
- `dispatch` can wrap router dispatch. It receives the router, request
  and prepared context.
- `finish` receives the response after the mount response hooks and page
  finish hooks. A mount response hook takes the request and response.
  Each hook returns the updated response.
- `release` runs without arguments, followed by page releases in reverse
  order, then mount releases in reverse order. The host always destroys
  the router. If preparation fails before returning a plan, the provider
  must release any resources it acquired.

Keep policy, private bindings and authorization in the trusted providers.
Never use command prefixes from application documents.

## A public application using the lower-level launcher

Place this procedure in `library/cards.tcl`.

```tcl
proc ::app::home {request params user} {
    return [respond 200 "Welcome"]
}
```

Declare `tpersist-sqlite` in the application's `ttrek.json` for this example. The trusted launcher declares the modules and routes. This example can run without accounts, payment keys, or a schema.

```tcl
package require ttrek-web-host 0.3.6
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

## PDF handlers

With `ttrek-web-adapters` 0.3.3, a request handler can convert text, Markdown and PDF bytes with `pdf`. For example, `set bytes [pdf from_text $text]` creates a PDF and `pdf to_text -data $bytes` extracts its text. The launcher must run under a Tcl 9.1 executable with the [PDF worker prerequisites](https://github.com/jerily/tpdf#safe-interpreter-api).

With `ttrek-web-files` 0.3.1, a protected POST can call `pdf to_text -data [files get_pdf_bytes default $fileId]` for the member's selected private PDF. Replace `default` with the Files mount ID when named. Include `file_id` and `csrf` in the same-origin form. No route capability is needed.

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

Register shared masters in the app manifest, for example `"layoutContexts": {"layout-studio.jinja": "::app::studio_layout"}`. A generated page inherits the provider with `extends`. Native mounts inherit the site layout. Set `master_template` in the mount settings to select a project file under `templates/` or set it to an empty string for the built-in layout. The selected file determines both the template dependencies and the layout provider. Both handlers and providers can call `asset add studio /style.css`. The master can iterate over `layout.css` and `layout.js`. [Layout provider and asset reference](https://github.com/jerily/ttrek.ai/blob/main/docs/render.md#shared-layout-context)

Declare a tpersist JSON file under `schema` to enable app queries. The persistence broker checks table and column references against that schema. SELECT operations return up to 100 rows per page. The broker checks every CTE and UNION branch against the visible schema, including the recursive term of a WITH RECURSIVE query. Its default page limit applies to the outer query. Apply the authenticated owner's predicates in the handler for private data. Only an authenticated same-origin POST receives request write access. By default a writable invocation runs in one transaction. List actions that perform provider I/O under `scoped_transactions` to commit short local operations independently. In scoped mode the broker permits writes only inside `atomic`. The safe command `atomic [list ::app::procedure arg ...]` executes the child procedure inside a host-owned transaction. Errors roll back before returning to the caller. A configured `mode_guard` also locks the guard row before the child reads (SQLite takes a database write lock).

For a generated app with several schema files, set the launcher's `schemas` to an ordered list of paths relative to its root. A launcher importing the generated layout can use the following. Filenames order the definitions so a parent table precedes children in other files. The single-file `schema` option also accepts paths containing spaces.

```tcl
set schemaFiles [lsort [glob -nocomplain -tails -directory [file join $root sql] *.json]]
dict set app schemas [lmap name $schemaFiles {file join sql $name}]
```

### Offline reference data and presets

Point the launcher's `root` at the unpacked revision, including `app.json`, `sql/` and `data/`. Set its writable `data_directory` outside the bundled `data/` directory. When `open_site` opens the app, it validates the declared JSONL archives and stages them privately. Reference data and preset previews are available before the app creates any records. Use `pack list alias table ?offset? ?limit?` and `pack lookup alias table column key` to read reference rows. Use `pack presets ?purpose?` and `pack preview preset sourceTable ?offset? ?limit?` to show the setup choices. The files travel with the revision and the launcher can use them offline.

For setup, enable accounts, bind the POST form's OpenAPI operation, and authorize its declared `access.permission` in the launcher. Submit the session's CSRF token under `csrf`. On an authenticated same-origin POST in request transaction mode, call `pack apply preset` for application scope or `pack apply preset organization` for organization scope. The launcher checks the declared route permission and current organization membership. The apply transaction inserts the selected records and writes the result in its private `ttrek_preset_receipts` table. Retrying returns the recorded receipt. [Data declaration and handler examples](https://github.com/jerily/ttrek.ai/blob/main/docs/data-packs.md)

Each preset supports up to 16,384 rows across all tables and up to 1 MiB of JSONL. Preset application supports SQLite and PostgreSQL. With tpersist 0.1.19 or later, the launcher groups up to 64 rows per insert within the five-second apply deadline. For referenced tables, map a unique source key to a text or varchar column to allow batched ID matching. Older tpersist versions and parent keys without a stable text mapping use individual inserts. MySQL sites can list presets, preview their rows and read reference data offline. On MySQL, `pack apply` returns an error before executing any database commands.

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

### Shared mount contract

```text
Standalone application          ttrek.ai
          │                         │
          └────────────┬────────────┘
                       │
                ttrek-web-host
                       │
              Shared mount contract
                       │
          ┌────────────┼────────────┐
          │            │            │
        Forum         Wiki         Blog
```

Both entry points call [`::ttrek::web::host::mount_package $package $router $context`](library/mounts.tcl). The host reads `mount.native` and `mount.command` from the installed package’s `app.json`. For a native mount, it invokes that command with exactly two arguments, `$router` and `$context`. For example, Forum implements `::ttrek::web::forum::mount {router context}` for both environments.

The package installs its routes on the router. The host builds the `context` dictionary from validated public settings and trusted bindings. Only the host and installed packages supply executable callbacks. The nested keys below use Tcl’s `dict get` syntax.

| Context key | Purpose |
| --- | --- |
| `provider` | The package name or a named instance such as `ttrek-web-wiki@guide`. |
| `prefix` | The URL prefix for this mount, such as `/discuss`. |
| `dependencies` | Services keyed by the companion packages listed in `mount.requires`. Forum, Wiki and Blog all require `ttrek-web-user`. |
| `app manifest mountSettings` | Validated public settings keyed by provider, when supplied by the app. |
| `app manifest inputRequirements` | Groups of input names required by companions, keyed by provider. Each group represents one validated `anyTrue` condition. |
| `options -config` | For packages that accept it, the host merges public settings, prepared templates and trusted configuration in that order. |
| `options -secret_config` | Private dictionary for this provider. The package uses it during setup to initialize clients, keys and other private state. |
| `options -store` | A package store with its database connection. A mount can also obtain a store from a companion service or a platform callback. |
| `app manifest contentLayouts`, `layouts` | Prepared templates keyed by provider and the optional layout registry. The host binds the callback for the selected master. |
| `options -authorize`, `options -read-authorize` | Permission checks for i18n edits or file reads. The host can supply these callbacks or the mount can derive them from trusted services. |
| `platform` | Trusted commands supplied by the `ttrek.ai` Lambda host, such as `contentStore`, `fileStore` and `filePolicy`. |

The package returns a Tcl dictionary. Only `service` is required.

| Result key | How the host uses it |
| --- | --- |
| `service` | Passes the mounted service to dependent packages through `dependencies`. |
| `connection`, `templates` | Supplies the database connection and prepared templates to the widget registry alongside the service. |
| `member` | Binds request-scoped operations for signed-in handlers, typically through `prefix` and `request_service`. |
| `release` | Runs the cleanup command when the host releases the mount. |

Packages declare widgets in their installed `app.json`. The host or standalone launcher registers the provider with the widget registry. There is no separate `widgets` result key.

During cleanup, `release_mounts` runs the recorded `release` commands in reverse installation order. If a command fails, cleanup continues and the host reports the first error.

**Layout selection.** Forum, Wiki and Blog inherit the application layout when `master_template` is omitted. In a generated app the default is `templates/layout-base.jinja` when present. Set `master_template` to a filename relative to `templates/` to select another master, or to an empty string to use the package layout. The selected filename also determines the `layoutContexts` provider.

#### Private mount inputs

The host validates `-secret_config` for all 13 native mounts. Omitting it is equivalent to passing an empty dictionary. The installed package declares each accepted name and its `required` flag under `mount.secretInputs` in its `app.json`. The host rejects undeclared keys, blank required values and private fields in `-config` or its `properties`. The package checks requirements that depend on the selected features.

A trusted launcher supplies both dictionaries for the exact provider. For example, after mounting User, a standalone launcher can mount Payments with credentials from its private configuration.

```tcl
set billing [::ttrek::web::host::site_mount site ttrek-web-payments /billing [dict create \
    -config [dict create stripe_publishable_key $publishableKey] \
    -secret_config [dict create stripe_secret_key $secretKey stripe_webhook_secret $webhookSecret]]]
```

| Mount | Private inputs |
| --- | --- |
| User | With `-connection`, supply `aead_keyset`, `mac_keyset` and `email_hash_salt`. With a prepared `-store`, omit those three. A connected Google client needs `google_client_secret`. |
| Payments | Supply `stripe_secret_key` for every service and `stripe_webhook_secret` for HTTP routes. Optional `aead_keyset` and `mac_keyset` replace borrowed store handles. |
| Other 11 | No private mount inputs. AI resolves its API key when the host handles an authorized request. |

Keep credentials out of application JSON, `[mount@id]` overrides and template properties. Standalone launchers resolve private configuration before mounting. `ttrek.ai` supplies the provider’s private binding and provisions account keys per project. A named instance never inherits another instance’s credentials.

Use the private values to create service objects or key handles. Keep raw values and the original options out of mount results, route arguments, widgets, layout and template data, safe interpreters, logs and errors. Return a `release` command for owned resources. Dependent mounts receive the prepared service.

#### Package coverage

The diagram shows three of the 13 native mounts. The table groups all 24 `ttrek-web-*` packages by role. Package names omit the `ttrek-web-` prefix.

| Role | Packages | Contract |
| --- | --- | --- |
| Native mounts (13) | `address-book`, `admin-console`, `ai`, `blog`, `chat`, `files`, `forum`, `i18n`, `mail-sender`, `payments`, `prefs`, `user`, `wiki` | `mount {router context}` returns a dictionary containing `service`. |
| Handler routes (3) | `shop`, `team`, `ticket-tracker` | The app dispatcher runs the declared routes. |
| Host middleware (2) | `ratelimit`, `reqmon` | The trusted host supplies middleware settings. |
| Background service (1) | `patch` | The host runs registered background tasks. |
| Infrastructure (5) | `adapters`, `components`, `core`, `host`, `widgets` | These packages support the host and mounts without requiring a native mount. |

#### Private examples

All six private examples use `ttrek-web-host` and call `site_mount` in their standalone launchers.

| Example | Where to find `site_mount` |
| --- | --- |
| `example-accounting-ledger` | `standalone.tcl` |
| `example-chat` | `standalone.tcl` |
| `example-marketplace` | `marketplace.tcl` |
| `example-portfolio` | `portfolio.tcl` |
| `example-saas` | `standalone.tcl` |
| `example-shop` | `standalone/media.tcl` |

### Installing native mounts

In a standalone launcher, call `site_mount` from `prepare_site` after mounting the required companions. It builds the context, records the full result on the site and returns the `service` value. This example assumes the account service is already mounted.

```tcl
set forum [::ttrek::web::host::site_mount site ttrek-web-forum /discuss \
    [dict create -config [dict create title Discussions master_template layout-studio.jinja]]]
```

In `ttrek.ai`, declare the package, prefix and public settings in the app’s `mounts` array. The Lambda host resolves companions in dependency order and builds the context for each native mount. See the [generated app mounting guide](https://github.com/jerily/ttrek.ai/blob/main/docs/MOUNTING.md) for a complete manifest.

Set `mount_manifest app.json` on a standalone launcher to configure named mounts. The manifest's `mounts[].settings` provides public values. A section such as `[mount@lounge]` in `etc/config.ini` or the launcher's INI override sets individual values for the mount with `"id": "lounge"`. The host checks types and bounds against that package's declared inputs. Unnamed installations use package defaults. Native launchers can read the composition from `config mount_entries` and the merged settings from `config mount_settings $id`. Safe handlers can read the same public values in `$::app::mount_settings`.

To remember a visitor’s choices, declare one `ttrek-web-prefs` mount and define the allowed keys and values in the app’s `etc/prefs.json`. The host binds `prefs` for HTTP handlers on that site. A form can POST `key`, `value`, and an optional local `return_to` to the mount prefix (for example `/prefs`). This endpoint accepts signed-out visitors and checks the configured origin. App route POSTs retain their account and CSRF checks. Use `prefs get theme` on the next request to render the selected theme. The installed package manual `docs/ttrek-web-prefs.md` describes the file format and safe commands.

## Cache and host middleware

Configure a trusted `[valkey]` INI override with `host` and `port`, or a Unix socket `path`. TLS accepts `ssl=true` and `ssl_ca_file`. Keep credentials in the private override. Assign a unique positive integer `app_id` per application sharing this backend. Without an ID, standalone installations use their launcher package name in a separate namespace.

The host binds `cache` for safe request handlers. Each worker shares one lazy connection. Application keys, monitoring and rate limits have separate prefixes. A handler can call `cache hget settings color` without receiving a connection or providing a prefix.

Only the trusted launcher can enable the two middleware packages. Install version 0.4.0 of each selected package and set `operational_mounts` on the launcher dictionary before opening the site. The host rejects both packages in a downloaded app's `app.json`.

```tcl
dict set app operational_mounts {
    {package ttrek-web-reqmon}
    {package ttrek-web-ratelimit settings {ip_limit 100 window_seconds 60}}
}
```

The host registers monitoring first, including rate-limit rejections. Mount setup, request processing and dashboard methods run in safe interpreters. Monitoring records compact events by default. See the package manuals for optional detail capture and per-route policies.

## Application browser files

Register files in the application manifest, including every dependency referenced by relative CSS or JavaScript imports.

```json
{"cdn":{"files":["public/style.css","public/app.js","public/logo.svg"]}}
```

The standalone router validates the list on open and serves those exact files under their local paths, including `/style.css`. Omit duplicate launcher routes for these files. Handlers and layout providers can call `cdn get_file_url public/logo.svg` even without a photo catalog. A local `asset add theme /style.css` resolves through the same mapping. Use `{{ ttrek_cdn['public/logo.svg'] or '/logo.svg' }}` directly in a template.

For integration tests, the trusted launcher can pass `cdn` in the configuration dictionary to `open_site`. It accepts `origin` from the distribution, a verified `appPrefix` such as `v1/live/<project>/<run>` and the installed package index as `packages`. Leave this configuration out of the app manifest. Without it, declared files and bundled catalog images stay on the standalone origin.
