--[[
Readwise plugin: reads the Readwise Reader inbox on the e-reader and syncs
position, highlights, notes and tags both ways (see the README).

This file wires the plugin into KOReader and stays small on purpose. It
needs only the loader and, for Update, the update modules. Everything else
is loaded inside a guard, so a version with a fault elsewhere still shows
Tools > Readwise > Update, and the next version can be installed over
Wi-Fi.
]]

local plugin_dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
dofile(plugin_dir .. "/loader.lua").register(plugin_dir)

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

-- LuaSocket and LuaSec for the HTTPS client. ssl is nil on a KOReader
-- build without LuaSec; the client says so when asked for a request.
local function network()
    local ssl, err = require("koboreadwise.tls").load_ssl()
    if not ssl then
        logger.warn("koboreadwise: LuaSec cannot be loaded:", err)
    end
    return { socket = require("socket"), ssl = ssl }
end

-- The newest plugin instance, the one whose screens are there: KOReader
-- makes a new one on every switch between the file browser and a book.
local newest
local function current()
    return newest
end

-- What the file browser's instance and the reader's share, made once per
-- KOReader start, when first needed (see menu.lua for the fields).
local shared
local function share()
    if shared then
        return shared
    end
    local DataStorage = require("datastorage")
    local Device = require("device")
    local util = require("util")
    local home = (Device.home_dir or DataStorage:getDataDir()):gsub("/+$", "")
    shared = {
        home = home,
        library = DataStorage:getDataDir() .. "/koboreadwise/library.json",
        settings = require("koboreadwise.settings").open(home),
        fs = require("koboreadwise.store").real_fs(),
        net = network(),
        make_dir = function(path) return util.makePath(path) end,
        wifi = require("koboreadwise.update_ui").when_connected,
        online = function()
            local NetworkMgr = require("ui/network/manager")
            return NetworkMgr:isWifiOn() and NetworkMgr:isConnected()
        end,
        current = current,
    }
    return shared
end

-- Puts the Readwise entry at the top of the Tools tab, in the file browser
-- and in the reader. Draw (kobo-draw) puts itself first the same way, so
-- with both installed the order is Draw, Readwise whichever loads first.
local function pin_to_tools()
    for __, name in ipairs({ "ui/elements/filemanager_menu_order", "ui/elements/reader_menu_order" }) do
        local tools = require(name).tools
        local at, pinned = 1, false
        for i, id in ipairs(tools) do
            pinned = pinned or id == "koboreadwise"
            if id == "kobodraw" then
                at = i + 1
            end
        end
        if not pinned then
            table.insert(tools, at, "koboreadwise")
        end
    end
end

local Readwise = WidgetContainer:extend{
    name = "koboreadwise",
    is_doc_only = false,
}

function Readwise:init()
    -- In a pcall: the menu, with Update in it, must be registered whatever
    -- happens here.
    pcall(pin_to_tools)
    pcall(self.onDispatcherRegisterActions, self)
    pcall(self.add_link_button, self)
    newest = self
    local ok, err = pcall(function()
        require("koboreadwise.sleep").install(current)
    end)
    if not ok then
        logger.err("koboreadwise: no sync before sleep:", err)
    end
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function Readwise:onCloseWidget()
    if newest == self then
        newest = nil
    end
end

-- Save to Readwise in the dialog KOReader shows when a link to the web
-- is tapped in a book (readerlink.lua, addToExternalLinkDialog; the
-- Wallabag plugin adds its button the same way).
function Readwise:add_link_button()
    local link = self.ui and self.ui.link
    if not (link and link.addToExternalLinkDialog) then
        return
    end
    link:addToExternalLinkDialog("26_koboreadwise", function(this, link_url)
        return {
            text = _("Save to Readwise"),
            show_in_dialog_func = function(url)
                return require("koboreadwise.menu").is_web_link(url)
            end,
            callback = function()
                UIManager:close(this.external_link_dialog)
                self:guarded(true, function() require("koboreadwise.menu").save_link(self, link_url) end)
            end,
        }
    end)
end

-- Sync as an action for gestures and shortcuts.
function Readwise:onDispatcherRegisterActions()
    require("dispatcher"):registerAction("koboreadwise_sync", {
        category = "none",
        event = "ReadwiseSync",
        title = _("Readwise: sync"),
        general = true,
    })
end

-- Runs something of the plugin that is not Update. A fault in it is
-- logged and, when `say` is set, shown; it never reaches KOReader.
function Readwise:guarded(say, action)
    local ok, err = xpcall(function()
        self.shared = share()
        action()
    end, debug.traceback)
    if not ok then
        logger.err("koboreadwise:", err)
        if say then
            UIManager:show(InfoMessage:new{
                text = T(_("The Readwise plugin hit a fault. Readwise > Update may bring a version that fixes it.\n\n%1"),
                    tostring(err):match("^[^\n]*")),
            })
        end
    end
end

function Readwise:onReadwiseSync()
    self:guarded(true, function() require("koboreadwise.menu").sync(self) end)
    return true
end

-- A book was opened: a moment later, so the page shows first, a position
-- from Reader is jumped to and waiting highlights are placed.
function Readwise:onReaderReady()
    UIManager:scheduleIn(0.5, function()
        -- Only while that book is still the one open.
        if self.ui and self.ui.document then
            self:guarded(false, function() require("koboreadwise.sync_ui").opened(self) end)
        end
    end)
end

-- What the owner changes in a book is sent soon after when Wi-Fi is on.
function Readwise:onAnnotationsModified()
    self:guarded(false, function() require("koboreadwise.sync_ui").send_soon(self, true) end)
end

function Readwise:onPageUpdate()
    self:guarded(false, function() require("koboreadwise.sync_ui").send_soon(self, false) end)
end

function Readwise:addToMainMenu(menu_items)
    menu_items.koboreadwise = {
        text = _("Readwise"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:menu() end,
    }
end

-- The Readwise submenu, built each time it opens: the entries of
-- menu.lua, then Update. A failure while building the first part is
-- logged and shown as an entry, and never takes Update away.
function Readwise:menu()
    local ok, items = xpcall(function()
        self.shared = share()
        return require("koboreadwise.menu").items(self)
    end, debug.traceback)
    if not ok then
        local message = tostring(items)
        logger.err("koboreadwise: building the menu failed:", message)
        items = { {
            text = _("The plugin failed to start (tap for details)"),
            keep_menu_open = true,
            separator = true,
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = T(_("The Readwise plugin failed to start. Update still works: a newer version may fix this.\n\n%1"), message),
                })
            end,
        } }
    end
    -- Update reads self.net when tapped.
    self.net = self.net or network()
    items[#items + 1] = require("koboreadwise.update_ui").menu_item(self)
    return items
end

return Readwise
