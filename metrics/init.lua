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
-- Configuration resolution lives in aither_metrics/config.lua, loaded
-- below as an internal module through the extension package.path.
-- Aggregation, snapshot, and Prometheus rendering stay here.

local Config = require("aither_metrics.config")

local OVERFLOW = "__overflow__"

-- Label values are bounded and sanitized so a hostile or accidental model
-- name cannot explode cardinality or break the exposition format.
local function bound_value(value, max_bytes)
    local text = tostring(value)
    -- Blank control characters except tab and newline; newline is
    -- escaped by escape_label_value, and a raw carriage return has no
    -- valid escape in the exposition format.
    text = string.gsub(text, "[%z\1-\8\11-\31\127]", " ")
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

local function is_finite_number(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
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
        Config.fail("config must be a table")
    end
    getenv = getenv or os.getenv
    local resolved = Config.resolve(config, getenv)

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

    local function endpoint_url()
        local host = resolved.host
        if string.find(host, ":", 1, true) then
            host = "[" .. host .. "]"
        end
        return resolved.scheme .. "://" .. host .. ":"
            .. resolved.port .. resolved.path
    end

    local function resolve_now(arguments)
        local now = arguments and arguments.now
        if not is_finite_number(now) then
            now = state.latest_timestamp or os.time()
        end
        return now
    end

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

    -- Adds to one series in a bucket family map, folding into the
    -- overflow series when the family already holds max_series distinct
    -- label tuples across all retained buckets, so the merged view never
    -- exceeds the bound either. Returns true when the addition folded.
    local function add_series(bucket, family_name, dimensions, amount,
            is_duration)
        local family = bucket[family_name]
        local key = series_key(dimensions)
        local series = family[key]
        local folded = false
        if series == nil then
            local seen = {}
            local distinct = 0
            for _, retained in pairs(state.buckets) do
                for retained_key in pairs(retained[family_name]) do
                    if not seen[retained_key] then
                        seen[retained_key] = true
                        distinct = distinct + 1
                    end
                end
            end
            if seen[key] or distinct < resolved.max_series then
                series = { dimensions = dimensions, value = 0, count = 0 }
                family[key] = series
            else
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
                folded = true
            end
        end
        series.value = series.value + amount
        if is_duration then
            series.count = series.count + 1
        end
        return folded
    end

    local function dimension(name, value, fallback)
        local kind = type(value)
        if value == nil or value == ""
            or (kind ~= "string" and kind ~= "number"
                and kind ~= "boolean")
            or (kind == "number" and not is_finite_number(value)) then
            value = fallback
        end
        local bounded = bound_value(value, resolved.max_label_value_bytes)
        -- The overflow series carries OVERFLOW in every dimension, so a
        -- legitimate value equal to the marker would collide with it in
        -- series_key. Escape marker-shaped values (the marker followed
        -- only by underscores) with one more underscore: the mapping is
        -- injective over that set, the exact marker stays unique to the
        -- overflow series, and escaping after bounding means truncation
        -- cannot recreate the marker. The escaped value may exceed
        -- max_label_value_bytes by that one byte.
        if string.match(bounded, "^__overflow__(_*)$") then
            bounded = bounded .. "_"
        end
        return { name = name, value = bounded }
    end

    local function record(event)
        if not resolved.enabled then
            return { recorded = false, reason = "disabled" }
        end
        if type(event) ~= "table" then
            Config.fail("record expects an event table")
        end
        local timestamp = event.timestamp
        if not is_finite_number(timestamp) then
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
        -- overflow_events counts events that folded in at least one
        -- family, not individual series additions.
        local folded = false
        if resolved.collectors.events then
            folded = add_series(bucket, "events", base, 1, false) or folded
        end
        if resolved.collectors.usage and type(event.usage) == "table" then
            local kinds = {
                { "prompt", event.usage.prompt_tokens },
                { "completion", event.usage.completion_tokens },
                { "total", event.usage.total_tokens }
            }
            for _, entry in ipairs(kinds) do
                if is_finite_number(entry[2]) and entry[2] >= 0 then
                    local dimensions = {
                        base[1], base[2], base[4], base[5],
                        { name = "kind", value = entry[1] }
                    }
                    folded = add_series(bucket, "tokens", dimensions,
                        entry[2], false) or folded
                end
            end
        end
        if resolved.collectors.cost and type(event.cost) == "table"
            and is_finite_number(event.cost.amount)
            and event.cost.amount >= 0 then
            local dimensions = {
                base[1], base[2], base[4], base[5],
                dimension("currency", event.cost.currency, "unknown")
            }
            folded = add_series(bucket, "cost", dimensions,
                event.cost.amount, false) or folded
        end
        if resolved.collectors.duration
            and is_finite_number(event.duration_ms)
            and event.duration_ms >= 0 then
            folded = add_series(bucket, "duration", base,
                event.duration_ms, true) or folded
        end
        if folded then
            state.overflow_events = state.overflow_events + 1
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
        for _, name in ipairs(Config.collectors) do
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
            endpoint = endpoint_url(),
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
        local now = resolve_now(arguments)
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
            endpoint = endpoint_url(),
            path = resolved.path,
            enabled = resolved.enabled,
            registered = state.registered
        }
    end

    local function snapshot(arguments)
        local now = resolve_now(arguments)
        local families = merged(now)
        local function flatten(family, is_duration)
            local entries = {}
            for _, series in ipairs(sorted_series(family)) do
                local entry = {}
                for _, dimension_entry in ipairs(series.dimensions) do
                    entry[dimension_entry.name] = dimension_entry.value
                end
                for _, name in ipairs(extra_label_names) do
                    entry[name] = bound_value(resolved.labels[name],
                        resolved.max_label_value_bytes)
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

    local use_event = nil
    if resolved.enabled
        and (type(runtime) == "table" or type(runtime) == "userdata") then
        local ok, value = pcall(function()
            return runtime.use_event
        end)
        if ok and type(value) == "function" then
            use_event = value
        end
    end
    if use_event ~= nil then
        local ok, err = pcall(function()
            use_event(runtime, function(event)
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
            -- The declared contract is { event = {...} }; a bare event
            -- table is rejected at the declaration boundary, so it is
            -- rejected here too instead of recording an unknown event.
            if type(arguments) ~= "table"
                or type(arguments.event) ~= "table" then
                Config.fail("record expects { event = {...} }")
            end
            return record(arguments.event)
        end
    }
end

return {
    initialize = initialize
}
