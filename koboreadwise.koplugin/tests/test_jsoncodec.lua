local T = require("helper")
local default = require("koboreadwise.jsoncodec")

local backends = { "rxi" }
if pcall(require, "rapidjson") then
    backends[#backends + 1] = "rapidjson"
end
io.write("  (backends tested: ", table.concat(backends, ", "), "; default is ", default.backend, ")\n")

for _, name in ipairs(backends) do
    local codec = default.with_backend(name)

    T.case(name .. ": empty object and empty array", function()
        local s = codec.encode({ files = codec.object({}), elements = codec.array({}) })
        T.truthy(s:find('"files":{}', 1, true), s)
        T.truthy(s:find('"elements":[]', 1, true), s)
    end)

    T.case(name .. ": null marker encodes to null", function()
        local s = codec.encode(codec.array({ codec.null, 1 }))
        T.eq(s, "[null,1]")
        local o = codec.encode({ frameId = codec.null })
        T.eq(o, '{"frameId":null}')
    end)

    T.case(name .. ": unix times and coordinates round trip exactly", function()
        local s = codec.encode({ updated = 1762700500, ms = 1762700500123, x = -12.25 })
        T.truthy(s:find("1762700500[,}]"), s)
        T.falsy(s:find("1762700500%.0"), "integer written with a decimal point")
        local t = codec.decode(s)
        T.eq(t.updated, 1762700500)
        T.eq(t.ms, 1762700500123)
        T.eq(t.x, -12.25)
    end)

    T.case(name .. ": strings with newlines stay on one line", function()
        local s = codec.encode({ text = "a\nb \"q\" \226\130\172" })
        T.falsy(s:find("\n", 1, true))
        T.eq(codec.decode(s).text, "a\nb \"q\" \226\130\172")
    end)

    T.case(name .. ": bad input returns nil and an error", function()
        local v, err = codec.decode("{nope")
        T.eq(v, nil)
        T.truthy(err)
    end)
end
