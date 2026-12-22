-- With Wi-Fi on, what the owner changes in a document reaches Reader soon
-- after, in the real KOReader: tags and note from the menu, a highlight, a
-- changed note (KOReader tells nobody about that one), a deleted highlight,
-- Archive. Without Wi-Fi nothing is asked for. Nothing is sent twice.
-- bench: server=basic timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Device = require("device")
local Event = require("ui/event")
local Menu = require("koboreadwise.menu")
local SyncUI = require("koboreadwise.sync_ui")

L.setup()
B.eq(L.sync("1-first").taken.documents, 4)
local ui = L.open("doc_small_tools")
local function plugin() return B.plugin("koboreadwise") end

-- Waits longer than a change needs to be sent; how many requests came.
local function requests_after_a_while()
    B.control("DELETE", "/__log")
    B.sleep(SyncUI.UNTOUCHED * 2 + 1)
    local _, log = L.reader()
    return #log
end
local function wait_reader(check, what)
    B.wait(function() return check((L.reader())) end, 20, what)
end

-- Offline: kept, nothing asked.
local items = Menu.document_items(plugin())
B.eq(L.texts(items), "Tags: Unix tools, programming | Note | Archive at the next sync | Move to Later at the next sync")
Menu.edit_note(plugin())
B.sleep(0.2)
L.fill_dialog("Written offline")
B.eq(requests_after_a_while(), 0, "no request without Wi-Fi")
B.eq(L.record("doc_small_tools").edits.note, "Written offline")

-- Wi-Fi comes on and a page is turned: the note goes.
L.online = true
ui:handleEvent(Event:new("GotoViewRel", 1))
wait_reader(function(docs) return docs.doc_small_tools.notes == "Written offline" end, "the note written offline")
B.eq(L.record("doc_small_tools").edits, nil)
B.eq(requests_after_a_while(), 0, "sent once")

-- A tag in the real menu: sent when the menu is closed.
B.eq(L.texts(Menu.document_items(plugin())):match("Archive.*"), "Archive in Reader now | Move to Later in Reader now")
local tab, entry = L.find_entry(ui.menu)
ui.menu:onShowMenu(tab)
B.sleep(0.3)
local touchmenu = ui.menu.menu_container[1]
touchmenu:onMenuSelect(entry)
B.sleep(0.2)
touchmenu:onMenuSelect(L.menu_item(touchmenu.item_table, "Tags: Unix tools, programming"))
B.sleep(0.2)
touchmenu:onMenuSelect(L.menu_item(touchmenu.item_table, "programming"))
B.sleep(3)
B.eq(L.tag_names((L.reader()).doc_small_tools), "Unix tools, programming", "not while the menu is open")
touchmenu:closeMenu()
wait_reader(function(docs) return L.tag_names(docs.doc_small_tools) == "Unix tools" end, "the tag taken off")
B.wait(function() return L.top_text() == "Sent to Readwise." end, 5, "the owner is told")
B.screenshot("sent")
B.close_dialogs()

-- A highlight, then its note, then the highlight taken away.
local item = L.owner_highlight(ui, "A default is a decision you make once for everyone.")
-- While the screen is touched, by a pen for one, nothing stops it.
B.control("DELETE", "/__log")
for _ = 1, 10 do
    Device.input:eventAdjustHook({ type = 0, code = 0, value = 0, time = { sec = 0, usec = 0 } })
    B.sleep(1)
end
local _, log = L.reader()
B.eq(#log, 0, "not while the pen writes")
B.wait(function() return item.rw_id end, 20, "the highlight in Reader")
local id = item.rw_id
B.eq((L.reader())[id].content, "A default is a decision you make once for everyone.")
B.eq(L.top(), ui, "nothing is shown for it")
B.check(B.sidecar_data(L.record("doc_small_tools").file).annotations, "and it is in the sidecar")
B.eq(requests_after_a_while(), 0, "sent once")
item.note = "Changed without an event"
ui:handleEvent(Event:new("GotoViewRel", 1))
wait_reader(function(docs) return docs[id].notes == "Changed without an event" end, "the changed note")
for i, a in ipairs(ui.annotation.annotations) do
    if a == item then
        ui.bookmark:removeItemByIndex(i)
        break
    end
end
wait_reader(function(docs) return docs[id] == nil end, "the deleted highlight")
B.eq(requests_after_a_while(), 0, "sent once")

-- Reader is down: it waits, and pages can be turned without a try each.
B.control("POST", "/__config", { fail = { { path = "/api/v3/", method = "GET", status = 503, count = 1 } } })
item = L.owner_highlight(ui, "Write the help text first.")
B.sleep(SyncUI.UNTOUCHED * 2 + 1)
B.eq(item.rw_id, nil)
ui:handleEvent(Event:new("GotoViewRel", -1))
B.eq(requests_after_a_while(), 0, "left alone for a while")

-- Archive, asked for in the menu, is tried all the same and takes the
-- waiting highlight along. The open book stays until a sync.
L.menu_item(Menu.document_items(plugin()), "Archive in Reader now").callback()
wait_reader(function(docs) return docs.doc_small_tools.location == "archive" end, "archived")
B.sleep(0.5)
B.check(item.rw_id, "the highlight went along")
local file = L.record("doc_small_tools").file
B.check(L.exists(file), "still here")
B.close()
local r = L.sync("2-after")
B.eq(r.removed, 1)
B.eq(L.exists(file), false)
B.eq(r.sent.highlights + r.sent.edits + r.sent.moved, 0, "nothing was left to send")
