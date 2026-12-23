-- Validate extension manifests. manifest.lua is the single source of truth
-- for an extension identity; there is no committed distribution index.
-- When a manifest declares a functions module, the typed function
-- declaration in that module is validated too.
--
-- Usage:
--   lua scripts/validate_manifests.lua
--       Validate every top-level <folder>/manifest.lua in the repository.
--   lua scripts/validate_manifests.lua <folder> <version>
--       Validate one extension and require its manifest version to equal
--       <version> (release tags are <folder>-v<version>). Prints
--       key=value lines for the release workflow to consume.

local function fail(message)
    error(message, 0)
end

local function check(condition, message)
    if not condition then
        fail(message)
    end
end

local function is_version(value)
    return type(value) == "string"
        and value:match("^%d+%.%d+%.%d+$") ~= nil
end

local SCALAR_TYPES = {
    string = true, integer = true, float = true, number = true,
    boolean = true
}
local NUMERIC_TYPES = { integer = true, float = true, number = true }

local function is_identifier(value)
    return type(value) == "string"
        and value:match("^[a-z][a-z0-9_]*$") ~= nil
end

-- A typespec is "string", "integer", "float", "number", or "boolean",
-- or a table naming one of those scalars or "table" (named fields; no
-- fields means open), "array" (items), or "map" (values), with an
-- optional boolean flag. Integer and float are explicit; number accepts
-- both. Numeric types may declare min and max bounds.
local function validate_typespec(spec, where)
    if type(spec) == "string" then
        check(SCALAR_TYPES[spec] == true,
            where .. ": unknown typespec '" .. spec .. "'")
        return
    end
    check(type(spec) == "table",
        where .. ": typespec must be a string or a table")
    for key in pairs(spec) do
        check(key == "type" or key == "fields" or key == "items"
            or key == "values" or key == "optional"
            or key == "min" or key == "max" or key == "name",
            where .. ": unknown typespec key " .. tostring(key))
    end
    check(spec.optional == nil or type(spec.optional) == "boolean",
        where .. ": optional must be a boolean")
    if SCALAR_TYPES[spec.type] then
        check(spec.fields == nil and spec.items == nil
            and spec.values == nil and spec.name == nil,
            where .. ": scalar typespec takes no fields, items, values, "
                .. "or name")
        if spec.min ~= nil or spec.max ~= nil then
            check(NUMERIC_TYPES[spec.type] == true,
                where .. ": min and max apply to numeric types only")
            for _, bound in ipairs({ spec.min, spec.max }) do
                if bound ~= nil then
                    check(type(bound) == "number",
                        where .. ": min and max must be numbers")
                    if spec.type == "integer" then
                        check(bound == math.floor(bound),
                            where .. ": integer bounds must be whole numbers")
                    end
                end
            end
            check(spec.min == nil or spec.max == nil
                or spec.min <= spec.max,
                where .. ": min must not exceed max")
        end
    elseif spec.type == "table" then
        check(spec.items == nil and spec.values == nil
            and spec.min == nil and spec.max == nil,
            where .. ": table typespec takes no items, values, min, or max")
        check(spec.name == nil or (type(spec.name) == "string"
            and spec.name:match("^[A-Z][A-Za-z0-9]*$") ~= nil),
            where .. ": table typespec name must be a PascalCase type name")
        if spec.fields ~= nil then
            check(type(spec.fields) == "table",
                where .. ": fields must be a table")
            for field, field_spec in pairs(spec.fields) do
                check(is_identifier(field),
                    where .. ": invalid field name " .. tostring(field))
                validate_typespec(field_spec, where .. "." .. field)
            end
        end
    elseif spec.type == "array" then
        check(spec.fields == nil and spec.values == nil
            and spec.min == nil and spec.max == nil and spec.name == nil,
            where .. ": array typespec takes no fields, values, min, max, "
                .. "or name")
        check(spec.items ~= nil, where .. ": array typespec needs items")
        validate_typespec(spec.items, where .. ".items")
    elseif spec.type == "map" then
        check(spec.fields == nil and spec.items == nil
            and spec.min == nil and spec.max == nil and spec.name == nil,
            where .. ": map typespec takes no fields, items, min, max, "
                .. "or name")
        check(spec.values ~= nil, where .. ": map typespec needs values")
        validate_typespec(spec.values, where .. ".values")
    else
        fail(where .. ": unknown typespec type " .. tostring(spec.type))
    end
end

-- The functions module returns a table mapping each operation name to
-- { description, params = { field = typespec }, returns = typespec }.
local function validate_functions(folder, module)
    local path = folder .. "/" .. module .. ".lua"
    local chunk, load_error = loadfile(path, "t", {})
    check(chunk ~= nil, path .. ": " .. tostring(load_error))
    local declaration = chunk()
    check(type(declaration) == "table", path .. ": must return a table")
    local count = 0
    for name, entry in pairs(declaration) do
        count = count + 1
        check(is_identifier(name),
            path .. ": invalid function name " .. tostring(name))
        local where = path .. ": " .. name
        check(type(entry) == "table", where .. " must be a table")
        for key in pairs(entry) do
            check(key == "description" or key == "params"
                or key == "returns",
                where .. ": unknown key " .. tostring(key))
        end
        check(type(entry.description) == "string"
            and entry.description ~= "",
            where .. ".description must be a non-empty string")
        check(type(entry.params) == "table",
            where .. ".params must be a table")
        for param, param_spec in pairs(entry.params) do
            check(is_identifier(param),
                where .. ": invalid param name " .. tostring(param))
            validate_typespec(param_spec, where .. ".params." .. param)
        end
        check(entry.returns ~= nil, where .. ".returns is required")
        validate_typespec(entry.returns, where .. ".returns")
    end
    check(count > 0, path .. ": declares no functions")
end

local MANIFEST_KEYS = {
    name = true, version = true, aither_version = true,
    compatibility = true, entrypoint = true, functions = true,
    requires = true, provides = true,
    -- Recognized only so the specific migration error below fires.
    aither_api = true
}

local function is_package_name(value)
    return type(value) == "string"
        and value:match("^[a-z0-9][a-z0-9._-]*$") ~= nil
        and value:sub(-1) ~= "."
        and value:find("%.%.") == nil
end

local function check_string_array(value, where)
    check(type(value) == "table", where .. " must be an array of strings")
    local count = 0
    for key, entry in pairs(value) do
        count = count + 1
        check(type(key) == "number" and key % 1 == 0
            and key >= 1 and key <= #value,
            where .. " must be an array of strings")
        check(type(entry) == "string" and entry ~= "",
            where .. " must be an array of strings")
    end
    check(count == #value, where .. " must be an array of strings")
end

-- Dependencies are an extension name with an optional version
-- constraint: "com.acme.base", "com.acme.base >= 1.0.0".
local function validate_requires(requires, path)
    if requires == nil then
        return
    end
    check_string_array(requires, path .. ": requires")
    for _, dependency in ipairs(requires) do
        local name, rest = dependency:match(
            "^([a-z0-9][a-z0-9._-]*)%s*(.-)%s*$")
        check(name ~= nil and is_package_name(name),
            path .. ": invalid dependency '" .. dependency .. "'")
        if rest ~= "" then
            local operator, version = rest:match(
                "^([<>=]=?)%s*(%S+)$")
            check(operator ~= nil
                and (operator == ">" or operator == ">="
                    or operator == "<" or operator == "<="
                    or operator == "=" or operator == "=="),
                path .. ": invalid dependency '" .. dependency .. "'")
            check(version:match("^%d+$") ~= nil
                or version:match("^%d+%.%d+$") ~= nil
                or version:match("^%d+%.%d+%.%d+$") ~= nil,
                path .. ": invalid dependency '" .. dependency .. "'")
        end
    end
end

-- provides maps a capability kind to the capability names claimed:
-- { tool = { "com.acme.search" } }.
local function validate_provides(provides, path)
    if provides == nil then
        return
    end
    check(type(provides) == "table",
        path .. ": provides must be a table of capability kinds")
    for kind, names in pairs(provides) do
        check(is_identifier(kind),
            path .. ": invalid capability kind " .. tostring(kind))
        check_string_array(names, path .. ": provides." .. kind)
        for _, name in ipairs(names) do
            check(is_package_name(name),
                path .. ": invalid capability name '" .. name .. "'")
        end
    end
end

local function validate(folder, expected_version)
    local path = folder .. "/manifest.lua"
    check(folder:match("^[a-z0-9][a-z0-9_-]*$") ~= nil,
        path .. ": folder name must be lowercase letters, digits, '-' or '_'")
    local chunk, load_error = loadfile(path, "t", {})
    check(chunk ~= nil, path .. ": " .. tostring(load_error))
    local manifest = chunk()
    check(type(manifest) == "table", path .. ": must return a table")
    for key in pairs(manifest) do
        check(MANIFEST_KEYS[key] == true,
            path .. ": unknown manifest key " .. tostring(key))
    end

    check(is_package_name(manifest.name),
        path .. ": name must be a dotted lowercase package name")
    check(manifest.name:match("([^.]+)$") == folder,
        path .. ": last segment of name '" .. manifest.name
            .. "' must equal the folder '" .. folder .. "'")

    check(is_version(manifest.version),
        path .. ": version must be MAJOR.MINOR.PATCH")
    if expected_version ~= nil then
        check(manifest.version == expected_version,
            path .. ": version " .. manifest.version
                .. " does not match release version " .. expected_version)
    end
    check(is_version(manifest.aither_version),
        path .. ": aither_version must be MAJOR.MINOR.PATCH")
    check(type(manifest.compatibility) == "number"
        and manifest.compatibility % 1 == 0
        and manifest.compatibility >= 1,
        path .. ": compatibility must be a positive integer")
    check(manifest.aither_api == nil,
        path .. ": aither_api is no longer supported")
    validate_requires(manifest.requires, path)
    validate_provides(manifest.provides, path)

    local entrypoint = manifest.entrypoint or "init"
    check(type(entrypoint) == "string" and entrypoint ~= ""
        and entrypoint ~= "." and entrypoint ~= ".."
        and entrypoint:find("[/\\]") == nil,
        path .. ": entrypoint must be a plain module name")
    local entrypoint_path = folder .. "/" .. entrypoint .. ".lua"
    local file = io.open(entrypoint_path, "rb")
    check(file ~= nil, path .. ": entrypoint missing: " .. entrypoint_path)
    file:close()

    if manifest.functions ~= nil then
        check(type(manifest.functions) == "string"
            and manifest.functions ~= ""
            and manifest.functions ~= "." and manifest.functions ~= ".."
            and manifest.functions:find("[/\\]") == nil,
            path .. ": functions must be a plain module name")
        validate_functions(folder, manifest.functions)
    end

    return manifest
end

local folder_arg, version_arg = arg[1], arg[2]
if folder_arg ~= nil then
    check(version_arg ~= nil and is_version(version_arg),
        "usage: validate_manifests.lua [<folder> <version>]")
    local manifest = validate(folder_arg, version_arg)
    print("folder=" .. folder_arg)
    print("name=" .. manifest.name)
    print("version=" .. manifest.version)
    print("aither_version=" .. manifest.aither_version)
    print(string.format("compatibility=%d", manifest.compatibility))
else
    local pipe = assert(io.popen("ls -1d */manifest.lua 2>/dev/null"))
    local seen_names = {}
    local count = 0
    for path in pipe:lines() do
        local folder = path:match("^([^/]+)/manifest%.lua$")
        check(folder ~= nil, path .. ": unexpected manifest path")
        local manifest = validate(folder)
        check(seen_names[manifest.name] == nil,
            path .. ": duplicate extension name " .. manifest.name)
        seen_names[manifest.name] = folder
        count = count + 1
        print(string.format("manifest ok: %s %s %s",
            folder, manifest.name, manifest.version))
    end
    pipe:close()
    check(count > 0, "no manifests found")
end
