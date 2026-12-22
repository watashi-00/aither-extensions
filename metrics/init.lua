-- dev.aither.metrics: aggregates Aither Runtime observability events into
-- bounded counters and renders them in the Prometheus text exposition
-- format. The Runtime core does not serve metrics and this extension does
-- not open a socket either: the host application serves the body returned
-- by the "render" operation at the configured endpoint.
--
-- Events come from runtime:use_event, registered during initialize, which
-- the host must call before runtime:start() for registration to succeed.
-- When registration is unavailable (for example the extension was loaded
-- after start), the host can feed events manually through the "record"
-- operation, for instance by draining runtime:poll_events().
--
-- Configuration is resolved in this order, later sources winning:
-- built-in defaults, AITHER_METRICS* environment variables, and the config
-- table passed to initialize. See README.md for the full reference.

local COLLECTORS = { "events", "usage", "cost", "duration" }
local COLLECTOR_SET = {}
for _, name in ipairs(COLLECTORS) do
    COLLECTOR_SET[name] = true
end

local RESERVED_LABELS = {
    type = true, operation = true, outcome = true, provider = true,
    model = true, kind = true, currency = true
}

local MAX_EXTRA_LABELS = 16
local OVERFLOW = "__overflow__"

local function fail(message)
    error("dev.aither.metrics: " .. message, 3)
end

local function is_integer(value)
    return type(value) == "number" and value == math.floor(value)
        and value ~= math.huge and value ~= -math.huge
end

local function parse_boolean(value, source)
    if type(value) == "boolean" then
        return value
    end
    if type(value) == "string" then
        local lowered = string.lower(value)
        if lowered == "on" or lowered == "true" or lowered == "1"
            or lowered == "yes" then
            return true
        end
        if lowered == "off" or lowered == "false" or lowered == "0"
            or lowered == "no" or lowered == "disabled" then
            return false
        end
    end
    fail(source .. " must be a boolean (on/off, true/false, 1/0)")
end

local function parse_number(value, source)
    if type(value) == "number" then
        return value
    end
    if type(value) == "string" then
        local parsed = tonumber(value)
        if parsed ~= nil then
            return parsed
        end
    end
    fail(source .. " must be a number")
end

local function validate_path(path, source)
    if type(path) ~= "string" or string.sub(path, 1, 1) ~= "/"
        or string.find(path, "[%s?#]") then
        fail(source .. " must be an absolute path without query or fragment")
    end
    return path
end

local function validate_host(host, source)
    if type(host) ~= "string" or host == ""
        or string.find(host, "[%s/:?#@]") then
        fail(source .. " must be a host name or address without a port")
    end
    return host
end

local function validate_port(port, source)
    local parsed = parse_number(port, source)
    if not is_integer(parsed) or parsed < 1 or parsed > 65535 then
        fail(source .. " must be an integer between 1 and 65535")
    end
    return parsed
end

-- Parses "http://host[:port][/path]" into host, port and path fields.
local function parse_endpoint_url(url, source)
    local rest = string.match(url, "^https?://(.+)$")
    local host, port, path
    if rest ~= nil then
        host, port, path = string.match(rest, "^([^/:?#]+):(%d+)(/[^?#]*)$")
        if host == nil then
            host, path = string.match(rest, "^([^/:?#]+)(/[^?#]*)$")
        end
        if host == nil then
            host, port = string.match(rest, "^([^/:?#]+):(%d+)$")
        end
        if host == nil then
            host = string.match(rest, "^([^/:?#]+)$")
        end
    end
    if host == nil then
        fail(source .. " must be on/off, an absolute path, or an http(s) URL")
    end
    local parsed = { host = validate_host(host, source) }
    if port ~= nil and port ~= "" then
        parsed.port = validate_port(port, source)
    end
    if path ~= nil and path ~= "" then
        parsed.path = validate_path(path, source)
    end
    return parsed
end

local function parse_collectors(value, source)
    local collectors = {}
    if type(value) == "string" then
        for name in string.gmatch(value, "[^,%s]+") do
            if not COLLECTOR_SET[name] then
                fail(source .. " names an unknown collector: " .. name)
            end
            collectors[name] = true
        end
        return collectors
    end
    if type(value) ~= "table" then
        fail(source .. " must be a table or a comma separated string")
    end
    local array_form = value[1] ~= nil
    if array_form then
        for _, name in ipairs(value) do
            if type(name) ~= "string" or not COLLECTOR_SET[name] then
                fail(source .. " names an unknown collector: "
                    .. tostring(name))
            end
            collectors[name] = true
        end
        return collectors
    end
    -- Map form toggles collectors over the all-enabled default.
    for _, name in ipairs(COLLECTORS) do
        collectors[name] = true
    end
    for name, enabled in pairs(value) do
        if not COLLECTOR_SET[name] then
            fail(source .. " names an unknown collector: " .. tostring(name))
        end
        collectors[name] = parse_boolean(enabled, source .. "." .. name)
    end
    return collectors
end

local function validate_labels(labels, source)
    if type(labels) ~= "table" then
        fail(source .. " must be a table of label names to values")
    end
    local validated = {}
    local count = 0
    for name, value in pairs(labels) do
        if type(name) ~= "string"
            or not string.match(name, "^[a-zA-Z_][a-zA-Z0-9_]*$") then
            fail(source .. " has an invalid label name: " .. tostring(name))
        end
        if RESERVED_LABELS[name] then
            fail(source .. " label " .. name
                .. " is reserved for event dimensions")
        end
        local kind = type(value)
        if kind ~= "string" and kind ~= "number" and kind ~= "boolean" then
            fail(source .. "." .. name
                .. " must be a string, number, or boolean")
        end
        validated[name] = tostring(value)
        count = count + 1
    end
    if count > MAX_EXTRA_LABELS then
        fail(source .. " declares more than " .. MAX_EXTRA_LABELS .. " labels")
    end
    return validated
end

local function parse_labels_env(value, source)
    local labels = {}
    for pair in string.gmatch(value, "[^,]+") do
        local name, label_value = string.match(pair, "^%s*([^=]+)=(.*)$")
        if name == nil then
            fail(source .. " must be comma separated name=value pairs")
        end
        labels[string.gsub(name, "%s", "")] = label_value
    end
    return validate_labels(labels, source)
end

local function apply_environment(resolved, getenv)
    local master = getenv("AITHER_METRICS")
    if master ~= nil and master ~= "" then
        local lowered = string.lower(master)
        if lowered == "on" or lowered == "true" or lowered == "1"
            or lowered == "yes" then
            resolved.enabled = true
        elseif lowered == "off" or lowered == "false" or lowered == "0"
            or lowered == "no" or lowered == "disabled" then
            resolved.enabled = false
        elseif string.sub(master, 1, 1) == "/" then
            resolved.enabled = true
            resolved.path = validate_path(master, "AITHER_METRICS")
        else
            local parsed = parse_endpoint_url(master, "AITHER_METRICS")
            resolved.enabled = true
            resolved.host = parsed.host
            if parsed.port ~= nil then
                resolved.port = parsed.port
            end
            if parsed.path ~= nil then
                resolved.path = parsed.path
            end
        end
    end
    local enabled = getenv("AITHER_METRICS_ENABLED")
    if enabled ~= nil and enabled ~= "" then
        resolved.enabled = parse_boolean(enabled, "AITHER_METRICS_ENABLED")
    end
    local endpoint = getenv("AITHER_METRICS_ENDPOINT")
    if endpoint ~= nil and endpoint ~= "" then
        if string.sub(endpoint, 1, 1) == "/" then
            resolved.path = validate_path(endpoint, "AITHER_METRICS_ENDPOINT")
        else
            local parsed = parse_endpoint_url(endpoint,
                "AITHER_METRICS_ENDPOINT")
            resolved.host = parsed.host
            if parsed.port ~= nil then
                resolved.port = parsed.port
            end
            if parsed.path ~= nil then
                resolved.path = parsed.path
            end
        end
    end
    local path = getenv("AITHER_METRICS_PATH")
    if path ~= nil and path ~= "" then
        resolved.path = validate_path(path, "AITHER_METRICS_PATH")
    end
    local host = getenv("AITHER_METRICS_HOST")
    if host ~= nil and host ~= "" then
        resolved.host = validate_host(host, "AITHER_METRICS_HOST")
    end
    local port = getenv("AITHER_METRICS_PORT")
    if port ~= nil and port ~= "" then
        resolved.port = validate_port(port, "AITHER_METRICS_PORT")
    end
    local window = getenv("AITHER_METRICS_WINDOW_SECONDS")
    if window ~= nil and window ~= "" then
        resolved.window_seconds = parse_number(window,
            "AITHER_METRICS_WINDOW_SECONDS")
    end
    local collectors = getenv("AITHER_METRICS_COLLECTORS")
    if collectors ~= nil and collectors ~= "" then
        resolved.collectors = parse_collectors(collectors,
            "AITHER_METRICS_COLLECTORS")
    end
    local labels = getenv("AITHER_METRICS_LABELS")
    if labels ~= nil and labels ~= "" then
        resolved.labels = parse_labels_env(labels, "AITHER_METRICS_LABELS")
    end
    local max_series = getenv("AITHER_METRICS_MAX_SERIES")
    if max_series ~= nil and max_series ~= "" then
        resolved.max_series = parse_number(max_series,
            "AITHER_METRICS_MAX_SERIES")
    end
end

local KNOWN_CONFIG_KEYS = {
    enabled = true, endpoint = true, path = true, host = true, port = true,
    window_seconds = true, aggregation_window_seconds = true,
    collectors = true, labels = true, max_series = true,
    max_label_value_bytes = true
}

local function apply_config(resolved, config)
    for key in pairs(config) do
        if not KNOWN_CONFIG_KEYS[key] then
            fail("unknown config key: " .. tostring(key))
        end
    end
    if config.enabled ~= nil then
        resolved.enabled = parse_boolean(config.enabled, "config.enabled")
    end
    if config.endpoint ~= nil then
        if type(config.endpoint) ~= "string" then
            fail("config.endpoint must be a path or an http(s) URL string")
        end
        if string.sub(config.endpoint, 1, 1) == "/" then
            resolved.path = validate_path(config.endpoint, "config.endpoint")
        else
            local parsed = parse_endpoint_url(config.endpoint,
                "config.endpoint")
            resolved.host = parsed.host
            if parsed.port ~= nil then
                resolved.port = parsed.port
            end
            if parsed.path ~= nil then
                resolved.path = parsed.path
            end
        end
    end
    if config.path ~= nil then
        resolved.path = validate_path(config.path, "config.path")
    end
    if config.host ~= nil then
        resolved.host = validate_host(config.host, "config.host")
    end
    if config.port ~= nil then
        resolved.port = validate_port(config.port, "config.port")
    end
    local window = config.window_seconds
    if window == nil then
        window = config.aggregation_window_seconds
    end
    if window ~= nil then
        resolved.window_seconds = parse_number(window,
            "config.window_seconds")
    end
    if config.collectors ~= nil then
        resolved.collectors = parse_collectors(config.collectors,
            "config.collectors")
    end
    if config.labels ~= nil then
        resolved.labels = validate_labels(config.labels, "config.labels")
    end
    if config.max_series ~= nil then
        resolved.max_series = parse_number(config.max_series,
            "config.max_series")
    end
    if config.max_label_value_bytes ~= nil then
        resolved.max_label_value_bytes = parse_number(
            config.max_label_value_bytes, "config.max_label_value_bytes")
    end
end

local function resolve_config(config, getenv)
    local resolved = {
        enabled = true,
        host = "127.0.0.1",
        port = 9464,
        path = "/metrics",
        window_seconds = 0,
        collectors = {
            events = true, usage = true, cost = true, duration = true
        },
        labels = {},
        max_series = 512,
        max_label_value_bytes = 128
    }
    apply_environment(resolved, getenv)
    apply_config(resolved, config)
    if type(resolved.window_seconds) ~= "number"
        or resolved.window_seconds < 0
        or resolved.window_seconds == math.huge then
        fail("window_seconds must be a finite number >= 0")
    end
    if not is_integer(resolved.max_series) or resolved.max_series < 1
        or resolved.max_series > 65536 then
        fail("max_series must be an integer between 1 and 65536")
    end
    if not is_integer(resolved.max_label_value_bytes)
        or resolved.max_label_value_bytes < 8
        or resolved.max_label_value_bytes > 4096 then
        fail("max_label_value_bytes must be an integer between 8 and 4096")
    end
    -- Map form collectors may omit names; omitted means disabled only when
    -- the caller used the map form, which parse_collectors already encoded
    -- by returning just the named entries. Fill the rest for a stable
    -- effective configuration.
    for _, name in ipairs(COLLECTORS) do
        if resolved.collectors[name] == nil then
            resolved.collectors[name] = false
        end
    end
    return resolved
end

-- Label values are bounded and sanitized so a hostile or accidental model
-- name cannot explode cardinality or break the exposition format.
local function bound_value(value, max_bytes)
    local text = tostring(value)
    text = string.gsub(text, "[%z\1-\8\11\12\14-\31\127]", " ")
    if #text > max_bytes then
        text = string.sub(text, 1, max_bytes)
        -- Do not split a UTF-8 sequence at the cut point.
        while #text > 0 do
            local byte = string.byte(text, #text)
            if byte < 128 or byte >= 192 then
                if byte >= 192 then
                    text = string.sub(text, 1, #text - 1)
                end
                break
            end
            text = string.sub(text, 1, #text - 1)
        end
    end
    return text
end

local function escape_label_value(value)
    local escaped = string.gsub(value, "\\", "\\\\")
    escaped = string.gsub(escaped, '"', '\\"')
    escaped = string.gsub(escaped, "\n", "\\n")
    return escaped
end

local function format_number(value)
    if value == math.floor(value) and math.abs(value) < 1e15 then
        return string.format("%.0f", value)
    end
    return string.format("%.12g", value)
end

local function new_bucket()
    return { events = {}, tokens = {}, cost = {}, duration = {} }
end

-- The optional third argument overrides environment lookup and exists for
-- tests; the Aither loader calls initialize(runtime, config) only.
local function initialize(runtime, config, getenv)
    config = config or {}
    if type(config) ~= "table" then
        fail("config must be a table")
    end
    getenv = getenv or os.getenv
    local resolved = resolve_config(config, getenv)

    local extra_label_names = {}
    for name in pairs(resolved.labels) do
        extra_label_names[#extra_label_names + 1] = name
    end
    table.sort(extra_label_names)

    local state = {
        registered = false,
        registration_error = nil,
        buckets = {},
        overflow_events = 0,
        recorded_events = 0,
        latest_timestamp = nil
    }

    local function bucket_for(timestamp)
        local key = 0
        if resolved.window_seconds > 0 then
            key = math.floor(timestamp / resolved.window_seconds)
                * resolved.window_seconds
        end
        local bucket = state.buckets[key]
        if bucket == nil then
            bucket = new_bucket()
            state.buckets[key] = bucket
        end
        return bucket
    end

    local function prune(now)
        if resolved.window_seconds <= 0 then
            return
        end
        local cutoff = now - resolved.window_seconds
        for key in pairs(state.buckets) do
            if key + resolved.window_seconds <= cutoff then
                state.buckets[key] = nil
            end
        end
    end

    local function series_key(dimensions)
        local parts = {}
        for index, dimension in ipairs(dimensions) do
            parts[index] = dimension.name .. "\0" .. dimension.value
        end
        return table.concat(parts, "\0")
    end

    -- Adds to one series in a family map, folding into the overflow series
    -- when the family already holds max_series distinct label tuples.
    local function add_series(family, dimensions, amount, is_duration)
        local key = series_key(dimensions)
        local series = family[key]
        if series == nil then
            local count = 0
            for _ in pairs(family) do
                count = count + 1
            end
            if count >= resolved.max_series then
                local overflow_dimensions = {}
                for index, dimension in ipairs(dimensions) do
                    overflow_dimensions[index] = {
                        name = dimension.name, value = OVERFLOW
                    }
                end
                key = series_key(overflow_dimensions)
                series = family[key]
                if series == nil then
                    series = {
                        dimensions = overflow_dimensions, value = 0, count = 0
                    }
                    family[key] = series
                end
                state.overflow_events = state.overflow_events + 1
            else
                series = { dimensions = dimensions, value = 0, count = 0 }
                family[key] = series
            end
        end
        series.value = series.value + amount
        if is_duration then
            series.count = series.count + 1
        end
    end

    local function dimension(name, value, fallback)
        if value == nil or value == "" then
            value = fallback
        end
        return {
            name = name,
            value = bound_value(value, resolved.max_label_value_bytes)
        }
    end

    local function record(event)
        if not resolved.enabled then
            return { recorded = false, reason = "disabled" }
        end
        if type(event) ~= "table" then
            fail("record expects an event table")
        end
        local timestamp = event.timestamp
        if type(timestamp) ~= "number" then
            timestamp = os.time()
        end
        if state.latest_timestamp == nil
            or timestamp > state.latest_timestamp then
            state.latest_timestamp = timestamp
        end
        prune(timestamp)
        local bucket = bucket_for(timestamp)
        local base = {
            dimension("type", event.type, "unknown"),
            dimension("operation", event.operation, "unknown"),
            dimension("outcome", event.outcome, "unknown"),
            dimension("provider", event.provider, ""),
            dimension("model", event.model, "")
        }
        if resolved.collectors.events then
            add_series(bucket.events, base, 1, false)
        end
        if resolved.collectors.usage and type(event.usage) == "table" then
            local kinds = {
                { "prompt", event.usage.prompt_tokens },
                { "completion", event.usage.completion_tokens },
                { "total", event.usage.total_tokens }
            }
            for _, entry in ipairs(kinds) do
                if type(entry[2]) == "number" and entry[2] >= 0 then
                    local dimensions = {
                        base[1], base[2], base[4], base[5],
                        { name = "kind", value = entry[1] }
                    }
                    add_series(bucket.tokens, dimensions, entry[2], false)
                end
            end
        end
        if resolved.collectors.cost and type(event.cost) == "table"
            and type(event.cost.amount) == "number"
            and event.cost.amount >= 0 then
            local dimensions = {
                base[1], base[2], base[4], base[5],
                dimension("currency", event.cost.currency, "unknown")
            }
            add_series(bucket.cost, dimensions, event.cost.amount, false)
        end
        if resolved.collectors.duration
            and type(event.duration_ms) == "number"
            and event.duration_ms >= 0 then
            add_series(bucket.duration, base, event.duration_ms, true)
        end
        state.recorded_events = state.recorded_events + 1
        return { recorded = true }
    end

    -- Merges the retained buckets into one map per family.
    local function merged(now)
        prune(now)
        local families = {
            events = {}, tokens = {}, cost = {}, duration = {}
        }
        for _, bucket in pairs(state.buckets) do
            for family_name, family in pairs(families) do
                for key, series in pairs(bucket[family_name]) do
                    local target = family[key]
                    if target == nil then
                        target = {
                            dimensions = series.dimensions, value = 0, count = 0
                        }
                        family[key] = target
                    end
                    target.value = target.value + series.value
                    target.count = target.count + series.count
                end
            end
        end
        return families
    end

    local function sorted_series(family)
        local list = {}
        for _, series in pairs(family) do
            list[#list + 1] = series
        end
        table.sort(list, function(left, right)
            return series_key(left.dimensions)
                < series_key(right.dimensions)
        end)
        return list
    end

    local function render_labels(dimensions)
        local parts = {}
        for _, dimension_entry in ipairs(dimensions) do
            parts[#parts + 1] = dimension_entry.name .. '="'
                .. escape_label_value(dimension_entry.value) .. '"'
        end
        for _, name in ipairs(extra_label_names) do
            parts[#parts + 1] = name .. '="'
                .. escape_label_value(bound_value(resolved.labels[name],
                    resolved.max_label_value_bytes)) .. '"'
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end

    local function effective_config()
        local collectors = {}
        for _, name in ipairs(COLLECTORS) do
            collectors[name] = resolved.collectors[name]
        end
        local labels = {}
        for name, value in pairs(resolved.labels) do
            labels[name] = value
        end
        return {
            enabled = resolved.enabled,
            registered = state.registered,
            registration_error = state.registration_error,
            host = resolved.host,
            port = resolved.port,
            path = resolved.path,
            endpoint = "http://" .. resolved.host .. ":"
                .. resolved.port .. resolved.path,
            window_seconds = resolved.window_seconds,
            collectors = collectors,
            labels = labels,
            max_series = resolved.max_series,
            max_label_value_bytes = resolved.max_label_value_bytes,
            recorded_events = state.recorded_events,
            overflow_events = state.overflow_events
        }
    end

    local function render(arguments)
        arguments = arguments or {}
        local now = arguments.now
        if type(now) ~= "number" then
            now = state.latest_timestamp or os.time()
        end
        local families = merged(now)
        local lines = {}
        local function family_block(help, metric, metric_type, samples)
            lines[#lines + 1] = "# HELP " .. metric .. " " .. help
            lines[#lines + 1] = "# TYPE " .. metric .. " " .. metric_type
            for _, sample in ipairs(samples) do
                lines[#lines + 1] = sample
            end
        end
        if resolved.collectors.events then
            local samples = {}
            for _, series in ipairs(sorted_series(families.events)) do
                samples[#samples + 1] = "aither_events_total"
                    .. render_labels(series.dimensions) .. " "
                    .. format_number(series.value)
            end
            family_block("Aither Runtime observability events by type, "
                .. "operation, outcome, provider, and model.",
                "aither_events_total", "counter", samples)
        end
        if resolved.collectors.usage then
            local samples = {}
            for _, series in ipairs(sorted_series(families.tokens)) do
                samples[#samples + 1] = "aither_tokens_total"
                    .. render_labels(series.dimensions) .. " "
                    .. format_number(series.value)
            end
            family_block("Provider reported tokens by kind: prompt, "
                .. "completion, and total.",
                "aither_tokens_total", "counter", samples)
        end
        if resolved.collectors.cost then
            local samples = {}
            for _, series in ipairs(sorted_series(families.cost)) do
                samples[#samples + 1] = "aither_cost_total"
                    .. render_labels(series.dimensions) .. " "
                    .. format_number(series.value)
            end
            family_block("Host priced cost estimate in the labelled "
                .. "currency.", "aither_cost_total", "counter", samples)
        end
        if resolved.collectors.duration then
            local samples = {}
            for _, series in ipairs(sorted_series(families.duration)) do
                local labels = render_labels(series.dimensions)
                samples[#samples + 1] = "aither_duration_milliseconds_sum"
                    .. labels .. " " .. format_number(series.value)
                samples[#samples + 1] = "aither_duration_milliseconds_count"
                    .. labels .. " " .. format_number(series.count)
            end
            family_block("Span duration in milliseconds.",
                "aither_duration_milliseconds", "summary", samples)
        end
        local series_count = 0
        for _, family in pairs(families) do
            for _ in pairs(family) do
                series_count = series_count + 1
            end
        end
        family_block("Series currently retained across all families.",
            "aither_metrics_series", "gauge", {
                "aither_metrics_series" .. render_labels({})
                    .. " " .. format_number(series_count)
            })
        family_block("Events folded into overflow series because a family "
            .. "reached max_series.",
            "aither_metrics_overflow_events_total", "counter", {
                "aither_metrics_overflow_events_total" .. render_labels({})
                    .. " " .. format_number(state.overflow_events)
            })
        return {
            content_type = "text/plain; version=0.0.4; charset=utf-8",
            body = table.concat(lines, "\n") .. "\n",
            endpoint = "http://" .. resolved.host .. ":"
                .. resolved.port .. resolved.path,
            path = resolved.path,
            enabled = resolved.enabled,
            registered = state.registered
        }
    end

    local function snapshot(arguments)
        arguments = arguments or {}
        local now = arguments.now
        if type(now) ~= "number" then
            now = state.latest_timestamp or os.time()
        end
        local families = merged(now)
        local function flatten(family, is_duration)
            local entries = {}
            for _, series in ipairs(sorted_series(family)) do
                local entry = {}
                for _, dimension_entry in ipairs(series.dimensions) do
                    entry[dimension_entry.name] = dimension_entry.value
                end
                for _, name in ipairs(extra_label_names) do
                    entry[name] = resolved.labels[name]
                end
                if is_duration then
                    entry.sum_ms = series.value
                    entry.count = series.count
                    entry.mean_ms = series.count > 0
                        and series.value / series.count or 0
                else
                    entry.value = series.value
                end
                entries[#entries + 1] = entry
            end
            return entries
        end
        local series_count = 0
        for _, family in pairs(families) do
            for _ in pairs(family) do
                series_count = series_count + 1
            end
        end
        return {
            enabled = resolved.enabled,
            registered = state.registered,
            window_seconds = resolved.window_seconds,
            generated_at = now,
            recorded_events = state.recorded_events,
            overflow_events = state.overflow_events,
            series_count = series_count,
            events = flatten(families.events, false),
            tokens = flatten(families.tokens, false),
            cost = flatten(families.cost, false),
            duration = flatten(families.duration, true)
        }
    end

    if resolved.enabled and type(runtime) == "table"
        and type(runtime.use_event) == "function" then
        local ok, err = pcall(function()
            runtime:use_event(function(event)
                record(event)
            end)
        end)
        if ok then
            state.registered = true
        else
            -- Loaded after start, or the registry is frozen. The extension
            -- still serves render/snapshot/config and accepts manual
            -- record calls; the failure stays visible in config.
            state.registration_error = tostring(err)
        end
    elseif resolved.enabled then
        state.registration_error =
            "runtime does not expose use_event; feed events via record"
    end

    return {
        render = render,
        snapshot = snapshot,
        config = function()
            return effective_config()
        end,
        record = function(arguments)
            arguments = arguments or {}
            if type(arguments.event) == "table" then
                return record(arguments.event)
            end
            return record(arguments)
        end
    }
end

return {
    initialize = initialize
}
