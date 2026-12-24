# dev.aither.metrics

Official metrics extension for the [Aither](https://github.com/watashi-00/Aither)
Runtime. It consumes the Runtime observability event stream, aggregates it
into bounded counters, and renders Prometheus text exposition.

The Runtime core does not serve metrics, and this extension does not open a
socket either. The host application serves the body returned by the `render`
operation at the configured endpoint, using whatever HTTP stack it already
has. The configured host, port, and path are revealed through the `config`
operation so the host can bind and route exactly what was configured.

## Loading

Load the extension before `runtime:start()` so it can register its event
callback with `runtime:use_event`. Registration freezes at start.

```lua
local runtime = Aither.new(config)
runtime:load_extension("extensions/metrics/manifest.lua", {
    labels = { service = "api" }
})
runtime:start()

-- In the host HTTP handler for GET /metrics:
local rendered = runtime:invoke_extension("dev.aither.metrics", "render", {})
-- respond with rendered.body and rendered.content_type
```

If the extension is loaded after start, registration fails without failing
the load: `config.registered` is `false`, `config.registration_error` says
why, and the host can feed events manually with the `record` operation, for
example by draining `runtime:poll_events()`.

## Operations

All operations receive one arguments table and return one table, the same
contract from Lua, C, and the SDKs.

| Operation | Returns |
| --- | --- |
| `render` | `{ body, content_type, endpoint, path, enabled, registered }`. `body` is Prometheus text exposition (version 0.0.4). Optional argument `now` (epoch seconds) pins the aggregation window for tests. |
| `snapshot` | Structured aggregates: `events`, `tokens`, `cost`, and `duration` arrays of label tuples with `value` (or `sum_ms`/`count`/`mean_ms`), plus `recorded_events`, `overflow_events`, and `series_count`. |
| `config` | The effective configuration: `enabled`, `registered`, `registration_error`, `host`, `port`, `path`, `endpoint`, `window_seconds`, `collectors`, `labels`, `max_series`, `max_label_value_bytes`, and counters. |
| `record` | Feeds one observability event manually, as `{ event = {...} }`. The event carries the fields declared in `functions.lua`; project a drained `runtime:poll_events()` event onto those fields before recording it, because the declaration boundary rejects undeclared fields. Returns `{ recorded = true }`, or `{ recorded = false, reason = "disabled" }`. |

## Function declaration

The manifest names a typed declaration of these operations with
`functions = "functions"`. `functions.lua` returns a table mapping each
operation name to `{ description, params, returns }`, where `params` maps
field names to typespecs and `returns` is a typespec. A typespec is
`"string"`, `"integer"`, `"float"`, `"number"`, or `"boolean"`, or a
table: `{ type = "table", fields = { ... }, optional = true }` for a
table with named fields, `{ type = "array", items = typespec }`, or
`{ type = "map", values = typespec }`. Integer and float are explicit
because number is ambiguous in typed languages; `number` remains for
values that genuinely accept both. Numeric types may declare `min` and
`max` bounds, as `port` does. Scalar typespecs take the same `optional`
flag in table form, for example `{ type = "float", optional = true }`. A
table typespec without `fields` is open: the `snapshot` series arrays use
that form because their entries carry dynamic label names next to the
value fields. The full type table, with the Java, JavaScript and
TypeScript conversion of each declared type, is in the Aither extension
guide: https://github.com/watashi-00/Aither/blob/main/docs/extensions.md

Compatibility rule: adding a function does not raise the manifest
`compatibility` level; changing the signature of an existing function
does.

The implementation is split the same way other extensions can split:
`init.lua` holds aggregation, snapshot, and rendering, and configuration
resolution is the internal module `aither_metrics/config.lua`, loaded
with `require("aither_metrics.config")` through the extension
`package.path` the loader sets up. The internal package is namespaced so
a plain module name like `config` cannot collide with another
extension's internals in the shared Lua state.

## Metrics

| Metric | Type | Labels |
| --- | --- | --- |
| `aither_events_total` | counter | `type`, `operation`, `outcome`, `provider`, `model` |
| `aither_tokens_total` | counter | `type`, `operation`, `provider`, `model`, `kind` (`prompt`, `completion`, `total`) |
| `aither_cost_total` | counter | `type`, `operation`, `provider`, `model`, `currency` |
| `aither_duration_milliseconds` | summary (`_sum`, `_count`) | `type`, `operation`, `outcome`, `provider`, `model` |
| `aither_metrics_series` | gauge | series retained across all families |
| `aither_metrics_overflow_events_total` | counter | events folded into overflow series |

Token and cost series only appear when the provider reported usage and the
host price table priced the call; absent data stays absent, never zero
filled. Extra configured labels are added to every series.

## Configuration

Resolution order, later sources winning: built-in defaults,
`AITHER_METRICS*` environment variables, then the config table passed to
`load_extension`. Unknown config keys and invalid values fail the load with
a named error. No SDK needs to know these names; they are read by the
extension itself.

| Config key | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `enabled` | `AITHER_METRICS`, `AITHER_METRICS_ENABLED` | `true` | Master switch. Disabled extensions do not register and record nothing, but `render` still returns valid exposition text. |
| `endpoint` | `AITHER_METRICS`, `AITHER_METRICS_ENDPOINT` | derived | An absolute path (`/metrics`) or an `http(s)://host[:port][/path]` URL setting scheme, host, port, and path at once. The scheme is preserved in the reported endpoint; IPv6 hosts use the bracketed form (`http://[::1]:9464/metrics`). |
| `path` | `AITHER_METRICS_PATH` | `/metrics` | Path the host should serve `render` on. |
| `host` | `AITHER_METRICS_HOST` | `127.0.0.1` | Host the endpoint describes: a host name, an IPv4 address, or an IPv6 address with or without brackets. |
| `port` | `AITHER_METRICS_PORT` | `9464` | Port the endpoint describes. |
| `window_seconds` | `AITHER_METRICS_WINDOW_SECONDS` | `0` | Aggregation window (`aggregation_window_seconds` is accepted as an alias). `0` is cumulative since load; a positive value keeps the buckets overlapping the trailing window, so an event can stay visible for up to two windows and counters can decrease between scrapes. Prefer `0` with Prometheus `rate()`. |
| `collectors` | `AITHER_METRICS_COLLECTORS` | all on | Which families aggregate: `events`, `usage`, `cost`, `duration`. Config accepts a toggle map (`{ cost = false }`) or a selection list (`{ "events" }`); the environment takes a comma separated list. |
| `labels` | `AITHER_METRICS_LABELS` | none | Extra labels added to every series, at most 16. Names must match `[a-zA-Z_][a-zA-Z0-9_]*` and must not reuse an event dimension name or a snapshot value field name (`value`, `count`, `sum_ms`, `mean_ms`). Environment form is `name=value,name=value`. |
| `max_series` | `AITHER_METRICS_MAX_SERIES` | `512` | Distinct label tuples retained per family before folding into the `__overflow__` series. |
| `max_label_value_bytes` | none | `128` | Label values are truncated to this many bytes; the overflow-marker escape below may add one byte. |

`AITHER_METRICS` accepts `on`/`off` (also `true`/`false`, `1`/`0`,
`yes`/`no`, `disabled`), an absolute path, or a full URL. A path or URL
also enables the extension.

## Cardinality bounds

Label values come from event fields, so they are treated as untrusted for
cardinality: values are truncated, control characters are blanked, and each
family retains at most `max_series` tuples across all retained
aggregation buckets. Extra tuples fold into a single series whose
dimension labels are `__overflow__`, counted once per folded event by
`aither_metrics_overflow_events_total`, so overflow is visible instead
of silent. The exact `__overflow__` marker belongs to that series alone:
a legitimate event dimension value of `__overflow__` (or the marker
followed only by underscores) renders escaped with one extra underscore,
for example `__overflow___`, so it never merges with the overflow series
or hides a fold from the overflow counter. Label values are also escaped
per the Prometheus exposition format (backslash, quote, newline).

## Installing

Officially, by short name through the GitHub Release tagged
`metrics-v0.2.2`. Download the archive and its checksum, verify the
SHA-256, and only then extract and load it. `manifest.lua` sits at the
archive root and is the single source of truth for the extension name and
version; there is no committed distribution index.

```sh
gh release download metrics-v0.2.2 \
    --repo watashi-00/aither-extensions \
    --pattern 'metrics-0.2.2.tar.gz*'
sha256sum -c metrics-0.2.2.tar.gz.sha256
mkdir -p extensions/metrics
tar -xzf metrics-0.2.2.tar.gz -C extensions/metrics
```

For unreleased development code, pin the repository by full commit SHA
instead of a branch name, then load `metrics/manifest.lua` from that tree:

```sh
git clone https://github.com/watashi-00/aither-extensions.git
git -C aither-extensions checkout <full-commit-sha>
```

The official rock is published on
[luarocks.org](https://luarocks.org/modules/watashi-00/aither-metrics) as
`aither-metrics`. This extension only works when loaded inside the Aither
Runtime; it is not a standalone Lua library and does not serve metrics by
itself.

Installing into the Lua 5.5 tree Aither scans requires LuaRocks 3.13 or
newer, the first release with Lua 5.5 support. Older distribution
packages may not be able to build a Lua 5.5 tree.

```sh
luarocks --lua-version 5.5 --tree .luarocks install aither-metrics 0.2.2-1
```

Then pass `.luarocks` as a LuaRocks source to the Runtime and enable
`dev.aither.metrics`. Java users generate the typed interface during the
build with the Aither Maven plugin; JavaScript users load the extension and
call `runtime.extensionInterface` or generate types from
`readExtensionDeclaration`.

Copying this directory next to the host application and loading its
`manifest.lua` also works. Extensions are trusted code running in the
Runtime Lua state; only load extensions you trust.

## Tests

```sh
lua metrics/tests/test_metrics.lua
```

## Versions

Extension `0.2.2`, built and tested against Aither `0.7.0`, extension
compatibility level `1`. Apache-2.0, same as Aither.
