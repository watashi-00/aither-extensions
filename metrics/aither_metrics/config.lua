-- Configuration resolution for dev.aither.metrics: built-in defaults,
-- AITHER_METRICS* environment variables, and the config table passed to
-- initialize, later sources winning. See ../README.md for the full
-- reference. Internal module: init.lua loads it as
-- require("aither_metrics.config") through the extension package.path
-- the loader sets up.

local COLLECTORS = { "events", "usage", "cost", "duration" }
local COLLECTOR_SET = {}
for _, name in ipairs(COLLECTORS) do
    COLLECTOR_SET[name] = true
end

-- Event dimension names, plus the snapshot entry value fields: an extra
-- label reusing one of those names would be overwritten by the value in
-- snapshot entries, so it is rejected instead of silently dropped.
local RESERVED_LABELS = {
    type = true, operation = true, outcome = true, provider = true,
    model = true, kind = true, currency = true,
    value = true, count = true, sum_ms = true, mean_ms = true
}

local MAX_EXTRA_LABELS = 16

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

-- Structural IPv6 check: hex groups separated by colons, at most one
-- "::" compression, and an optional dotted IPv4 tail counting as two
-- groups. Zone identifiers are not accepted.
local function is_ipv6(value)
    if string.find(value, "[^%x:.]")
        or string.find(value, ":::", 1, true)
        or (string.find(value, ".", 1, true)
            and not string.match(value, ":%d+%.%d+%.%d+%.%d+$")) then
        return false
    end
    local _, compressions = string.gsub(value, "::", "")
    if compressions > 1 then
        return false
    end
    if (string.sub(value, 1, 1) == ":"
            and string.sub(value, 1, 2) ~= "::")
        or (string.sub(value, -1) == ":"
            and string.sub(value, -2) ~= "::") then
        return false
    end
    local groups = 0
    for group in string.gmatch(value, "[^:]+") do
        if string.find(group, ".", 1, true) then
            local a, b, c, d = string.match(group,
                "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
            if a == nil or tonumber(a) > 255 or tonumber(b) > 255
                or tonumber(c) > 255 or tonumber(d) > 255 then
                return false
            end
            groups = groups + 2
        elseif #group > 4 then
            return false
        else
            groups = groups + 1
        end
    end
    if compressions == 1 then
        return groups < 8
    end
    return groups == 8
end

local function validate_host(host, source)
    if type(host) ~= "string" or host == "" then
        fail(source .. " must be a host name or address without a port")
    end
    local bracketed = string.match(host, "^%[(.+)%]$")
    if bracketed ~= nil then
        if not is_ipv6(bracketed) then
            fail(source .. " must be a host name or address without a port")
        end
        return bracketed
    end
    if string.find(host, ":", 1, true) then
        if not is_ipv6(host) then
            fail(source .. " must be a host name or address without a port")
        end
        return host
    end
    if string.find(host, "[%s/%[%]?#@]") then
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

-- Parses "http://host[:port][/path]" into scheme, host, port and path
-- fields. The scheme is case insensitive and is preserved, so an https
-- endpoint is reported back as https. IPv6 hosts use the bracketed form.
local function parse_endpoint_url(url, source)
    local scheme, rest = string.match(url,
        "^([Hh][Tt][Tt][Pp][Ss]?)://(.+)$")
    local host, port, path
    if rest ~= nil then
        host, port, path = string.match(rest,
            "^(%[[^%]]+%]):(%d+)(/[^?#]*)$")
        if host == nil then
            host, path = string.match(rest, "^(%[[^%]]+%)(/[^?#]*)$")
        end
        if host == nil then
            host, port = string.match(rest, "^(%[[^%]]+%]):(%d+)$")
        end
        if host == nil then
            host = string.match(rest, "^(%[[^%]]+%])$")
        end
        if host == nil then
            host, port, path = string.match(rest,
                "^([^/:?#]+):(%d+)(/[^?#]*)$")
        end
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
    local parsed = {
        scheme = string.lower(scheme),
        host = validate_host(host, source)
    }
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
            resolved.scheme = parsed.scheme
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
            resolved.scheme = parsed.scheme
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
            resolved.scheme = parsed.scheme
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
        scheme = "http",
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
        or resolved.window_seconds ~= resolved.window_seconds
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

return {
    collectors = COLLECTORS,
    fail = fail,
    resolve = resolve_config
}
