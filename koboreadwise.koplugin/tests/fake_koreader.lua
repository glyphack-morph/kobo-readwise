--[[
Small stand-ins of the KOReader modules the plugin's screens use (menu.lua,
dialogs.lua, sync_ui.lua), for tests under plain LuaJIT.

  local KO = require("fake_koreader")
  local Menu, SyncUI = KO.load("menu", "sync_ui")   -- fresh copies over the stand-ins
  KO.reset()                 -- before each case
  KO.shown                   -- the widgets shown and not closed, in order;
                             -- each is the table given to :new, plus kind
  KO.top()                   -- the last of them
  KO.all_text()              -- every text on the screen, to look for a secret in
  KO.trapper                 -- Trapper: infos (every progress line),
                             -- dismiss_at (the number of the info call the
                             -- owner stops the work at), paused, resets
  KO.slept                   -- seconds given to ffi/util's sleep
  KO.PluginShare             -- the pluginshare table

The stand-ins are in package.loaded only while the modules load, so other
tests see KOReader's modules as they were.
]]

local KO = { shown = {}, repaints = 0, slept = 0 }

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
function UIManager:show(w) KO.shown[#KO.shown + 1] = w end
function UIManager:close(w)
    for i, s in ipairs(KO.shown) do
        if s == w then
            table.remove(KO.shown, i)
            return
        end
    end
end
function UIManager:forceRePaint() KO.repaints = KO.repaints + 1 end
KO.UIManager = UIManager

local Trapper = {}
function Trapper:wrap(fn) fn() end
function Trapper:info(text)
    self.infos[#self.infos + 1] = text
    return not (self.dismiss_at and #self.infos >= self.dismiss_at)
end
function Trapper:setPausedText(...) self.paused = { ... } end
function Trapper:reset() self.resets = self.resets + 1 end
KO.trapper = Trapper

KO.PluginShare = {}

KO.InfoMessage = widget("InfoMessage")

local stubs = {
    ["ui/widget/infomessage"] = KO.InfoMessage,
    ["ui/widget/inputdialog"] = widget("InputDialog"),
    ["ui/widget/notification"] = widget("Notification"),
    ["ui/widget/textviewer"] = widget("TextViewer"),
    ["ui/uimanager"] = UIManager,
    ["ui/trapper"] = Trapper,
    ["pluginshare"] = KO.PluginShare,
    ["logger"] = { info = function() end, warn = function() end, err = function() end },
    ["ffi/util"] = {
        template = function(s, ...)
            local params = { ... }
            return (s:gsub("%%([1-9][0-9]?)", function(i) return tostring(params[tonumber(i)]) end))
        end,
        sleep = function(seconds) KO.slept = KO.slept + seconds end,
    },
    ["gettext"] = function(s) return s end,
}

-- The plugin modules that use KOReader's widgets: loaded afresh together.
local SCREENS = { "menu", "dialogs", "sync_ui" }

-- Fresh copies of the named plugin modules, loaded over the stand-ins.
function KO.load(...)
    local saved = {}
    for name, stub in pairs(stubs) do
        saved[name] = package.loaded[name]
        package.loaded[name] = stub
    end
    for _, name in ipairs(SCREENS) do
        package.loaded["koboreadwise." .. name] = nil
    end
    local out = {}
    local ok, err = pcall(function(...)
        for i = 1, select("#", ...) do
            out[i] = require("koboreadwise." .. select(i, ...))
        end
    end, ...)
    for _, name in ipairs(SCREENS) do
        package.loaded["koboreadwise." .. name] = nil
    end
    for name in pairs(stubs) do
        package.loaded[name] = saved[name]
    end
    assert(ok, err)
    return unpack(out)
end

function KO.reset()
    KO.shown, KO.repaints, KO.slept = {}, 0, 0
    Trapper.infos, Trapper.dismiss_at, Trapper.paused, Trapper.resets = {}, nil, nil, 0
    KO.PluginShare.pause_auto_suspend = nil
end

function KO.top() return KO.shown[#KO.shown] end

function KO.all_text()
    local parts = {}
    for _, w in ipairs(KO.shown) do
        parts[#parts + 1] = tostring(w.text) .. tostring(w.title) .. tostring(w.description) .. tostring(w.input_hint)
    end
    return table.concat(parts, "\n")
end

-- A stand-in for KOReader's LuaSettings.
function KO.settings_store(data)
    local s = { data = data or {} }
    function s:readSetting(k) return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v return self end
    function s:delSetting(k) self.data[k] = nil return self end
    function s:flush() end
    return s
end

-- A new empty folder for a test's files.
function KO.temp_dir()
    local dir = os.tmpname()
    os.remove(dir)
    assert(os.execute("mkdir -p '" .. dir .. "'"))
    return dir
end

KO.reset()
return KO
