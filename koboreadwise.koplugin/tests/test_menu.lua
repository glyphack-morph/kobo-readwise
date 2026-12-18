--[[
Tools > Readwise (menu.lua and dialogs.lua) over small stand-ins of
KOReader's widgets, with the real settings, API client and HTTPS client
against the scripted server of tests/fake_https.lua. The stand-ins are in
package.loaded only while the two modules load.
]]

local T = require("helper")
local FakeHttps = require("fake_https")
local Settings = require("koboreadwise.settings")

local TOKEN = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcdefghijklmn"
local HOME = "/mnt/onboard"
local FOLDER = HOME .. "/Readwise"

-- ui.shown lists the widgets shown and not closed, in order.
local ui = { shown = {}, repaints = 0 }

local function widget(kind)
    local class = {}
    function class:new(t)
        t.kind = kind
        if kind == "InputDialog" then
            t.typed = t.input
            function t:getInputText() return self.typed end
            function t:onShowKeyboard() self.keyboard = true end
        end
        return t
    end
    return class
end

local UIManager = {}
function UIManager:show(w) ui.shown[#ui.shown + 1] = w end
function UIManager:close(w)
    for i, s in ipairs(ui.shown) do
        if s == w then
            table.remove(ui.shown, i)
            return
        end
    end
end
function UIManager:forceRePaint() ui.repaints = ui.repaints + 1 end

local stubs = {
    ["ui/widget/infomessage"] = widget("InfoMessage"),
    ["ui/widget/inputdialog"] = widget("InputDialog"),
    ["ui/uimanager"] = UIManager,
    ["ffi/util"] = { template = function(s, ...)
        local params = { ... }
        return (s:gsub("%%([1-9][0-9]?)", function(i) return tostring(params[tonumber(i)]) end))
    end },
    ["gettext"] = function(s) return s end,
}

local Menu
do
    local mine = { "koboreadwise.menu", "koboreadwise.dialogs" }
    local saved = {}
    for name, stub in pairs(stubs) do
        saved[name] = package.loaded[name]
        package.loaded[name] = stub
    end
    for _, name in ipairs(mine) do
        package.loaded[name] = nil
    end
    local ok, mod = pcall(require, "koboreadwise.menu")
    for _, name in ipairs(mine) do
        package.loaded[name] = nil
    end
    for name in pairs(stubs) do
        package.loaded[name] = saved[name]
    end
    assert(ok, mod)
    Menu = mod
end

local function fake_store(data)
    local s = { data = data or {} }
    function s:readSetting(k) return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v return self end
    function s:delSetting(k) self.data[k] = nil return self end
    function s:flush() end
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

-- A plugin instance in the file browser. opts: files (the device's
-- files), token (already stored), auth (Readwise's answer to the token
-- check), wifi (false: Wi-Fi does not come on).
local function plugin(opts)
    opts = opts or {}
    ui.shown, ui.repaints = {}, 0
    local settings = Settings.new(fake_store(), HOME)
    assert(settings:set("cafile", "/test/ca.pem"))
    if opts.token then
        assert(settings:set("token", opts.token))
    end
    local web = FakeHttps.new{ hosts = { ["readwise.io"] = { routes = {
        ["GET /api/v2/auth/"] = opts.auth or { status = 204 },
    } } } }
    local p = { made = {}, web = web, changed = {} }
    p.ui = { file_chooser = { changeToPath = function(_, path) p.changed[#p.changed + 1] = path end } }
    p.shared = {
        settings = settings,
        home = HOME,
        fs = fake_fs(opts.files),
        net = web.net,
        make_dir = function(path)
            if opts.no_folder then
                return nil, "read-only file system"
            end
            p.made[#p.made + 1] = path
            return true
        end,
        wifi = function(text, fn, failed)
            p.wifi_text = text
            if opts.wifi == false then
                UIManager:show(stubs["ui/widget/infomessage"]:new{ text = failed.no_wifi })
            else
                fn()
            end
        end,
    }
    return p
end

local function top() return ui.shown[#ui.shown] end

-- Every text on the screen, to look for the token in.
local function all_text()
    local parts = {}
    for _, w in ipairs(ui.shown) do
        parts[#parts + 1] = tostring(w.text) .. tostring(w.title) .. tostring(w.description) .. tostring(w.input_hint)
    end
    return table.concat(parts, "\n")
end

local function texts(items)
    local list = {}
    for i, item in ipairs(items) do
        list[i] = item.text or item.text_func()
    end
    return list
end

T.case("the menu: Library, then Settings; no message without a token file", function()
    local p = plugin()
    local items = Menu.items(p)
    T.same(texts(items), { "Library", "Settings" })
    T.eq(#ui.shown, 0)
    T.falsy(p.shared.settings:has_token())
end)

T.case("a token file at the top of the storage is taken when the menu opens, and deleted", function()
    local p = plugin{ files = { [HOME .. "/readwise-token.txt"] = "\239\187\191" .. TOKEN .. "\r\n" } }
    Menu.items(p)
    T.eq(p.shared.settings:get("token"), TOKEN)
    T.eq(p.shared.fs.files[HOME .. "/readwise-token.txt"], nil, "the file is gone")
    T.eq(#ui.shown, 1)
    T.truthy(top().text:find("was read from readwise-token.txt and stored", 1, true))
    T.falsy(all_text():find(TOKEN, 1, true), "the token is not shown")
    -- The next time the menu opens nothing is said.
    ui.shown = {}
    Menu.items(p)
    T.eq(#ui.shown, 0)
end)

T.case("a token file in the Readwise folder is taken too", function()
    local p = plugin{ files = { [FOLDER .. "/readwise-token.txt"] = TOKEN } }
    T.same(Menu.token_files(p), { HOME .. "/readwise-token.txt", FOLDER .. "/readwise-token.txt" })
    T.truthy(Menu.take_token_file(p))
    T.eq(p.shared.settings:get("token"), TOKEN)
    T.eq(next(p.shared.fs.files), nil)
end)

T.case("a token file that cannot be deleted: the token is stored and the owner is told to delete it", function()
    local p = plugin{ files = { [HOME .. "/readwise-token.txt"] = TOKEN } }
    p.shared.fs.cannot_remove = true
    T.truthy(Menu.take_token_file(p))
    T.eq(p.shared.settings:get("token"), TOKEN)
    T.truthy(top().text:find("could not be deleted", 1, true))
    T.truthy(top().text:find(HOME .. "/readwise-token.txt", 1, true), "says where it is")
    T.falsy(all_text():find(TOKEN, 1, true))
end)

T.case("a token file that holds no token stays, with the reason; a stored token is kept", function()
    local p = plugin{ token = TOKEN, files = { [HOME .. "/readwise-token.txt"] = "{\\rtf1 my token}" } }
    T.falsy(Menu.take_token_file(p))
    T.eq(p.shared.settings:get("token"), TOKEN)
    T.truthy(p.shared.fs.files[HOME .. "/readwise-token.txt"], "the file stays")
    T.truthy(top().text:find("was not used", 1, true))
    T.truthy(top().text:find("does not hold a Readwise access token", 1, true))
    local empty = plugin{ files = { [HOME .. "/readwise-token.txt"] = "\n\n" } }
    T.falsy(Menu.take_token_file(empty))
    T.truthy(top().text:find("the token file is empty", 1, true))
end)

T.case("Settings: the token row says set or not set, never the token; Check needs a token", function()
    local p = plugin()
    local rows = Menu.settings(p)
    T.eq(rows[1].text_func(), "Access token: not set")
    T.eq(rows[2].text, "Check the access token")
    T.falsy(rows[2].enabled_func())
    assert(p.shared.settings:set("token", TOKEN))
    T.eq(rows[1].text_func(), "Access token: set")
    T.truthy(rows[2].enabled_func())
end)

T.case("typing the token: a refused text keeps the dialog, a good one is stored and the menu row redrawn", function()
    local p = plugin()
    local redrawn = 0
    local touchmenu = { updateItems = function() redrawn = redrawn + 1 end }
    Menu.settings(p)[1].callback(touchmenu)
    local dialog = top()
    T.eq(dialog.kind, "InputDialog")
    T.eq(dialog.input, "", "the field starts empty")
    T.eq(dialog.input_hint, "access token")
    T.truthy(dialog.keyboard)
    T.truthy(dialog.description:find("readwise-token.txt", 1, true))
    local save = dialog.buttons[1][2]
    T.eq(save.text, "Save")
    dialog.typed = "two words"
    save.callback()
    T.eq(#ui.shown, 2, "the dialog stays under the reason")
    T.truthy(top().text:find("not a Readwise access token", 1, true))
    T.falsy(p.shared.settings:has_token())
    UIManager:close(top())
    dialog.typed = "  " .. TOKEN .. "\n"
    save.callback()
    T.eq(#ui.shown, 0)
    T.eq(p.shared.settings:get("token"), TOKEN)
    T.eq(redrawn, 1)
    -- With a token set the dialog does not show it.
    Menu.edit_token(p)
    T.eq(top().input, "")
    T.truthy(top().input_hint:find("a token is set", 1, true))
    T.falsy(all_text():find(TOKEN, 1, true))
    top().buttons[1][1].callback()
    T.eq(#ui.shown, 0, "Cancel closes it")
    T.eq(p.shared.settings:get("token"), TOKEN)
end)

T.case("Check the access token: Readwise is asked once, with the token in the Authorization header only", function()
    local p = plugin{ token = TOKEN }
    Menu.check_token(p)
    T.eq(#p.web.requests, 1)
    local req = p.web.requests[1]
    T.eq(req.method, "GET")
    T.eq(req.host, "readwise.io")
    T.eq(req.path, "/api/v2/auth/")
    T.eq(req.headers["authorization"], "Token " .. TOKEN)
    T.eq(#ui.shown, 1, "the waiting message is gone")
    T.eq(top().text, "Readwise accepted the access token.")
    T.eq(ui.repaints, 1, "the waiting message was painted before the request")
    T.truthy(p.wifi_text:find("Wi-Fi", 1, true))
end)

T.case("Check the access token: a refused token, a failing server and no Wi-Fi each say so, without the token", function()
    local p = plugin{ token = TOKEN, auth = { status = 401, body = '{"detail":"Invalid token."}' } }
    Menu.check_token(p)
    T.truthy(top().text:find("did not accept the access token", 1, true))
    T.falsy(all_text():find(TOKEN, 1, true))

    p = plugin{ token = TOKEN, auth = { status = 500, body = "oops " .. TOKEN } }
    Menu.check_token(p)
    T.truthy(top().text:find("Readwise could not be asked: oops [token]", 1, true))
    T.falsy(all_text():find(TOKEN, 1, true))

    p = plugin{ token = TOKEN, wifi = false }
    Menu.check_token(p)
    T.eq(#p.web.requests, 0)
    T.truthy(top().text:find("Wi-Fi did not connect", 1, true))
end)

T.case("Library in the file browser: the folder is made and shown", function()
    local p = plugin()
    Menu.items(p)[1].callback()
    T.same(p.made, { FOLDER })
    T.same(p.changed, { FOLDER })
    T.eq(#ui.shown, 0)
end)

T.case("Library from an open book: the book is closed, then the folder is shown", function()
    local p = plugin()
    local order = {}
    p.ui = { onClose = function() order[#order + 1] = "close" end }
    local saved = package.loaded["apps/filemanager/filemanager"]
    local FileManager = {}
    function FileManager:showFiles(path) order[#order + 1] = "show " .. path end
    package.loaded["apps/filemanager/filemanager"] = FileManager
    Menu.open_library(p)
    -- With a file browser still alive under the reader, that one moves.
    FileManager.instance = { file_chooser = { changeToPath = function(_, path) order[#order + 1] = "change " .. path end } }
    Menu.open_library(p)
    package.loaded["apps/filemanager/filemanager"] = saved
    T.same(order, { "close", "show " .. FOLDER, "close", "change " .. FOLDER })
end)

T.case("Library when the folder cannot be made: said, and nothing else happens", function()
    local p = plugin{ no_folder = true }
    Menu.open_library(p)
    T.same(p.changed, {})
    T.truthy(top().text:find("could not be made: read-only file system", 1, true))
end)
