--[[
JSON encode and decode with one interface for every caller.

The backend is picked once at load: lua-rapidjson when it can be required
(bundled with KOReader, written in C), otherwise the pure Lua json.lua that
ships with this plugin.

Markers that behave the same under both backends:
- codec.null encodes to JSON null.
- codec.object(t) encodes as a JSON object even when t is empty.
- codec.array(t) encodes as a JSON array even when t is empty.
]]

local OBJECT_MT = { __jsontype = "object" }
local ARRAY_MT = { __jsontype = "array" }

local function build(backend_name)
    local codec = { backend = backend_name }
    local impl
    if backend_name == "rapidjson" then
        impl = require("rapidjson")
        codec.null = impl.null
    else
        impl = require("koboreadwise.json")
        codec.null = impl.null
    end

    function codec.encode(value)
        return impl.encode(value)
    end

    -- Returns the decoded value, or nil and an error message for bad input.
    function codec.decode(text)
        local ok, value, err = pcall(impl.decode, text)
        if not ok then
            return nil, tostring(value)
        end
        if value == nil then
            return nil, err or "invalid JSON"
        end
        return value
    end

    function codec.object(t)
        return setmetatable(t or {}, OBJECT_MT)
    end

    function codec.array(t)
        return setmetatable(t or {}, ARRAY_MT)
    end

    function codec.is_null(value)
        return value == nil or value == codec.null
    end

    -- Returns a codec bound to a named backend ("rapidjson" or "rxi").
    function codec.with_backend(name)
        return build(name)
    end

    return codec
end

local function has_rapidjson()
    local ok, mod = pcall(require, "rapidjson")
    return ok and type(mod) == "table" and type(mod.encode) == "function"
end

return build(has_rapidjson() and "rapidjson" or "rxi")
