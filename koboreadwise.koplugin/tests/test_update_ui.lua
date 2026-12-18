--[[
Readwise > Update (update_ui.lua) over small stand-ins of KOReader's
widgets, UIManager and NetworkMgr, against the scripted GitHub of
tests/fake_github.lua and the in-memory file system of tests/fake_fs.lua.
The stand-ins are put in package.loaded only while update_ui.lua loads,
so other tests see KOReader's modules as they were.
]]

local T = require("helper")
local FakeFs = require("fake_fs")
local FakeGithub = require("fake_github")

local ROOT = "/mnt/onboard/.adds/koreader"
local PLUGIN = ROOT .. "/plugins/koboreadwise.koplugin"

-- The stand-ins. ui.shown lists the widgets shown and not closed, in
-- order; ui.ticks the functions given to nextTick; ui.restart the text of
-- KOReader's restart question.
local ui = {}
local function reset_ui(wifi)
    ui.shown, ui.ticks, ui.scheduled, ui.restart, ui.repaints = {}, {}, {}, nil, 0
    ui.wifi = wifi or { connected = true }
end

local function widget(kind)
    local class = {}
    function class:new(t)
        t.kind = kind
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
function UIManager:nextTick(fn) ui.ticks[#ui.ticks + 1] = fn end
function UIManager:scheduleIn(_, fn) ui.scheduled[#ui.scheduled + 1] = fn end
function UIManager:isWidgetShown(w)
    for _, s in ipairs(ui.shown) do
        if s == w then
            return true
        end
    end
    return false
end
function UIManager:getTopmostVisibleWidget() return ui.shown[#ui.shown] end
function UIManager:askForRestart(text) ui.restart = text end

local NetworkMgr = {}
function NetworkMgr:isConnected() return ui.wifi.connected end
function NetworkMgr:turnOnWifiAndWaitForConnection(fn)
    ui.wifi.asked = true
    if ui.wifi.comes_on then
        ui.wifi.connected = true
        fn()
        return true
    end
    return ui.wifi.status
end

local stubs = {
    ["ui/widget/buttondialog"] = widget("ButtonDialog"),
    ["ui/widget/confirmbox"] = widget("ConfirmBox"),
    ["ui/widget/infomessage"] = widget("InfoMessage"),
    ["ui/network/manager"] = NetworkMgr,
    ["ui/uimanager"] = UIManager,
    ["logger"] = { info = function() end, warn = function() end, err = function() end },
    ["ffi/util"] = { template = function(s, ...)
        local params = { ... }
        return (s:gsub("%%([1-9][0-9]?)", function(i) return tostring(params[tonumber(i)]) end))
    end },
    ["gettext"] = function(s) return s end,
}

local UpdateUI
do
    local saved = {}
    for name, stub in pairs(stubs) do
        saved[name] = package.loaded[name]
        package.loaded[name] = stub
    end
    package.loaded["koboreadwise.update_ui"] = nil
    local ok, mod = pcall(require, "koboreadwise.update_ui")
    package.loaded["koboreadwise.update_ui"] = nil
    for name in pairs(stubs) do
        package.loaded[name] = saved[name]
    end
    assert(ok, mod)
    UpdateUI = mod
end

local Updater = require("koboreadwise.updater")

local function installed(version)
    local fs = FakeFs.new()
    fs:add_file(PLUGIN .. "/main.lua", "-- main installed")
    fs:add_file(PLUGIN .. "/_meta.lua", FakeGithub.META)
    fs:add_file(PLUGIN .. "/version.lua", version and ('return "' .. version .. '"\n') or "return nil\n")
    return fs
end

local function context(fs, web)
    local list, extract = FakeFs.unzip(fs)
    return {
        net = web.net,
        fs = fs,
        sha256 = function() return FakeGithub.sha2().sha256() end,
        list = list,
        extract = extract,
        plugin_dir = PLUGIN,
        cafile = "/test/ca.pem",
    }
end

local function top() return ui.shown[#ui.shown] end

-- Runs the functions given to nextTick, also those they give.
local function run_ticks()
    while #ui.ticks > 0 do
        table.remove(ui.ticks, 1)()
    end
end

-- Counts Loader.freeze calls while fn runs.
local function counting_freezes(fn)
    local Loader = require("koboreadwise.loader")
    local freeze = Loader.freeze
    local count = 0
    Loader.freeze = function() count = count + 1; return 0 end
    local ok, err = pcall(fn)
    Loader.freeze = freeze
    assert(ok, err)
    return count
end

T.case("menu_item is one entry, Update, that reads plugin.net only when tapped", function()
    local plugin = {}
    local item = UpdateUI.menu_item(plugin)
    T.eq(item.text, "Update")
    T.eq(type(item.callback), "function")
    T.eq(item.sub_item_table, nil)
    local got
    local start = UpdateUI.start
    UpdateUI.start = function(net) got = net end
    plugin.net = { socket = {}, ssl = {} }
    item.callback()
    UpdateUI.start = start
    T.eq(got, plugin.net)
end)

T.case("texts: sizes, versions, offers and failures", function()
    T.eq(UpdateUI.size_text(nil), "size unknown")
    T.eq(UpdateUI.size_text(10), "1 KB")
    T.eq(UpdateUI.size_text(3 * 1024 * 1024), "3.0 MB")
    local release = { tag = "v0.2.0-x.1", zip = { size = 2048 } }
    T.eq(UpdateUI.version_text(release, "v0.2.0-x.1"), "v0.2.0-x.1, test version, 2 KB (installed)")
    local text, button = UpdateUI.offer_text({ release = { tag = "v0.2.0", zip = { size = 2048 } }, installed = "v0.1.0", relation = "older" })
    T.eq(button, "Update")
    T.truthy(text:find("Installed: v0.1.0\nLatest: v0.2.0 (2 KB)", 1, true), text)
    text, button = UpdateUI.offer_text({ release = { tag = "v0.2.0", zip = {} }, installed = nil, relation = "unknown" })
    T.eq(button, "Install v0.2.0")
    T.truthy(text:find("development build", 1, true))
    T.eq(UpdateUI.failure_text({ kind = "connect", error = "refused", stage = "check" }),
        "Readwise could not check for an update: no connection to GitHub (refused).\n\nNothing was changed.")
    T.eq(UpdateUI.failure_text({ kind = "checksum", stage = "download" }, "v0.2.0"),
        "Readwise was not updated to v0.2.0: the download does not match its checksum: it is damaged or incomplete. Try again.\n\nThe installed Readwise plugin is unchanged.")
    T.falsy(UpdateUI.failure_text({ kind = "swap_lost", error = "a", back_error = "b", path = "p", old = "o" }, "v0.2.0")
        :find("unchanged", 1, true), "no footer when the plugin is not as it was")
    T.truthy(UpdateUI.failure_text({ kind = "weird" }):find("an unknown failure (weird)", 1, true))
end)

T.case("the flow: check, Update, freeze, install, KOReader's restart question", function()
    reset_ui()
    local fs = installed("v0.9.0")
    local web = FakeGithub.new{ tag = "v0.10.0" }
    local ctx = context(fs, web)
    UpdateUI.when_connected("waiting", function() UpdateUI.check(ctx) end, { no_wifi = "no", busy = "busy" })
    local box = top()
    T.eq(box.kind, "ConfirmBox")
    T.eq(box.ok_text, "Update")
    T.eq(box.cancel_text, "Cancel")
    T.truthy(box.text:find("Installed: v0.9.0\nLatest: v0.10.0", 1, true), box.text)
    T.eq(box.other_buttons[1][1].text, "Other versions")
    T.truthy(ui.repaints > 0, "Checking... was painted before the network")
    UIManager:close(box)
    box.ok_callback()
    local freezes = counting_freezes(run_ticks)
    T.eq(freezes, 1, "frozen before the swap")
    T.eq(#ui.shown, 0, "no message stays")
    T.truthy(ui.restart and ui.restart:find("Readwise v0.10.0 is installed", 1, true), tostring(ui.restart))
    T.eq(Updater.read_stamp(fs.read(PLUGIN .. "/version.lua")), "v0.10.0")
end)

T.case("Other versions lists every version; a tap installs that one", function()
    reset_ui()
    local fs = installed("v0.10.0")
    local web = FakeGithub.new{ releases = { { tag = "v0.10.0" }, { tag = "v0.9.0" } } }
    UpdateUI.check(context(fs, web))
    local box = top()
    T.eq(box.ok_text, "Install again")
    T.eq(box.cancel_text, "Close")
    UIManager:close(box)
    box.other_buttons[1][1].callback()
    run_ticks()
    local dialog = top()
    T.eq(dialog.kind, "ButtonDialog")
    T.eq(#dialog.buttons, 3, "two versions and Close")
    T.truthy(dialog.buttons[1][1].text:find("v0.10.0", 1, true))
    T.truthy(dialog.buttons[1][1].text:find("(installed)", 1, true))
    dialog.buttons[2][1].callback()
    counting_freezes(run_ticks)
    T.truthy(ui.restart and ui.restart:find("v0.9.0", 1, true), tostring(ui.restart))
    T.eq(Updater.read_stamp(fs.read(PLUGIN .. "/version.lua")), "v0.9.0")
end)

T.case("a failed check or install ends in one message, the plugin unchanged", function()
    reset_ui()
    local fs = installed("v0.9.0")
    local web = FakeGithub.new{ api = { status = 500, body = "oops" } }
    UpdateUI.check(context(fs, web))
    T.eq(#ui.shown, 1)
    T.eq(top().kind, "InfoMessage")
    T.truthy(top().text:find("could not check for an update", 1, true), top().text)

    reset_ui()
    web = FakeGithub.new{ tag = "v0.10.0", sum = string.rep("0", 64) .. "  koboreadwise.koplugin.zip\n" }
    UpdateUI.check(context(fs, web))
    local box = top()
    UIManager:close(box)
    box.ok_callback()
    counting_freezes(run_ticks)
    T.eq(#ui.shown, 1)
    T.truthy(top().text:find("does not match its checksum", 1, true), top().text)
    T.eq(ui.restart, nil)
    T.eq(Updater.read_stamp(fs.read(PLUGIN .. "/version.lua")), "v0.9.0")
end)

T.case("Wi-Fi: waits while it comes on, says so when it does not, and Cancel stops it", function()
    local ran = 0
    local fn = function() ran = ran + 1 end
    local failed = { no_wifi = "no wifi", busy = "busy" }

    reset_ui({ connected = false, comes_on = true })
    UpdateUI.when_connected("waiting", fn, failed)
    T.eq(ran, 1)
    T.eq(#ui.shown, 0, "the waiting dialog closed")

    reset_ui({ connected = false, status = false })
    UpdateUI.when_connected("waiting", fn, failed)
    T.eq(ran, 1)
    T.eq(top().text, "no wifi")

    reset_ui({ connected = false, status = nil })
    UpdateUI.when_connected("waiting", fn, failed)
    T.eq(top().text, "busy")

    -- KOReader is connecting; the owner taps Cancel, then Wi-Fi comes up.
    reset_ui({ connected = false, status = true })
    UpdateUI.when_connected("waiting", fn, failed)
    local waiting = top()
    T.eq(waiting.kind, "ButtonDialog")
    T.eq(waiting.dismissable, false)
    waiting.buttons[1][1].callback()
    ui.wifi.connected = true
    for _, check in ipairs(ui.scheduled) do
        check()
    end
    T.eq(ran, 1, "nothing runs after Cancel")
end)
