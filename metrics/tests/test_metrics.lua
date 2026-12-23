-- Tests for dev.aither.metrics. Run from anywhere:
--   lua metrics/tests/test_metrics.lua
-- Exits non-zero on the first failed assertion.

local script = arg and arg[0] or "test_metrics.lua"
local directory = string.match(script, "^(.*)[/\\][^/\\]*$") or "."
-- Mirror the loader, which puts the extension directory on package.path
-- so init.lua can require its internal modules by relative name.
local extension_directory = directory .. "/.."
package.path = extension_directory .. "/?.lua;"
    .. extension_directory .. "/?/init.lua;" .. package.path
local extension = dofile(directory .. "/../init.lua")
local manifest = dofile(directory .. "/../manifest.lua")

local passed = 0
local function check(condition, message)
    if not condition then
        error("FAILED: " .. message, 2)
    end
    passed = passed + 1
end

local function contains(text, needle, message)
    check(string.find(text, needle, 1, true) ~= nil,
        message .. " (missing: " .. needle .. ")")
end

local function fake_runtime()
    local runtime = { callbacks = {} }
    function runtime:use_event(callback)
        self.callbacks[#self.callbacks + 1] = callback
        return self
    end
    function runtime:emit(event)
        for _, callback in ipairs(self.callbacks) do
            callback(event)
        end
    end
    return runtime
end

local function no_env()
    return nil
end

local function env_of(values)
    return function(name)
        return values[name]
    end
end

-- Manifest declares the three versions.
check(manifest.name == "dev.aither.metrics", "manifest name")
check(manifest.version == "0.2.2", "manifest version")
check(manifest.aither_version == "0.7.0", "manifest aither_version")
check(manifest.compatibility == 1, "manifest compatibility")
check(manifest.entrypoint == "init", "manifest entrypoint")

-- The typed declaration loads through the manifest functions module and
-- covers exactly the four operations.
check(manifest.functions == "functions", "manifest functions module")
local declaration = dofile(directory .. "/../" .. manifest.functions
    .. ".lua")
check(type(declaration) == "table", "declaration is a table")
local declared = {}
for name, entry in pairs(declaration) do
    declared[#declared + 1] = name
    check(type(entry.description) == "string" and entry.description ~= "",
        name .. " description")
    check(type(entry.params) == "table", name .. " params table")
    check(type(entry.returns) == "table"
        and entry.returns.type == "table", name .. " returns table")
end
table.sort(declared)
check(table.concat(declared, ",") == "config,record,render,snapshot",
    "declaration covers exactly the four operations")
-- Spot-check the signatures that carry optionality and open shapes.
check(declaration.render.params.now.type == "float"
    and declaration.render.params.now.optional == true,
    "render now optional")
check(declaration.snapshot.params.now.optional == true,
    "snapshot now optional")
check(next(declaration.config.params) == nil, "config takes no params")
local snapshot_fields = declaration.snapshot.returns.fields
check(snapshot_fields.events.type == "array"
    and snapshot_fields.events.items.type == "table"
    and snapshot_fields.events.items.fields == nil,
    "snapshot events are an array of open tables")
local config_fields = declaration.config.returns.fields
check(config_fields.registration_error.optional == true,
    "registration_error optional")
check(config_fields.collectors.type == "map"
    and config_fields.collectors.values == "boolean", "collectors map")
check(config_fields.labels.type == "map"
    and config_fields.labels.values == "string", "labels map")
local event_fields = declaration.record.params.event.fields
check(declaration.record.params.event.type == "table", "record event table")
check(event_fields.type.optional == true
    and event_fields.duration_ms.optional == true, "event fields optional")
check(event_fields.usage.optional == true
    and event_fields.usage.fields.total_tokens.optional == true,
    "usage optional")
check(event_fields.cost.optional == true
    and event_fields.cost.fields.currency.optional == true, "cost optional")
check(declaration.record.returns.fields.recorded == "boolean"
    and declaration.record.returns.fields.reason.optional == true,
    "record returns")

-- The internal config module loads through the extension package.path,
-- by the same relative name init.lua requires.
local config_module = require("aither_metrics.config")
check(type(config_module.resolve) == "function",
    "internal config module loads")
check(config_module.resolve({}, no_env).port == 9464,
    "internal config module resolves defaults")
check(table.concat(config_module.collectors, ",")
    == "events,usage,cost,duration", "collector names from internal module")

-- Registration and aggregation through use_event.
local runtime = fake_runtime()
local metrics = extension.initialize(runtime, {
    labels = { service = "api", region = "local" }
}, no_env)
check(#runtime.callbacks == 1, "use_event registered once")
local operations = {}
for name in pairs(metrics) do
    operations[#operations + 1] = name
end
table.sort(operations)
check(table.concat(operations, ",") == table.concat(declared, ","),
    "declaration matches the operations initialize exposes")
local config = metrics.config({})
check(config.enabled == true, "enabled by default")
check(config.registered == true, "registered flag")
check(config.endpoint == "http://127.0.0.1:9464/metrics", "default endpoint")
check(config.path == "/metrics" and config.port == 9464
    and config.host == "127.0.0.1", "default host/port/path revealed")

runtime:emit({
    type = "provider", operation = "chat", outcome = "success",
    provider = "ollama", model = "llama3.2:latest", duration_ms = 120,
    timestamp = 1000,
    usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 },
    cost = { amount = 0.002, currency = "USD" }
})
runtime:emit({
    type = "provider", operation = "chat", outcome = "error",
    provider = "ollama", model = "llama3.2:latest", duration_ms = 30,
    timestamp = 1001
})
runtime:emit({
    type = "tool", operation = "tool_call", outcome = "success",
    duration_ms = 7, timestamp = 1002
})

local rendered = metrics.render({})
check(rendered.content_type
    == "text/plain; version=0.0.4; charset=utf-8", "content type")
contains(rendered.body, "# TYPE aither_events_total counter", "events type")
contains(rendered.body,
    'aither_events_total{type="provider",operation="chat",outcome="success"'
    .. ',provider="ollama",model="llama3.2:latest",region="local"'
    .. ',service="api"} 1', "event series with extra labels sorted")
contains(rendered.body, 'kind="prompt",region="local",service="api"} 10',
    "prompt tokens")
contains(rendered.body, 'kind="total",region="local",service="api"} 15',
    "total tokens")
contains(rendered.body, 'currency="USD",region="local",service="api"} 0.002',
    "cost series")
contains(rendered.body, "# TYPE aither_duration_milliseconds summary",
    "duration summary type")
contains(rendered.body, "aither_duration_milliseconds_sum{", "duration sum")
contains(rendered.body, "aither_metrics_overflow_events_total{", "overflow")
check(string.sub(rendered.body, -1) == "\n", "body ends with newline")

local snapshot = metrics.snapshot({})
check(snapshot.recorded_events == 3, "snapshot recorded count")
check(#snapshot.events == 3, "snapshot event series")
check(#snapshot.tokens == 3, "snapshot token kinds")
check(#snapshot.cost == 1 and snapshot.cost[1].value == 0.002,
    "snapshot cost value")
check(snapshot.duration[1].count >= 1 and snapshot.duration[1].mean_ms > 0,
    "snapshot duration mean")

-- Manual record takes the declared {event = ...} shape only.
local manual = extension.initialize({}, {}, no_env)
check(manual.config({}).registered == false, "no use_event, not registered")
contains(manual.config({}).registration_error, "record",
    "registration error explains manual record")
check(manual.record({ event = { type = "retry", timestamp = 5 } }).recorded,
    "record wrapped event")
check(not pcall(manual.record, { type = "retry", timestamp = 6 }),
    "record bare event rejected")
check(not pcall(manual.record, {}), "record without event rejected")
check(not pcall(manual.record, { event = "retry" }),
    "record non-table event rejected")
check(manual.snapshot({}).recorded_events == 1,
    "rejected records are not counted")
contains(manual.render({}).body, 'type="retry"', "manual events rendered")

-- Registration failure (loaded after start) does not fail initialize.
local frozen = {
    use_event = function()
        error("registry_frozen: event callbacks are frozen")
    end
}
local late = extension.initialize(frozen, {}, no_env)
check(late.config({}).registered == false, "frozen registry not registered")
contains(late.config({}).registration_error, "registry_frozen",
    "frozen error surfaced in config")
check(late.record({ event = { type = "provider", timestamp = 1 } }).recorded,
    "late load still records manually")

-- Disabled: no registration, record is a no-op, render stays valid.
local disabled_runtime = fake_runtime()
local disabled = extension.initialize(disabled_runtime,
    { enabled = false }, no_env)
check(#disabled_runtime.callbacks == 0, "disabled does not register")
local refused = disabled.record(
    { event = { type = "provider", timestamp = 1 } })
check(refused.recorded == false and refused.reason == "disabled",
    "disabled record refused")
contains(disabled.render({}).body, "aither_metrics_series",
    "disabled render is still exposition text")

-- Environment: master switch, URL, path, and specific variables.
local off = extension.initialize(fake_runtime(), {},
    env_of({ AITHER_METRICS = "off" }))
check(off.config({}).enabled == false, "AITHER_METRICS=off")
local url = extension.initialize(fake_runtime(), {}, env_of({
    AITHER_METRICS = "http://0.0.0.0:9999/custom",
    AITHER_METRICS_WINDOW_SECONDS = "60",
    AITHER_METRICS_COLLECTORS = "events,duration",
    AITHER_METRICS_LABELS = "service=worker,team=core",
    AITHER_METRICS_MAX_SERIES = "64"
}))
local url_config = url.config({})
check(url_config.endpoint == "http://0.0.0.0:9999/custom", "env URL endpoint")
check(url_config.window_seconds == 60, "env window")
check(url_config.collectors.events == true
    and url_config.collectors.usage == false
    and url_config.collectors.duration == true, "env collectors list")
check(url_config.labels.service == "worker", "env labels")
check(url_config.max_series == 64, "env max_series")
local path_only = extension.initialize(fake_runtime(), {},
    env_of({ AITHER_METRICS = "/prom" }))
check(path_only.config({}).path == "/prom"
    and path_only.config({}).enabled == true, "env path form")
-- Config wins over environment.
local overridden = extension.initialize(fake_runtime(),
    { port = 1234, path = "/m" },
    env_of({ AITHER_METRICS = "http://0.0.0.0:9999/custom" }))
check(overridden.config({}).endpoint == "http://0.0.0.0:1234/m",
    "config overrides env")

-- Collector toggles: map form disables one, array form selects.
local toggled = extension.initialize(fake_runtime(),
    { collectors = { cost = false } }, no_env)
check(toggled.config({}).collectors.cost == false
    and toggled.config({}).collectors.events == true, "map toggle")
local selected = extension.initialize(fake_runtime(),
    { collectors = { "events" } }, no_env)
check(selected.config({}).collectors.usage == false, "array selection")
selected.record({ event = {
    type = "provider", timestamp = 1,
    usage = { prompt_tokens = 3 }, duration_ms = 1
} })
check(string.find(selected.render({}).body, "aither_tokens_total", 1, true)
    == nil, "unselected collector not rendered")

-- Label escaping and value bounding.
local escaping = extension.initialize(fake_runtime(), {
    max_label_value_bytes = 16
}, no_env)
escaping.record({ event = {
    type = "provider", operation = "chat", outcome = "success",
    provider = 'a"b\\c\nd', model = string.rep("x", 64), timestamp = 1
} })
local escaped_body = escaping.render({}).body
contains(escaped_body, 'provider="a\\"b\\\\c\\nd"', "label value escaped")
check(string.find(escaped_body, string.rep("x", 17), 1, true) == nil,
    "label value bounded to max bytes")

-- Cardinality bound folds extra series into the overflow series.
local bounded = extension.initialize(fake_runtime(),
    { max_series = 2, collectors = { "events" } }, no_env)
for index = 1, 5 do
    bounded.record({ event = {
        type = "provider", operation = "chat", outcome = "success",
        provider = "p" .. index, model = "m", timestamp = index
    } })
end
local bounded_snapshot = bounded.snapshot({})
check(#bounded_snapshot.events == 3, "two series plus overflow")
check(bounded_snapshot.overflow_events == 3, "overflow counted")
contains(bounded.render({}).body, 'provider="__overflow__"',
    "overflow series rendered")

-- A legitimate event whose dimensions are all the overflow marker must
-- not collide with the overflow series, in either arrival order. The
-- marker value renders escaped with one extra underscore; the overflow
-- series keeps the exact marker.
local marker = "__overflow__"
local function marker_event(timestamp)
    return {
        type = marker, operation = marker, outcome = marker,
        provider = marker, model = marker, timestamp = timestamp
    }
end
local function series_by_type(snapshot)
    local by_type = {}
    for _, entry in ipairs(snapshot.events) do
        by_type[entry.type] = entry
    end
    return by_type
end
-- Marker event first: it takes the only slot, the next distinct tuple
-- folds into a separate overflow series.
local marker_first = extension.initialize(fake_runtime(),
    { max_series = 1, collectors = { "events" } }, no_env)
marker_first.record({ event = marker_event(1) })
marker_first.record({ event = {
    type = "provider", operation = "chat", outcome = "success",
    provider = "p1", model = "m", timestamp = 2
} })
local marker_first_snapshot = marker_first.snapshot({})
check(#marker_first_snapshot.events == 2,
    "marker event and overflow stay separate series")
check(marker_first_snapshot.overflow_events == 1,
    "only the folded event counts as overflow")
local marker_first_series = series_by_type(marker_first_snapshot)
check(marker_first_series[marker .. "_"] ~= nil
    and marker_first_series[marker .. "_"].value == 1
    and marker_first_series[marker .. "_"].provider == marker .. "_",
    "legitimate marker event renders escaped")
check(marker_first_series[marker] ~= nil
    and marker_first_series[marker].value == 1
    and marker_first_series[marker].provider == marker,
    "overflow series keeps the exact marker")
contains(marker_first.render({}).body,
    'type="' .. marker .. '_"', "escaped marker rendered")
-- Overflow series first: the family is already full, so the marker
-- event folds like any other new tuple, and that fold is counted. Before
-- the escape it merged into the overflow series silently, with
-- overflow_events unchanged.
local overflow_first = extension.initialize(fake_runtime(),
    { max_series = 1, collectors = { "events" } }, no_env)
for index = 1, 2 do
    overflow_first.record({ event = {
        type = "provider", operation = "chat", outcome = "success",
        provider = "p" .. index, model = "m", timestamp = index
    } })
end
overflow_first.record({ event = marker_event(3) })
local overflow_first_snapshot = overflow_first.snapshot({})
check(#overflow_first_snapshot.events == 2,
    "marker event folds into the existing overflow series")
check(overflow_first_snapshot.overflow_events == 2,
    "folded marker event counts as overflow")
local overflow_first_series = series_by_type(overflow_first_snapshot)
check(overflow_first_series[marker] ~= nil
    and overflow_first_series[marker].value == 2,
    "overflow series holds both folded events")
check(overflow_first_series[marker .. "_"] == nil,
    "no escaped series once the family is full")
-- Marker-shaped values stay distinct from each other: each extra
-- underscore in the input renders as one more in the output.
local marker_variants = extension.initialize(fake_runtime(),
    { collectors = { "events" } }, no_env)
marker_variants.record({ event = marker_event(1) })
local variant = marker_event(2)
variant.type = marker .. "_"
marker_variants.record({ event = variant })
local variant_snapshot = marker_variants.snapshot({})
check(#variant_snapshot.events == 2,
    "marker and marker-plus-underscore stay distinct")
local variant_series = series_by_type(variant_snapshot)
check(variant_series[marker .. "_"] ~= nil
    and variant_series[marker .. "__"] ~= nil,
    "each marker-shaped value escapes by one underscore")

-- Aggregation window prunes old buckets.
local windowed = extension.initialize(fake_runtime(),
    { window_seconds = 60, collectors = { "events" } }, no_env)
windowed.record({ event = { type = "provider", timestamp = 1000 } })
windowed.record({ event = { type = "provider", timestamp = 1000 + 3600 } })
local window_snapshot = windowed.snapshot({ now = 1000 + 3600 })
check(#window_snapshot.events == 1
    and window_snapshot.events[1].value == 1, "old bucket pruned")
local cumulative = extension.initialize(fake_runtime(),
    { collectors = { "events" } }, no_env)
cumulative.record({ event = { type = "provider", timestamp = 1000 } })
cumulative.record({ event = { type = "provider", timestamp = 1000 + 3600 } })
check(cumulative.snapshot({}).events[1].value == 2, "cumulative by default")

-- Endpoint scheme is preserved and IPv6 hosts are supported.
local secure = extension.initialize(fake_runtime(),
    { endpoint = "HTTPS://example.com:8443/metrics" }, no_env)
check(secure.config({}).endpoint == "https://example.com:8443/metrics",
    "https scheme preserved in config")
check(secure.render({}).endpoint == "https://example.com:8443/metrics",
    "https scheme preserved in render")
local secure_env = extension.initialize(fake_runtime(), { path = "/only" },
    env_of({ AITHER_METRICS = "https://example.com:8443/m" }))
check(secure_env.config({}).endpoint == "https://example.com:8443/only",
    "config path keeps env https scheme")
local v6 = extension.initialize(fake_runtime(), { host = "::1" }, no_env)
check(v6.config({}).host == "::1"
    and v6.config({}).endpoint == "http://[::1]:9464/metrics",
    "IPv6 host bracketed in endpoint")
local v6_url = extension.initialize(fake_runtime(),
    { endpoint = "http://[2001:db8::1]:9999/m" }, no_env)
check(v6_url.config({}).host == "2001:db8::1"
    and v6_url.config({}).endpoint == "http://[2001:db8::1]:9999/m",
    "IPv6 endpoint URL parsed")
check(not pcall(extension.initialize, fake_runtime(),
    { host = "example.com:9464" }, no_env),
    "host with port rejected")
check(not pcall(extension.initialize, fake_runtime(),
    { host = "1::2::3" }, no_env), "invalid IPv6 rejected")

-- Snapshot extra labels are bounded like rendered labels, and names
-- colliding with snapshot value fields are reserved.
local long_label = extension.initialize(fake_runtime(),
    { labels = { service = string.rep("y", 200) } }, no_env)
long_label.record({ event = { type = "provider", timestamp = 1 } })
check(#long_label.snapshot({}).events[1].service == 128,
    "snapshot extra label bounded to max bytes")
for _, reserved in ipairs({ "value", "count", "sum_ms", "mean_ms" }) do
    check(not pcall(extension.initialize, fake_runtime(),
        { labels = { [reserved] = "x" } }, no_env),
        "label " .. reserved .. " reserved")
end

-- Carriage returns are blanked; they have no exposition escape.
local carriage = extension.initialize(fake_runtime(), {}, no_env)
carriage.record({ event = {
    type = "provider", provider = "a\rb", timestamp = 1
} })
check(string.find(carriage.render({}).body, "\r", 1, true) == nil,
    "no raw carriage return in exposition")
contains(carriage.render({}).body, 'provider="a b"',
    "carriage return blanked in label value")

-- Cardinality bound holds across retained window buckets, and
-- overflow_events counts folded events once across families.
local bucketed = extension.initialize(fake_runtime(), {
    window_seconds = 60, max_series = 2, collectors = { "events" }
}, no_env)
for index = 1, 2 do
    bucketed.record({ event = {
        type = "provider", provider = "a" .. index, timestamp = 1000
    } })
    bucketed.record({ event = {
        type = "provider", provider = "b" .. index, timestamp = 1061
    } })
end
local bucketed_snapshot = bucketed.snapshot({ now = 1061 })
check(#bucketed_snapshot.events == 3,
    "merged series bounded across buckets")
check(bucketed_snapshot.overflow_events == 2,
    "one overflow count per folded event across buckets")
local multi_family = extension.initialize(fake_runtime(),
    { max_series = 1 }, no_env)
for index = 1, 2 do
    multi_family.record({ event = {
        type = "provider", provider = "p" .. index, timestamp = index,
        usage = { prompt_tokens = 1, completion_tokens = 1,
            total_tokens = 2 },
        cost = { amount = 1, currency = "USD" }, duration_ms = 1
    } })
end
check(multi_family.snapshot({}).overflow_events == 2,
    "overflow counted once per event across families")

-- Non-finite values never reach buckets, series, or the exposition.
local finite = extension.initialize(fake_runtime(),
    { window_seconds = 60 }, no_env)
check(finite.record({ event = {
    type = "provider", timestamp = 0 / 0
} }).recorded, "NaN timestamp falls back instead of crashing")
finite.record({ event = {
    type = "provider", timestamp = 1000,
    usage = { prompt_tokens = math.huge },
    cost = { amount = math.huge, currency = "USD" },
    duration_ms = math.huge
} })
local finite_body = finite.render({ now = math.huge }).body
check(string.find(finite_body, " inf", 1, true) == nil,
    "no infinite sample in exposition")
check(#finite.snapshot({ now = 1000 }).events >= 1,
    "render with infinite now does not wipe buckets")
check(not pcall(extension.initialize, fake_runtime(),
    { window_seconds = 0 / 0 }, no_env), "NaN window rejected")

-- Invalid configuration fails loudly at initialize.
local invalid = {
    { config = { port = 0 } },
    { config = { port = 70000 } },
    { config = { path = "metrics" } },
    { config = { path = "/metrics?x=1" } },
    { config = { host = "a/b" } },
    { config = { window_seconds = -1 } },
    { config = { collectors = { "nope" } } },
    { config = { labels = { ["bad-name"] = "x" } } },
    { config = { labels = { provider = "x" } } },
    { config = { max_series = 0 } },
    { config = { unknown_key = true } },
    { env = { AITHER_METRICS = "maybe" } },
    { env = { AITHER_METRICS_PORT = "abc" } },
    { env = { AITHER_METRICS_LABELS = "noequals" } }
}
for index, case in ipairs(invalid) do
    local ok = pcall(extension.initialize, fake_runtime(),
        case.config or {}, case.env and env_of(case.env) or no_env)
    check(not ok, "invalid case " .. index .. " rejected")
end

print(string.format("ok - %d assertions passed", passed))
