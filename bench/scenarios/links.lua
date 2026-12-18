-- Save to Readwise on a link, end to end in the real KOReader: a link of
-- a downloaded article is tapped, KOReader's link dialog has the button,
-- the link waits in the library (no network is asked), the menu lists it,
-- and the next Sync sends it to Reader, whose new document comes down in
-- that same sync. A link saved twice waits once; one Reader already has
-- is not made a second document.
-- bench: server=basic timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Event = require("ui/event")
local UIManager = require("ui/uimanager")

local LINK = "https://en.wikipedia.org/wiki/Douglas_McIlroy"

L.setup()
local r = L.sync("1-first")
B.eq(L.problems(r), "", "first sync: nothing to look at")
B.control("DELETE", "/__log")

-- The link as the built book has it, on whichever page it is.
local ui = L.open("doc_small_tools")
local found
for page = 1, ui.document:getPageCount() do
    ui:handleEvent(Event:new("GotoPage", page))
    B.sleep(0.2)
    for _, link in ipairs(ui.document:getPageLinks() or {}) do
        if link.uri == LINK then found = link end
    end
    if found then break end
end
B.check(found, "the book has the article's link to the web as it was")

-- Tapping it: KOReader's dialog for a link to the web, with our button.
local function button(text)
    local dialog = ui.link.external_link_dialog
    for _, row in ipairs(dialog and dialog.buttons or {}) do
        for _, b in ipairs(row) do
            if b.text == text then return b end
        end
    end
end
local function tap_link(url)
    B.check(ui.link:onGotoLink({ xpointer = url }), "KOReader took the link: " .. url)
    B.sleep(0.3)
    B.check(ui.link.external_link_dialog, "the link dialog is up")
end
tap_link(found.uri)
B.check(button("Save to Readwise"), "the dialog has Save to Readwise")
B.check(button("Copy"), "next to KOReader's own buttons")
B.screenshot("link-dialog")
button("Save to Readwise").callback()
B.sleep(0.3)
B.eq(L.top_text(), "Saved for Readwise. It goes to Reader at the next Sync.", "said so")
B.screenshot("link-saved")
B.eq(table.concat(L.store():links(), " "), LINK, "the link waits in the library")
local _, log = L.reader()
B.eq(#log, 0, "nothing was asked of the network")
B.close_dialogs()

-- The same link again waits once; the article's own address is a link too.
tap_link(found.uri)
button("Save to Readwise").callback()
B.sleep(0.3)
B.eq(L.top_text(), "This link already waits for the next Sync.")
B.close_dialogs()
local own = L.reader().doc_small_tools.source_url
tap_link(own)
button("Save to Readwise").callback()
B.sleep(0.3)
B.close_dialogs()
B.eq(#L.store():links(), 2, "two links wait")

-- A link that is not to the web gets no button.
ui.link:onGoToExternalLink("mailto:someone@example.org")
B.sleep(0.2)
B.eq(button("Save to Readwise"), nil, "no button for a mail address")
B.close_dialogs()

-- The menu lists what waits.
local _, entry = L.find_entry(ui.menu)
local items = entry.sub_item_table_func()
local waiting = L.menu_item(items, "Links to save at the next Sync: 2")
waiting.callback()
B.sleep(0.3)
B.screenshot("links-waiting")
B.close_dialogs()

-- The next Sync sends them, and the new document comes down with it.
local before = L.reader()
r = L.sync("2-links")
B.eq(L.problems(r), "", "second sync: nothing to look at")
B.eq(r.sent.links, 2, "both were sent")
B.eq(r.links, 0, "none waits")
B.eq(#L.store():links(), 0)
local after, log2 = L.reader()
local made = {}
for id, d in pairs(after) do
    if not before[id] and d.category ~= "note" then made[#made + 1] = d end
end
B.eq(#made, 1, "Reader has one new document: it had the article's own address already")
B.eq(made[1].source_url, LINK)
B.eq(made[1].source, "KOReader", "saved from KOReader, Reader is told")
B.eq(made[1].location, "new", "in the inbox")
B.eq(log2[1].method .. " " .. log2[1].path, "POST /api/v3/save/", "the links go first")
B.eq(r.taken.documents, 1, "and its page came down in the same sync")
local rec = L.record(made[1].id)
B.check(rec and rec.file and L.exists(rec.file), "the saved page is a file in the library")
B.fact("saved_page_file", rec.file)

-- Again: nothing is sent twice.
B.control("DELETE", "/__log")
r = L.sync("3-nothing")
B.eq(r.sent.links, 0)
local _, log3 = L.reader()
B.eq(L.count_requests(log3, "/api/v3/save/"), 0, "no save request")
