-- The plugin in the real KOReader: it loads in the file browser and in the
-- reader, Tools holds the Readwise menu, a token file is taken, the token
-- check goes to the stand-in over verified TLS, Library shows the folder,
-- and Update stays in the menu when the rest fails to build.
-- bench: server=empty timeout=120
local B = ...
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")

local function texts(items)
    local out = {}
    for i, item in ipairs(items) do
        out[i] = item.text or item.text_func()
    end
    return table.concat(out, " | ")
end

-- The text of the message on top of the screen.
local function top_text()
    local top = UIManager._window_stack[#UIManager._window_stack]
    return top and top.widget and top.widget.text or ""
end

-- The tab of a KOReader main menu that holds the Readwise entry.
local function find_entry(menu)
    if not menu.tab_item_table then
        menu:setUpdateItemTable()
    end
    for tab_index, tab in ipairs(menu.tab_item_table) do
        for _, item in ipairs(tab) do
            if item.text == "Readwise" then
                return tab_index, item, tab
            end
        end
    end
end

local fm = B.fm()
local p = B.plugin("koboreadwise")
B.check(p, "the plugin loaded in the file browser")

-- Tools > Readwise in the file browser's real menu.
local tab_index, entry, tab = find_entry(fm.menu)
B.check(entry, "the file browser's menu has a Readwise entry")
B.fact("fm_tab_icon", tab.icon)
B.eq(tab.icon, "appbar.tools", "it sits in the Tools tab")
B.eq(tab[1].text, "Readwise", "as its first entry")
B.eq(texts(entry.sub_item_table_func()), "Library | Sync | Highlights not placed: none | Settings | Update", "the menu's entries")
B.eq(#UIManager._window_stack, 1, "nothing is said without a token file")

-- The menu on screen.
fm.menu:onShowMenu(tab_index)
B.sleep(0.3)
local touchmenu = fm.menu.menu_container[1]
touchmenu:onMenuSelect(entry)
B.sleep(0.3)
B.screenshot("readwise-menu")
fm.menu:onCloseFileManagerMenu()
B.sleep(0.2)

-- A token file at the top of the storage.
local token_file = B.docs .. "/readwise-token.txt"
B.write_file(token_file, B.token .. "\n")
entry.sub_item_table_func()
B.eq(p.shared.settings:get("token"), B.token, "the token was taken from the file")
B.check(lfs.attributes(token_file, "mode") == nil, "the token file was deleted")
B.check(top_text():find("was read from readwise-token.txt and stored", 1, true), "said so: " .. top_text())
B.check(not top_text():find(B.token, 1, true), "the message does not hold the token")
B.dismiss_popups()

-- It is on disk, in KOReader's settings folder.
local stored = B.read_file(require("datastorage"):getSettingsDir() .. "/koboreadwise.lua")
B.check(stored and stored:find(B.token, 1, true), "the token is in the plugin's settings file")

-- The token check, against the stand-in.
local Menu = require("koboreadwise.menu")
assert(p.shared.settings:set("api_base", B.server))
assert(p.shared.settings:set("cafile", B.cafile))
Menu.check_token(p)
B.eq(top_text(), "Readwise accepted the access token.")
B.dismiss_popups()
assert(p.shared.settings:set("token", "not-the-token"))
Menu.check_token(p)
B.check(top_text():find("did not accept the access token", 1, true), "a wrong token is refused: " .. top_text())
B.dismiss_popups()
-- Without the stand-in's CA the certificate is refused, and nothing is sent.
assert(p.shared.settings:set("cafile", nil))
Menu.check_token(p)
B.fact("untrusted_certificate_text", top_text())
B.check(top_text():find("Readwise could not be reached", 1, true), "an untrusted certificate is refused: " .. top_text())
B.dismiss_popups()
assert(p.shared.settings:set("cafile", B.cafile))
assert(p.shared.settings:set("token", B.token))
local auth = 0
local _, log = B.control("GET", "/__log")
for _, r in ipairs(log) do
    if tostring(r.path):find("/api/v2/auth", 1, true) then
        auth = auth + 1
    end
end
B.eq(auth, 2, "the stand-in saw two token checks")

-- Library in the file browser.
-- (Real paths: the file browser shows where a linked folder really is.)
local realpath = require("ffi/util").realpath
local folder = realpath(B.docs) .. "/Readwise"
B.check(lfs.attributes(folder, "mode") == nil, "no Readwise folder yet")
Menu.items(p)[1].callback()
B.eq(lfs.attributes(folder, "mode"), "directory", "Library made the folder")
B.eq(fm.file_chooser.path, folder, "and the file browser shows it")
B.screenshot("library")

-- In the reader: another instance, the same shared settings.
local html = B.docs .. "/hello.html"
B.write_file(html, "<html><body><h1>Hello</h1><p>Hello from the bench.</p></body></html>")
local ui = B.open(html)
local p2 = B.plugin("koboreadwise")
B.check(p2 and p2 ~= p, "the reader has its own instance")
local _, reader_entry, reader_tab = find_entry(ui.menu)
B.check(reader_entry, "the reader's menu has a Readwise entry")
B.eq(reader_tab.icon, "appbar.tools", "in the Tools tab")
B.eq(reader_tab[1].text, "Readwise", "as its first entry")
B.eq(texts(reader_entry.sub_item_table_func()), "Library | Sync | Highlights not placed: none | Settings | Update")
B.check(p2.shared == p.shared, "both instances share one settings object")
B.eq(p2.shared.settings:get("token"), B.token)

-- Update stays when the rest fails to build.
local real_items = Menu.items
Menu.items = function() error("boom") end
local broken = reader_entry.sub_item_table_func()
Menu.items = real_items
B.eq(texts(broken), "The plugin failed to start (tap for details) | Update")
broken[1].callback()
B.check(top_text():find("boom", 1, true), "the failure is shown: " .. top_text():sub(1, 200))
B.dismiss_popups()

-- Library from the open book, tapped in the real menu: the menu closes,
-- the book closes and the folder shows.
local ReaderUI = require("apps/reader/readerui")
local FileManager = require("apps/filemanager/filemanager")
local reader_tab_index, entry_again = find_entry(ui.menu)
ui.menu:onShowMenu(reader_tab_index)
B.sleep(0.3)
local reader_menu = ui.menu.menu_container[1]
reader_menu:onMenuSelect(entry_again)
B.sleep(0.2)
B.screenshot("readwise-menu-in-book")
local library_item
for _, item in ipairs(reader_menu.item_table) do
    if item.text == "Library" then
        library_item = item
    end
end
B.check(library_item, "the open submenu has Library")
reader_menu:onMenuSelect(library_item)
B.wait(function() return ReaderUI.instance == nil and FileManager.instance end, 20, "the file browser")
B.sleep(0.3)
B.eq(FileManager.instance.file_chooser.path, folder, "the file browser shows the Readwise folder")
B.check(B.sidecar_file(html), "the book's sidecar was written on the way out")
