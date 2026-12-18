local T = require("helper")
local Settings = require("koboreadwise.settings")

local TOKEN = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcdefghijklmn"

-- A stand-in for KOReader's LuaSettings.
local function fake_store(data)
    local s = { data = data or {}, flushed = 0 }
    function s:readSetting(k) return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v return self end
    function s:delSetting(k) self.data[k] = nil return self end
    function s:flush() self.flushed = self.flushed + 1 end
    return s
end

local function fake_fs(files)
    local fs = { files = files or {}, cannot_remove = false }
    function fs.mode(p) return fs.files[p] and "file" or nil end
    function fs.read(p) return fs.files[p] end
    function fs.remove(p)
        if fs.cannot_remove then return nil, "read-only" end
        fs.files[p] = nil
        return true
    end
    return fs
end

local HOME = "/mnt/onboard"

T.case("defaults: no token, folder under home, video skipped, remove finished", function()
    local s = Settings.new(fake_store(), HOME .. "/")
    T.eq(s:get("token"), "")
    T.falsy(s:has_token())
    T.eq(s:get("folder"), "/mnt/onboard/Readwise")
    T.same(s:get("skip"), { video = true })
    T.eq(s:get("remove_finished"), true)
    T.eq(s:get("api_base"), "https://readwise.io")
    T.eq(s:get("cafile"), nil)
    T.truthy(s:skips("video"))
    T.falsy(s:skips("article"))
end)

T.case("the default skip set is a copy: changing it changes nothing", function()
    local s = Settings.new(fake_store(), HOME)
    s:get("skip").article = true
    T.same(s:get("skip"), { video = true })
    T.same(Settings.DEFAULTS.skip, { video = true })
end)

T.case("set stores checked values and flushes; nil goes back to the default", function()
    local store = fake_store()
    local s = Settings.new(store, HOME)
    T.eq(s:set("token", "  " .. TOKEN .. "\n"), true)
    T.eq(store.data.token, TOKEN, "trimmed")
    T.eq(s:get("token"), TOKEN)
    T.truthy(s:has_token())
    T.eq(s:set("folder", "/mnt/onboard/Articles/"), true)
    T.eq(s:get("folder"), "/mnt/onboard/Articles")
    T.eq(s:set("skip", { video = true, tweet = true, rss = false }), true)
    T.same(s:get("skip"), { video = true, tweet = true })
    T.eq(s:set("skip", {}), true)
    T.falsy(s:skips("video"), "every type can be switched on")
    T.eq(s:set("remove_finished", false), true)
    T.eq(s:get("remove_finished"), false)
    T.eq(s:set("api_base", "https://localhost:8443/"), true)
    T.eq(s:get("api_base"), "https://localhost:8443")
    T.eq(s:set("cafile", "/tmp/ca.pem"), true)
    T.eq(s:get("cafile"), "/tmp/ca.pem")
    T.eq(s:set("remove_finished", nil), true)
    T.eq(s:get("remove_finished"), true)
    T.eq(store.flushed, 8)
end)

T.case("set refuses bad values and changes nothing", function()
    local store = fake_store()
    local s = Settings.new(store, HOME)
    local refused = {
        { "token", "" }, { "token", "   " }, { "token", "has space inside" }, { "token", 42 },
        { "token", string.rep("a", 201) },
        { "folder", "relative/path" }, { "folder", "" }, { "folder", 1 },
        { "skip", { movie = true } }, { "skip", "video" },
        { "remove_finished", "yes" },
        { "api_base", "http://readwise.io" }, { "api_base", "https://readwise.io/api" },
        { "cafile", "ca.pem" },
    }
    for _, c in ipairs(refused) do
        local ok, why = s:set(c[1], c[2])
        T.eq(ok, nil, c[1] .. " " .. tostring(c[2]))
        T.truthy(type(why) == "string", c[1])
    end
    T.same(store.data, {})
    T.eq(store.flushed, 0)
end)

T.case("a stored value its check refuses reads as the default", function()
    local s = Settings.new(fake_store({
        token = "with space", folder = "nope", skip = { movie = true }, remove_finished = "yes",
        api_base = "ftp://x", cafile = 3,
    }), HOME)
    T.eq(s:get("token"), "")
    T.eq(s:get("folder"), "/mnt/onboard/Readwise")
    T.same(s:get("skip"), { video = true })
    T.eq(s:get("remove_finished"), true)
    T.eq(s:get("api_base"), "https://readwise.io")
    T.eq(s:get("cafile"), nil)
end)

T.case("an unknown setting is a bug", function()
    local s = Settings.new(fake_store(), HOME)
    T.falsy(pcall(s.get, s, "nope"))
    T.falsy(pcall(s.set, s, "nope", 1))
end)

T.case("token file: first non blank line, trimmed, stored, file removed", function()
    local path = HOME .. "/" .. Settings.TOKEN_FILE
    for _, text in ipairs({
        TOKEN,
        TOKEN .. "\n",
        "\n\n   " .. TOKEN .. "  \r\nsecond line\n",
        "\239\187\191" .. TOKEN .. "\r\n",
    }) do
        local store = fake_store()
        local s = Settings.new(store, HOME)
        local fs = fake_fs({ [path] = text })
        local found, note = s:take_token_file(path, fs)
        T.eq(found, true)
        T.eq(note, nil)
        T.eq(s:get("token"), TOKEN)
        T.eq(fs.files[path], nil, "the file is removed")
    end
end)

T.case("token file: none, empty or not a token is false and keeps the old token", function()
    local path = HOME .. "/" .. Settings.TOKEN_FILE
    local store = fake_store({ token = TOKEN })
    local s = Settings.new(store, HOME)
    local found, why = s:take_token_file(path, fake_fs())
    T.eq(found, false)
    T.truthy(why)
    for _, text in ipairs({ "", "\n  \n", "two words here" }) do
        local fs = fake_fs({ [path] = text })
        found, why = s:take_token_file(path, fs)
        T.eq(found, false)
        T.truthy(why)
        T.falsy(why:find("two words", 1, true), "the file's text is not in the reason")
        T.eq(fs.files[path], text, "the file is left alone")
        T.eq(s:get("token"), TOKEN)
    end
end)

T.case("token file: taken even when it cannot be removed, and says so without the token", function()
    local path = HOME .. "/" .. Settings.TOKEN_FILE
    local s = Settings.new(fake_store(), HOME)
    local fs = fake_fs({ [path] = TOKEN })
    fs.cannot_remove = true
    local found, note = s:take_token_file(path, fs)
    T.eq(found, true)
    T.truthy(note)
    T.falsy(note:find(TOKEN, 1, true))
    T.eq(s:get("token"), TOKEN)
end)
