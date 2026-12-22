--[[
Tools > Readwise, apart from Update (main.lua adds that entry itself, so
it stays when anything here fails).

`plugin` is the plugin instance: plugin.ui is KOReader's file browser or
reader, plugin.shared holds what the file browser's instance and the
reader's share:
  settings  koboreadwise.settings
  home      the top folder of the device's storage
  library   the path of the library file (store.lua)
  fs        mode, read, remove, rename (Store.real_fs)
  net       { socket, ssl } for the HTTPS client
  make_dir  function(path): true, or nil and why
  wifi      function(text, fn, failed): runs fn once Wi-Fi is connected
            (UpdateUI.when_connected)
  online    function(): true while Wi-Fi is on and connected
  current   function(): the newest plugin instance, or nil

What the owner changes for the open document (tags, note, Archive, Move
to Later) is kept in its record as `edits`, so all of it works offline. It
is sent at once when Wi-Fi is on, else by the next sync.

The access token is a secret: no text made here holds it.
]]

local T = require("ffi/util").template
local _ = require("gettext")

local Dialogs = require("koboreadwise.dialogs")
local Settings = require("koboreadwise.settings")
local SyncUI = require("koboreadwise.sync_ui")

local Menu = {}

-- The types of documents, as Settings > Types names them.
Menu.TYPE_NAMES = {
    article = _("Articles"),
    email = _("Emails"),
    rss = _("Feed items"),
    pdf = _("PDFs"),
    epub = _("EPUBs"),
    tweet = _("Tweets"),
    video = _("Videos"),
}

-- A menu entry that closes the menu before it acts: the action shows
-- its own screens, or leaves the book the menu belongs to.
local function closing(action)
    return function(touchmenu)
        if touchmenu and touchmenu.closeMenu then
            touchmenu:closeMenu()
        end
        action()
    end
end

-- The token.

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
    plugin.shared.wifi(_("Waiting for Wi-Fi to check the access token…"), function()
        local done = Dialogs.busy(_("Asking Readwise…"))
        local api, why = SyncUI.api(plugin)
        local r = api and api:check_token() or { ok = false, kind = "bug", error = why }
        done()
        if r.ok then
            Dialogs.tell(_("Readwise accepted the access token."))
        else
            Dialogs.tell(SyncUI.failure_text(r))
        end
    end, {
        no_wifi = _("Wi-Fi did not connect, so the access token could not be checked. Check Wi-Fi and try again."),
        busy = _("Wi-Fi is still connecting from an earlier request. Try again in a moment."),
    })
end

-- Library and Sync.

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

-- Sync, from the menu or a gesture. A token file is looked for first.
function Menu.sync(plugin)
    Menu.take_token_file(plugin)
    SyncUI.run(plugin)
end

-- The open document.

-- The record of the open book and the library, or nil when no book of
-- the library is open.
function Menu.open_record(plugin)
    return SyncUI.open_record(plugin)
end

local function same_list(a, b)
    if #a ~= #b then
        return false
    end
    for i = 1, #a do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

--[[
Keeps what the owner changed for a document until Reader has it. key is
"tags" (a list of names), "note" or "location" ("archive", "later"); nil,
or the value Reader already has, takes the edit back. Says so when the
library cannot be written, and returns whether it was.
]]
function Menu.set_edit(plugin, store, record, key, value)
    if key == "tags" and value then
        table.sort(value)
        local known = { unpack(record.tags or {}) }
        table.sort(known)
        if same_list(value, known) then
            value = nil
        end
    elseif key == "note" and (value or "") == (record.note or "") then
        value = nil
    end
    local edits = record.edits or {}
    edits[key] = value
    record.edits = next(edits) and edits or nil
    store:put(record)
    local saved, why = store:save()
    if saved then
        SyncUI.send_now(plugin, record.id)
    else
        Dialogs.tell(T(_("The change could not be saved: %1"), tostring(why)))
    end
    return saved
end

-- The document's tags as the owner last left them.
function Menu.tags_of(record)
    return record.edits and record.edits.tags or record.tags or {}
end

-- Every tag on a document of the library, sorted.
function Menu.known_tags(store)
    local set, list = {}, {}
    for __, record in store:each() do
        for ___, tags in ipairs({ record.tags or {}, record.edits and record.edits.tags or {} }) do
            for ____, tag in ipairs(tags) do
                if not set[tag] then
                    set[tag] = true
                    list[#list + 1] = tag
                end
            end
        end
    end
    table.sort(list)
    return list
end

-- The tags of the open document as a menu: one entry per known tag, with
-- a check mark when the document has it, and New tag.
function Menu.tags_menu(plugin)
    local items = {}
    local function toggle(tag, on)
        local record, store = Menu.open_record(plugin)
        if not record then
            return
        end
        local tags = {}
        for __, t in ipairs(Menu.tags_of(record)) do
            if t ~= tag then
                tags[#tags + 1] = t
            end
        end
        if on then
            tags[#tags + 1] = tag
        end
        Menu.set_edit(plugin, store, record, "tags", tags)
    end
    local function has(tag)
        local record = Menu.open_record(plugin)
        for __, t in ipairs(record and Menu.tags_of(record) or {}) do
            if t == tag then
                return true
            end
        end
        return false
    end
    local function tag_item(tag)
        return {
            text = tag,
            checked_func = function() return has(tag) end,
            callback = function() toggle(tag, not has(tag)) end,
        }
    end
    local __, store = Menu.open_record(plugin)
    for ___, tag in ipairs(store and Menu.known_tags(store) or {}) do
        items[#items + 1] = tag_item(tag)
    end
    items[#items + 1] = {
        text = _("New tag"),
        keep_menu_open = true,
        callback = function(touchmenu)
            Dialogs.ask_text{
                title = _("New tag"),
                hint = _("tag"),
                save = function(text)
                    local tag = text:gsub("^%s+", ""):gsub("%s+$", "")
                    if tag == "" or tag:find("[%c,]") then
                        return nil, _("A tag is a short text without commas.")
                    end
                    if not has(tag) then
                        toggle(tag, true)
                        -- Before New tag, which stays last.
                        table.insert(items, #items, tag_item(tag))
                    end
                    if touchmenu then
                        touchmenu:updateItems()
                    end
                    return true
                end,
            }
        end,
    }
    return items
end

-- The note of the open document, to read and change.
function Menu.edit_note(plugin)
    local record, store = Menu.open_record(plugin)
    if not record then
        return
    end
    local note = record.note or ""
    if record.edits and record.edits.note ~= nil then
        note = record.edits.note
    end
    Dialogs.ask_text{
        title = _("Note on this document"),
        text = note,
        multiline = true,
        save = function(text)
            return Menu.set_edit(plugin, store, record, "note", text) or nil
        end,
    }
end

-- The entries for the open document, none when it is not one of the
-- library's. One that is no longer synced (record.detached) only has its
-- note.
function Menu.document_items(plugin)
    local open = Menu.open_record(plugin)
    if not open then
        return {}
    end
    local note_item = {
        text = _("Note"),
        keep_menu_open = true,
        callback = function() Menu.edit_note(plugin) end,
    }
    if open.detached then
        note_item.separator = true
        return { note_item }
    end
    local function location_item(now, later, value)
        local function chosen()
            local record = Menu.open_record(plugin)
            return record ~= nil and record.edits ~= nil and record.edits.location == value
        end
        return {
            text_func = function() return plugin.shared.online() and now or later end,
            checked_func = chosen,
            callback = function()
                local record, store = Menu.open_record(plugin)
                if record then
                    Menu.set_edit(plugin, store, record, "location", not chosen() and value or nil)
                end
            end,
        }
    end
    local later = location_item(_("Move to Later in Reader now"), _("Move to Later at the next sync"), "later")
    later.separator = true
    return {
        {
            text_func = function()
                local record = Menu.open_record(plugin)
                local tags = record and Menu.tags_of(record) or {}
                if #tags == 0 then
                    return _("Tags: none")
                end
                return T(_("Tags: %1"), table.concat(tags, ", "))
            end,
            sub_item_table_func = function() return Menu.tags_menu(plugin) end,
        },
        note_item,
        location_item(_("Archive in Reader now"), _("Archive at the next sync"), "archive"),
        later,
    }
end

-- Highlights that need a look.

--[[
The highlights that are not where they should be, as text, and how many:
those from Reader that were not found in a book, and those made on the
device that Reader did not take.
]]
function Menu.stray_highlights(store)
    local Sync = require("koboreadwise.sync")
    local lines, count = {}, 0
    for __, record in store:each() do
        local own = {}
        for ___, entry in pairs(record.highlights or {}) do
            if entry.state == "unplaced" then
                own[#own + 1] = T(_("From Reader, %1:\n%2"), Sync.UNPLACED[entry.reason] or tostring(entry.reason),
                    tostring(entry.text))
            end
        end
        for ___, refused in pairs(record.rejected or {}) do
            own[#own + 1] = T(_("Made here, Reader did not take it (%1):\n%2"), tostring(refused.reason),
                tostring(refused.text))
        end
        if #own > 0 then
            table.sort(own)
            count = count + #own
            lines[#lines + 1] = tostring(record.title or record.id)
            for ___, line in ipairs(own) do
                lines[#lines + 1] = "• " .. line
            end
            lines[#lines + 1] = ""
        end
    end
    return table.concat(lines, "\n"), count
end

-- Settings.

function Menu.types_menu(plugin)
    local settings = plugin.shared.settings
    local items = {}
    for __, category in ipairs(Settings.CATEGORIES) do
        items[#items + 1] = {
            text = Menu.TYPE_NAMES[category] or category,
            checked_func = function() return not settings:skips(category) end,
            callback = function()
                local skip = settings:get("skip")
                skip[category] = not skip[category] or nil
                settings:set("skip", skip)
            end,
        }
    end
    return items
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
        {
            text = _("Types to download"),
            sub_item_table_func = function() return Menu.types_menu(plugin) end,
        },
        {
            text = _("Sync when the device goes to sleep"),
            checked_func = function() return settings:get("sleep_sync") end,
            callback = function() settings:set("sleep_sync", not settings:get("sleep_sync")) end,
        },
        {
            text_func = function() return SyncUI.last_line(settings) end,
            enabled_func = function() return settings:get("last_sync").text ~= nil end,
            keep_menu_open = true,
            callback = function()
                Dialogs.show_text(_("Last sync"), settings:get("last_sync").text)
            end,
        },
    }
end

-- A link to the web, as KOReader gives one from a book.
function Menu.is_web_link(url)
    return type(url) == "string" and url:match("^[hH][tT][tT][pP][sS]?://[^%s]+$") ~= nil
end

--[[
The owner tapped a link in a book and chose Save to Readwise: the link
waits in the library and the next Sync sends it (Sync's send_links), so it
works without Wi-Fi like everything else. Says what happened.
]]
function Menu.save_link(plugin, url)
    local store, err = SyncUI.store(plugin)
    if not store then
        Dialogs.tell(T(_("The link was not saved: %1"), tostring(err)))
        return false
    end
    if not Menu.is_web_link(url) then
        Dialogs.tell(_("Only links to the web (http or https) can be saved to Readwise."))
        return false
    end
    if not store:add_link(url) then
        Dialogs.notice(_("This link already waits for the next Sync."))
        return false
    end
    local saved, save_err = store:save()
    if not saved then
        store:remove_link(url)
        Dialogs.tell(T(_("The link was not saved: %1"), tostring(save_err)))
        return false
    end
    Dialogs.notice(_("Saved for Readwise. It goes to Reader at the next Sync."))
    return true
end

-- The entries of the Readwise menu, built each time it opens. That is
-- also when a token file is looked for.
function Menu.items(plugin)
    Menu.take_token_file(plugin)
    local items = {
        {
            text = _("Library"),
            keep_menu_open = true,
            callback = closing(function() Menu.open_library(plugin) end),
        },
        {
            text = _("Sync"),
            keep_menu_open = true,
            callback = closing(function() Menu.sync(plugin) end),
            separator = true,
        },
    }
    for __, item in ipairs(Menu.document_items(plugin)) do
        items[#items + 1] = item
    end
    local function strays()
        local store = SyncUI.store(plugin)
        if not store then
            return "", 0
        end
        return Menu.stray_highlights(store)
    end
    items[#items + 1] = {
        text_func = function()
            local __, count = strays()
            return count == 0 and _("Highlights not placed: none") or T(_("Highlights not placed: %1"), count)
        end,
        enabled_func = function()
            local __, count = strays()
            return count > 0
        end,
        keep_menu_open = true,
        callback = function()
            Dialogs.show_text(_("Highlights not placed"), (strays()))
        end,
    }
    -- Only there while links wait.
    local store = SyncUI.store(plugin)
    if store and #store:links() > 0 then
        items[#items + 1] = {
            text = T(_("Links to save at the next Sync: %1"), #store:links()),
            keep_menu_open = true,
            callback = function()
                Dialogs.show_text(_("Links to save at the next Sync"), table.concat(store:links(), "\n\n"))
            end,
        }
    end
    items[#items + 1] = {
        text = _("Settings"),
        sub_item_table_func = function() return Menu.settings(plugin) end,
        separator = true,
    }
    return items
end

return Menu
