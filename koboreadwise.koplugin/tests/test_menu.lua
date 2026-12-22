--[[
Tools > Readwise (menu.lua and dialogs.lua) over the stand-ins of
tests/fake_koreader.lua, with the real settings, library, API client and
HTTPS client against the scripted server of tests/fake_https.lua.
]]

local T = require("helper")
local FakeHttps = require("fake_https")
local KO = require("fake_koreader")
local Settings = require("koboreadwise.settings")

local Menu, SyncUI = KO.load("menu", "sync_ui")
local UIManager = KO.UIManager
local ui = KO

local TOKEN = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcdefghijklmn"
local HOME = "/mnt/onboard"
local FOLDER = HOME .. "/Readwise"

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

-- A plugin instance in the file browser, with an empty library in a
-- folder of its own. opts: files (the device's files), token (already
-- stored), auth (Readwise's answer to the token check), wifi (false:
-- Wi-Fi does not come on), no_folder.
local function plugin(opts)
    opts = opts or {}
    KO.reset()
    local settings = Settings.new(KO.settings_store(), HOME)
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
        library = KO.temp_dir() .. "/library.json",
        fs = fake_fs(opts.files),
        net = web.net,
        online = function() return p.online == true end,
        current = function() return p end,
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
                UIManager:show(KO.InfoMessage:new{ text = failed.no_wifi })
            else
                fn()
            end
        end,
    }
    return p
end

-- The same with a book of the library open in the reader.
local BOOK = FOLDER .. "/Small tools.epub"
local function reading(record)
    local p = plugin()
    local store = assert(SyncUI.store(p))
    record = record or {}
    record.id = record.id or "doc1"
    record.file = record.file or BOOK
    record.title = record.title or "Small tools"
    assert(store:put(record))
    assert(store:put{ id = "doc2", file = FOLDER .. "/Other.epub", title = "Other", tags = { "work", "later-maybe" } })
    assert(store:save())
    p.ui = { document = { file = BOOK } }
    return p, store
end

local top, all_text = KO.top, KO.all_text

local function texts(items)
    local list = {}
    for i, item in ipairs(items) do
        list[i] = item.text or item.text_func()
    end
    return list
end

T.case("the menu in the file browser: Library, Sync, Highlights not placed, Settings; no message without a token file", function()
    local p = plugin()
    local items = Menu.items(p)
    T.same(texts(items), { "Library", "Sync", "Highlights not placed: none", "Settings" })
    T.falsy(items[3].enabled_func(), "nothing to show")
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
    T.eq(rows[3].text, "Types to download")
end)

T.case("Settings: the switch for the sync at sleep, on at first, and the last sync with its report", function()
    local p = plugin()
    local rows = Menu.settings(p)
    local switch, last = rows[4], rows[5]
    T.eq(switch.text, "Sync when the device goes to sleep")
    T.eq(switch.checked_func(), true)
    switch.callback()
    T.eq(switch.checked_func(), false)
    T.eq(p.shared.settings:get("sleep_sync"), false)
    switch.callback()
    T.eq(switch.checked_func(), true)
    T.eq(last.text_func(), "Last sync: never")
    T.eq(last.enabled_func(), false)
    p.shared.settings:set("last_sync", { tried = 1800000000, done = 1800000000, before_sleep = true, text = "Sync finished." })
    T.eq(last.text_func(), "Last sync: " .. os.date("%d %b %H:%M", 1800000000) .. ", before sleep")
    T.eq(last.enabled_func(), true)
    last.callback()
    T.eq(KO.top().text, "Sync finished.")
    p.shared.settings:set("last_sync", { tried = 1800000000, done = 1, text = "Stopped." })
    T.eq(last.text_func(), "Last sync: " .. os.date("%d %b %H:%M", 1800000000) .. ", not finished")
end)

T.case("Settings > Types: one check mark per type, videos off at first, a tap switches a type", function()
    local p = plugin()
    local types = Menu.types_menu(p)
    T.same(texts(types), { "Articles", "Emails", "Feed items", "PDFs", "EPUBs", "Tweets", "Videos" })
    local on = {}
    for i, item in ipairs(types) do on[i] = item.checked_func() end
    T.same(on, { true, true, true, true, true, true, false })
    types[7].callback()
    T.truthy(types[7].checked_func(), "videos on")
    T.falsy(p.shared.settings:skips("video"))
    types[1].callback()
    T.falsy(types[1].checked_func(), "articles off")
    T.same(p.shared.settings:get("skip"), { article = true })
    types[1].callback()
    T.same(p.shared.settings:get("skip"), {})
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
    T.eq(top().text, "Readwise has trouble of its own right now (HTTP 500 oops [token]). Try again later.")
    T.falsy(all_text():find(TOKEN, 1, true))

    p = plugin{ token = TOKEN, wifi = false }
    Menu.check_token(p)
    T.eq(#p.web.requests, 0)
    T.truthy(top().text:find("Wi-Fi did not connect", 1, true))
end)

T.case("Library in the file browser: the menu closes, then the folder is made and shown", function()
    local p = plugin()
    local order = {}
    p.ui.file_chooser.changeToPath = function(_, path) order[#order + 1] = "show " .. path end
    local item = Menu.items(p)[1]
    T.truthy(item.keep_menu_open, "the entry closes the menu itself, first")
    item.callback({ closeMenu = function() order[#order + 1] = "close menu" end })
    T.same(p.made, { FOLDER })
    T.same(order, { "close menu", "show " .. FOLDER })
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

T.case("with a book of the library open the menu has its Tags, Note, Archive and Move to Later", function()
    local p = reading{ tags = { "physics", "essay" } }
    T.same(texts(Menu.items(p)), { "Library", "Sync", "Tags: physics, essay", "Note", "Archive at the next sync",
        "Move to Later at the next sync", "Highlights not placed: none", "Settings" })
    p.online = true
    T.same({ unpack(texts(Menu.document_items(p)), 3) }, { "Archive in Reader now", "Move to Later in Reader now" })
    -- Another book, not from the library: no such entries.
    p.ui = { document = { file = "/mnt/onboard/Books/novel.epub" } }
    T.same(texts(Menu.items(p)), { "Library", "Sync", "Highlights not placed: none", "Settings" })
end)

T.case("Tags: known tags with check marks; a tap is kept as an edit, and taken back when it undoes itself", function()
    local p, store = reading{ tags = { "physics" } }
    local tags = Menu.tags_menu(p)
    T.same(texts(tags), { "later-maybe", "physics", "work", "New tag" })
    T.falsy(tags[1].checked_func())
    T.truthy(tags[2].checked_func())
    tags[3].callback()
    T.same(store:get("doc1").edits, { tags = { "physics", "work" } })
    T.same(store:get("doc1").tags, { "physics" }, "what Reader has stays as it was")
    T.truthy(tags[3].checked_func())
    T.eq(Menu.document_items(p)[1].text_func(), "Tags: physics, work")
    tags[2].callback()
    T.same(store:get("doc1").edits, { tags = { "work" } })
    -- Back to what Reader has: no edit left.
    tags[3].callback()
    tags[2].callback()
    T.eq(store:get("doc1").edits, nil)
    -- It is on disk: a fresh read of the library file has it.
    tags[1].callback()
    local codec = require("koboreadwise.jsoncodec")
    local f = assert(io.open(p.shared.library, "rb"))
    local saved = codec.decode(f:read("*a"))
    f:close()
    T.same(saved.records.doc1.edits.tags, { "later-maybe", "physics" })
end)

T.case("Tags > New tag: added to the document and to the list; commas and blanks are refused", function()
    local p, store = reading{ tags = {} }
    local tags = Menu.tags_menu(p)
    local redrawn = 0
    tags[#tags].callback({ updateItems = function() redrawn = redrawn + 1 end })
    local dialog = top()
    T.eq(dialog.title, "New tag")
    local save = dialog.buttons[1][2].callback
    dialog.typed = "a, b"
    save()
    T.truthy(top().text:find("without commas", 1, true))
    UIManager:close(top())
    dialog.typed = "   "
    save()
    UIManager:close(top())
    T.eq(store:get("doc1").edits, nil)
    dialog.typed = "  to cite "
    save()
    T.eq(#ui.shown, 0)
    T.same(store:get("doc1").edits, { tags = { "to cite" } })
    T.same(texts(tags), { "later-maybe", "work", "to cite", "New tag" })
    T.truthy(tags[3].checked_func())
    T.eq(redrawn, 1)
end)

T.case("Note: opens with the note as last edited, keeps a change as an edit, several lines", function()
    local p, store = reading{ note = "From Reader." }
    Menu.document_items(p)[2].callback()
    local dialog = top()
    T.eq(dialog.title, "Note on this document")
    T.eq(dialog.input, "From Reader.")
    T.truthy(dialog.allow_newline)
    dialog.typed = "From Reader.\nAnd from the Kobo."
    dialog.buttons[1][2].callback()
    T.eq(#ui.shown, 0)
    T.same(store:get("doc1").edits, { note = "From Reader.\nAnd from the Kobo." })
    T.eq(store:get("doc1").note, "From Reader.")
    -- Again: the edit shows; putting Reader's text back takes the edit away.
    Menu.edit_note(p)
    T.eq(top().input, "From Reader.\nAnd from the Kobo.")
    top().typed = "From Reader."
    top().buttons[1][2].callback()
    T.eq(store:get("doc1").edits, nil)
    -- Clearing a note is an edit too.
    Menu.edit_note(p)
    top().typed = ""
    top().buttons[1][2].callback()
    T.same(store:get("doc1").edits, { note = "" })
end)

T.case("Archive and Move to Later: one at a time, a second tap takes it back", function()
    local p, store = reading()
    local items = Menu.document_items(p)
    local archive, later = items[3], items[4]
    T.falsy(archive.checked_func())
    archive.callback()
    T.same(store:get("doc1").edits, { location = "archive" })
    T.truthy(archive.checked_func())
    T.falsy(later.checked_func())
    later.callback()
    T.same(store:get("doc1").edits, { location = "later" })
    T.falsy(archive.checked_func())
    later.callback()
    T.eq(store:get("doc1").edits, nil)
end)

T.case("every change of a document is saved first, then handed on to be sent", function()
    local p, store = reading{ tags = { "physics" } }
    local sent = {}
    local send_now = SyncUI.send_now
    SyncUI.send_now = function(plugin_, id)
        T.eq(plugin_, p)
        local codec = require("koboreadwise.jsoncodec")
        local f = assert(io.open(p.shared.library, "rb"))
        sent[#sent + 1] = { id = id, edits = codec.decode(f:read("*a")).records.doc1.edits }
        f:close()
    end
    Menu.tags_menu(p)[3].callback()
    Menu.document_items(p)[3].callback()
    Menu.edit_note(p)
    top().typed = "A thought."
    top().buttons[1][2].callback()
    SyncUI.send_now = send_now
    T.same(sent, {
        { id = "doc1", edits = { tags = { "physics", "work" } } },
        { id = "doc1", edits = { tags = { "physics", "work" }, location = "archive" } },
        { id = "doc1", edits = { tags = { "physics", "work" }, location = "archive", note = "A thought." } },
    })
end)

T.case("Highlights not placed: counted in the menu, listed by document with the reason", function()
    local p, store = reading{
        highlights = {
            h1 = { text = "A passage Reader has.", state = "unplaced", reason = "not_found" },
            h2 = { text = "Placed fine.", state = "placed" },
            h3 = { text = "Waiting.", state = "pending" },
        },
        rejected = { ["2026-12-18 10:00:00|a|b"] = { text = "Words made here.", reason = "Could not find it" } },
    }
    local text, count = Menu.stray_highlights(store)
    T.eq(count, 2)
    T.truthy(text:find("Small tools\n", 1, true))
    T.truthy(text:find("From Reader, not found in the text:\nA passage Reader has.", 1, true))
    T.truthy(text:find("Made here, Reader did not take it (Could not find it):\nWords made here.", 1, true))
    T.falsy(text:find("Placed fine", 1, true))
    T.falsy(text:find("Waiting", 1, true))
    T.falsy(text:find("Other", 1, true), "a document without any is not named")
    local items = Menu.items(p)
    local entry = items[#items - 1]
    T.eq(entry.text_func(), "Highlights not placed: 2")
    T.truthy(entry.enabled_func())
    entry.callback()
    T.eq(top().kind, "TextViewer")
    T.eq(top().text, text)
end)

T.case("Sync from the menu: the menu closes, a token file is taken first, then the sync screen starts", function()
    local p = plugin{ files = { [HOME .. "/readwise-token.txt"] = TOKEN } }
    local order = {}
    local run = SyncUI.run
    SyncUI.run = function(pl)
        order[#order + 1] = "run with token " .. tostring(pl.shared.settings:has_token())
    end
    Menu.items(plugin())[2].callback({ closeMenu = function() order[#order + 1] = "close menu" end })
    Menu.sync(p)
    SyncUI.run = run
    T.same(order, { "close menu", "run with token false", "run with token true" })
end)

T.case("Save to Readwise: the link waits in the library, once, and the menu lists what waits", function()
    local p = plugin()
    T.eq(Menu.save_link(p, "https://example.org/essay?x=1#part"), true)
    T.truthy(all_text():find("Saved for Readwise. It goes to Reader at the next Sync.", 1, true))
    local store = assert(SyncUI.store(p))
    T.same(store:links(), { "https://example.org/essay?x=1#part" })
    ui.shown = {}
    T.eq(Menu.save_link(p, "https://example.org/essay?x=1#part"), false)
    T.truthy(all_text():find("already waits", 1, true))
    T.eq(Menu.save_link(p, "http://example.org/two"), true)
    T.eq(#store:links(), 2)
    local items = Menu.items(p)
    T.same(texts(items), { "Library", "Sync", "Highlights not placed: none", "Links to save at the next Sync: 2", "Settings" })
    ui.shown = {}
    items[4].callback()
    T.eq(top().text, "https://example.org/essay?x=1#part\n\nhttp://example.org/two")
end)

T.case("Save to Readwise: only links to the web", function()
    local p = plugin()
    for _, url in ipairs({ "mailto:someone@example.org", "ftp://example.org/file", "chapter2.xhtml#note", "https://", "", "https://exa mple.org" }) do
        ui.shown = {}
        T.eq(Menu.save_link(p, url), false, url)
        T.truthy(all_text():find("Only links to the web", 1, true), url)
    end
    T.eq(Menu.save_link(p, nil), false)
    T.same(assert(SyncUI.store(p)):links(), {})
    T.eq(Menu.is_web_link("HTTPS://Example.org/A"), true)
end)

T.case("a book that is no longer synced only offers its note", function()
    local p = reading{ detached = true, note = "thoughts" }
    local items = Menu.document_items(p)
    T.same(texts(items), { "Note" })
    items[1].callback()
    T.eq(top().typed, "thoughts")
end)
