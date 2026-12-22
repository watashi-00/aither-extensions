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
check(manifest.version == "0.2.0", "manifest version")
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
check(declaration.render.params.now.type == "number"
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

-- Manual record accepts both {event = ...} and a bare event table.
local manual = extension.initialize({}, {}, no_env)
check(manual.config({}).registered == false, "no use_event, not registered")
contains(manual.config({}).registration_error, "record",
    "registration error explains manual record")
check(manual.record({ event = { type = "retry", timestamp = 5 } }).recorded,
    "record wrapped event")
check(manual.record({ type = "retry", timestamp = 6 }).recorded,
    "record bare event")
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
check(late.record({ type = "provider", timestamp = 1 }).recorded,
    "late load still records manually")

-- Disabled: no registration, record is a no-op, render stays valid.
local disabled_runtime = fake_runtime()
local disabled = extension.initialize(disabled_runtime,
    { enabled = false }, no_env)
check(#disabled_runtime.callbacks == 0, "disabled does not register")
local refused = disabled.record({ type = "provider", timestamp = 1 })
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
selected.record({
    type = "provider", timestamp = 1,
    usage = { prompt_tokens = 3 }, duration_ms = 1
})
check(string.find(selected.render({}).body, "aither_tokens_total", 1, true)
    == nil, "unselected collector not rendered")

-- Label escaping and value bounding.
local escaping = extension.initialize(fake_runtime(), {
    max_label_value_bytes = 16
}, no_env)
escaping.record({
    type = "provider", operation = "chat", outcome = "success",
    provider = 'a"b\\c\nd', model = string.rep("x", 64), timestamp = 1
})
local escaped_body = escaping.render({}).body
contains(escaped_body, 'provider="a\\"b\\\\c\\nd"', "label value escaped")
check(string.find(escaped_body, string.rep("x", 17), 1, true) == nil,
    "label value bounded to max bytes")

-- Cardinality bound folds extra series into the overflow series.
local bounded = extension.initialize(fake_runtime(),
    { max_series = 2, collectors = { "events" } }, no_env)
for index = 1, 5 do
    bounded.record({
        type = "provider", operation = "chat", outcome = "success",
        provider = "p" .. index, model = "m", timestamp = index
    })
end
local bounded_snapshot = bounded.snapshot({})
check(#bounded_snapshot.events == 3, "two series plus overflow")
check(bounded_snapshot.overflow_events == 3, "overflow counted")
contains(bounded.render({}).body, 'provider="__overflow__"',
    "overflow series rendered")

-- Aggregation window prunes old buckets.
local windowed = extension.initialize(fake_runtime(),
    { window_seconds = 60, collectors = { "events" } }, no_env)
windowed.record({ type = "provider", timestamp = 1000 })
windowed.record({ type = "provider", timestamp = 1000 + 3600 })
local window_snapshot = windowed.snapshot({ now = 1000 + 3600 })
check(#window_snapshot.events == 1
    and window_snapshot.events[1].value == 1, "old bucket pruned")
local cumulative = extension.initialize(fake_runtime(),
    { collectors = { "events" } }, no_env)
cumulative.record({ type = "provider", timestamp = 1000 })
cumulative.record({ type = "provider", timestamp = 1000 + 3600 })
check(cumulative.snapshot({}).events[1].value == 2, "cumulative by default")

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
