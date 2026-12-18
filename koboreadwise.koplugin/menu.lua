--[[
Tools > Readwise, apart from Update (main.lua adds that entry itself, so
it stays when anything here fails).

`plugin` is the plugin instance: plugin.ui is KOReader's file browser or
reader, plugin.shared holds what the file browser's instance and the
reader's share:
  settings  koboreadwise.settings
  home      the top folder of the device's storage
  fs        mode, read, remove (Store.real_fs)
  net       { socket, ssl } for the HTTPS client
  make_dir  function(path): true, or nil and why
  wifi      function(text, fn, failed): runs fn once Wi-Fi is connected
            (UpdateUI.when_connected)

The access token is a secret: no text made here holds it.
]]

local T = require("ffi/util").template
local _ = require("gettext")

local Api = require("koboreadwise.api")
local Dialogs = require("koboreadwise.dialogs")
local Settings = require("koboreadwise.settings")

local Menu = {}

-- Seconds one question to Readwise may take from the menu.
Menu.DEADLINE = 30

-- The Reader API for this plugin's settings, or nil and why.
function Menu.api(plugin)
    local settings = plugin.shared.settings
    return Api.new{
        net = plugin.shared.net,
        https = plugin.shared.https,
        token = function() return settings:get("token") end,
        base = settings:get("api_base"),
        cafile = settings:get("cafile"),
        deadline = Menu.DEADLINE,
    }
end

-- What to say after a call to Readwise failed (an Api result).
function Menu.failure_text(r)
    if r.kind == "token" then
        return _("Readwise did not accept the access token. Copy it again from readwise.io/access_token.")
    end
    return T(_("Readwise could not be asked: %1"), r.error or r.kind)
end

-- Where the owner can put the token file over USB: the top of the
-- device's storage and the Readwise folder.
function Menu.token_files(plugin)
    local shared = plugin.shared
    local paths = { shared.home .. "/" .. Settings.TOKEN_FILE }
    local in_folder = shared.settings:get("folder") .. "/" .. Settings.TOKEN_FILE
    if in_folder ~= paths[1] then
        paths[2] = in_folder
    end
    return paths
end

--[[
Takes the access token from a token file when there is one (see the
README), and says what happened. Returns true when a token was stored.
Silent when there is no file.
]]
function Menu.take_token_file(plugin)
    local shared = plugin.shared
    for __, path in ipairs(Menu.token_files(plugin)) do
        if shared.fs.mode(path) == "file" then
            local taken, note = shared.settings:take_token_file(path, shared.fs)
            if taken and note then
                Dialogs.tell(T(_("The access token was read from %1 and stored, but that file could not be deleted. Delete it yourself, so the token does not stay readable there."), path))
            elseif taken then
                Dialogs.tell(T(_("The access token was read from %1 and stored. The file was deleted."), Settings.TOKEN_FILE))
            else
                Dialogs.tell(T(_("%1 was not used: %2.\n\nIt should hold the access token from readwise.io/access_token and nothing else."), path, note))
            end
            return taken
        end
    end
    return false
end

-- Opens the Readwise folder in the file browser. An open book is closed
-- first, as with KOReader's own file browser button.
function Menu.open_library(plugin)
    local folder = plugin.shared.settings:get("folder")
    local made, why = plugin.shared.make_dir(folder)
    if not made then
        Dialogs.tell(T(_("The Readwise folder %1 could not be made: %2"), folder, tostring(why)))
        return
    end
    local ui = plugin.ui
    if ui.file_chooser then
        ui.file_chooser:changeToPath(folder)
        return
    end
    ui:onClose()
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance.file_chooser:changeToPath(folder)
    else
        FileManager:showFiles(folder)
    end
end

-- Asks for the access token typed on the device.
function Menu.edit_token(plugin, touchmenu)
    local settings = plugin.shared.settings
    Dialogs.ask_text{
        title = _("Readwise access token"),
        description = T(_("Copy it from readwise.io/access_token.\n\nEasier from a computer: save it in a text file named %1 at the top of the e-reader's drive. The plugin reads the file when the Readwise menu opens, and deletes it."), Settings.TOKEN_FILE),
        hint = settings:has_token() and _("a token is set; type a new one to replace it") or _("access token"),
        save = function(text)
            local ok = settings:set("token", text)
            if not ok then
                return nil, _("That is not a Readwise access token: it is one word of letters and digits, without spaces.")
            end
            if touchmenu then
                touchmenu:updateItems()
            end
            return true
        end,
    }
end

-- Asks Readwise whether the stored token is good, and says so.
function Menu.check_token(plugin)
    local shared = plugin.shared
    shared.wifi(_("Waiting for Wi-Fi to check the access token…"), function()
        local done = Dialogs.busy(_("Asking Readwise…"))
        local api, why = Menu.api(plugin)
        local r = api and api:check_token() or { ok = false, kind = "bug", error = why }
        done()
        if r.ok then
            Dialogs.tell(_("Readwise accepted the access token."))
        else
            Dialogs.tell(Menu.failure_text(r))
        end
    end, {
        no_wifi = _("Wi-Fi did not connect, so the access token could not be checked. Check Wi-Fi and try again."),
        busy = _("Wi-Fi is still connecting from an earlier request. Try again in a moment."),
    })
end

function Menu.settings(plugin)
    local settings = plugin.shared.settings
    return {
        {
            text_func = function()
                return settings:has_token() and _("Access token: set") or _("Access token: not set")
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                Menu.edit_token(plugin, touchmenu)
            end,
        },
        {
            text = _("Check the access token"),
            keep_menu_open = true,
            enabled_func = function()
                return settings:has_token()
            end,
            callback = function()
                Menu.check_token(plugin)
            end,
        },
    }
end

-- The entries of the Readwise menu, built each time it opens. That is
-- also when a token file is looked for.
function Menu.items(plugin)
    Menu.take_token_file(plugin)
    return {
        {
            text = _("Library"),
            callback = function()
                Menu.open_library(plugin)
            end,
        },
        {
            text = _("Settings"),
            sub_item_table_func = function()
                return Menu.settings(plugin)
            end,
            separator = true,
        },
    }
end

return Menu
