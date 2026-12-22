-- Validate extension manifests. manifest.lua is the single source of truth
-- for an extension identity; there is no committed distribution index.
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

local function validate(folder, expected_version)
    local path = folder .. "/manifest.lua"
    check(folder:match("^[a-z0-9][a-z0-9_-]*$") ~= nil,
        path .. ": folder name must be lowercase letters, digits, '-' or '_'")
    local chunk, load_error = loadfile(path, "t", {})
    check(chunk ~= nil, path .. ": " .. tostring(load_error))
    local manifest = chunk()
    check(type(manifest) == "table", path .. ": must return a table")

    check(type(manifest.name) == "string"
        and manifest.name:match("^[a-z0-9][a-z0-9._-]*$") ~= nil
        and manifest.name:sub(-1) ~= "."
        and manifest.name:find("%.%.") == nil,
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

    local entrypoint = manifest.entrypoint or "init"
    check(type(entrypoint) == "string" and entrypoint ~= ""
        and entrypoint:find("[/\\]") == nil,
        path .. ": entrypoint must be a plain module name")
    local entrypoint_path = folder .. "/" .. entrypoint .. ".lua"
    local file = io.open(entrypoint_path, "rb")
    check(file ~= nil, path .. ": entrypoint missing: " .. entrypoint_path)
    file:close()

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
