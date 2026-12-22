-- Sync end to end in the real KOReader against the stand-in, tapped in the
-- real menu each time: the first sync downloads the inbox; highlights and
-- positions from Reader arrive when a book is opened; highlights, notes,
-- the position, tags and the document note made on the device go to
-- Reader; changes made in Reader meanwhile come back; a highlight deleted
-- here is deleted there; finished and Archive move documents in Reader and
-- they leave the device, the open one only after it was closed.
-- bench: server=basic timeout=300
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Event = require("ui/event")
local Menu = require("koboreadwise.menu")
local Kodoc = require("koboreadwise.kodoc")
local Position = require("koboreadwise.position")

local exists, texts, record, problems, reader = L.exists, L.texts, L.record, L.problems, L.reader
local sync, open, by_rw_id, hit, owner_highlight = L.sync, L.open, L.by_rw_id, L.hit, L.owner_highlight
local fill_dialog, menu_item, find_entry, tag_names = L.fill_dialog, L.menu_item, L.find_entry, L.tag_names
local count_requests = L.count_requests
local function plugin()
    return B.plugin("koboreadwise")
end

local p = L.setup()


-- 1. The first sync, from the file browser.
local r, shown = sync("1-first")
B.eq(problems(r), "", "first sync: nothing to look at")
B.eq(r.ok, true, "first sync finished")
B.eq(r.taken.documents, 4, "three articles and the email; the video is switched off")
B.eq(r.taken.highlights, 7, "Reader's highlights were taken")
B.eq(r.pending, 7, "and wait for their books")
B.check(shown:find("Documents downloaded: 4", 1, true), "the report says so: " .. shown)
local files = {}
for _, id in ipairs({ "doc_small_tools", "doc_cafe", "doc_canal", "doc_email" }) do
    local rec = record(id)
    B.check(rec and rec.file and exists(rec.file), id .. " has its file")
    files[id] = rec.file
end
B.eq(files.doc_cafe:match("[^/]*$"), "Notes from a Café in Lyon From Jules Exemple.epub", "named by its title and author")
for _, id in ipairs({ "doc_video", "doc_later", "doc_archived", "doc_feed" }) do
    B.eq(record(id), nil, id .. " is not on the device")
end
B.eq(record("doc_cafe").remote_progress, 0.25, "Reader's place is kept for the first open")
local _, log = reader()
B.eq(count_requests(log, "/api/v3/list/"), 6, "list requests: the inbox, the highlights, four texts")
B.control("DELETE", "/__log")
Menu.items(p)[1].callback()
B.sleep(0.3)
B.screenshot("library-after-first-sync")
B.fact("library_shows", B.fm().file_chooser.path)

-- 2. Again with nothing changed: two requests, nothing done.
r, shown = sync("2-nothing")
B.eq(r.ok, true)
B.check(shown:find("Nothing had changed on either side.", 1, true), "said so: " .. shown)
_, log = reader()
B.eq(#log, 2, "two requests when nothing changed")

-- 3. Opening a book places Reader's highlights in it.
local ui = open("doc_small_tools")
local items, n = by_rw_id(ui)
B.eq(n, 5, "five highlights in the book")
for id, entry in pairs(record("doc_small_tools").highlights) do
    B.eq(entry.state, "placed", id .. " is placed")
end
B.eq(items.hl_inside_paragraph.note, "Core idea", "with its note")
B.eq(items.hl_second_occurrence.pos0, hit(ui, "Measure before you cut.", 2).start, "the second occurrence is the one marked")
B.check(items.hl_two_paragraphs.text:find("\n", 1, true), "a passage over two paragraphs is one highlight")
B.eq(items.hl_code_entities.text, "std::vector<T>")
B.eq(ui.doc_settings:readSetting(Kodoc.LINKED), true, "the sidecar carries the linked mark")
B.screenshot("small-tools-placed")
local _, entry = find_entry(ui.menu)
B.eq(texts(entry.sub_item_table_func()),
    "Library | Sync | Tags: Unix tools, programming | Note | Archive at the next sync | Move to Later at the next sync"
    .. " | Highlights not placed: none | Settings | Update", "the menu for a document of the library")

-- 4. The café article: Reader's place, then changes made on the device.
ui = open("doc_cafe")
local pages = ui.document:getPageCount()
B.fact("cafe_pages", pages)
B.eq(ui.document:getCurrentPage(), Position.page(0.25, pages), "opened at Reader's place")
B.eq(record("doc_cafe").progress, 0.25)
items, n = by_rw_id(ui)
B.eq(n, 2, "two highlights placed")
local mine = owner_highlight(ui, "She keeps a notebook of every regular's order")
mine.note = "From the Kobo"
local span = owner_highlight(ui, "written in a hand only she can read.", "Her grandson, who writes software in Grenoble")
B.check(span.text:find("\n", 1, true), "the second one spans two paragraphs")
items.hl_accented.note = "Agreed. Twice."
ui:handleEvent(Event:new("GotoPage", pages))
B.sleep(0.3)
B.eq(ui.document:getCurrentPage(), pages, "read to the last page")
-- Tags and the document note through the menu's own entries.
local p2 = plugin()
local doc_items = Menu.document_items(p2)
local tags_menu = doc_items[1].sub_item_table_func()
B.eq(texts(tags_menu), "Unix tools | programming | travel | New tag", "the tags the library knows")
menu_item(tags_menu, "programming").callback()
menu_item(tags_menu, "New tag").callback()
B.sleep(0.2)
B.screenshot("new-tag-dialog")
fill_dialog("kobo")
B.eq(doc_items[1].text_func(), "Tags: kobo, programming, travel")
menu_item(doc_items, "Note").callback()
B.sleep(0.2)
fill_dialog("Read on the Kobo.")
B.close_dialogs()
-- Meanwhile in Reader.
B.control("POST", "/__set", { new_highlight = { id = "hl_new_in_reader", parent_id = "doc_small_tools",
    content = "The best small tools are the ones you forget you are using.", notes = "Added in Reader" } })
B.control("POST", "/__set", { id = "hl_inside_paragraph", fields = { notes = "Core idea, revised" } })
B.control("POST", "/__set", { id = "doc_canal", fields = { reading_progress = 0.8 } })
B.control("POST", "/__set", { id = "doc_cafe", fields = { tags = { "travel", "france" } } })

-- 5. Sync from the open book: both directions at once.
r, shown = sync("3-both-ways")
B.eq(problems(r), "", "nothing to look at")
B.eq(r.ok, true)
local docs = reader()
B.eq(r.sent.highlights, 2, "two highlights sent")
B.check(mine.rw_id and docs[mine.rw_id], "the device highlight carries its Reader id")
B.eq(docs[mine.rw_id].parent_id, "doc_cafe")
B.eq(docs[mine.rw_id].notes, "From the Kobo", "its note went with it")
B.check(span.rw_id and docs[span.rw_id], "the one over two paragraphs was taken by Reader")
B.eq(r.sent.notes, 1)
B.eq(docs.hl_accented.notes, "Agreed. Twice.", "a note changed here is changed in Reader")
B.eq(r.sent.positions, 1)
B.check(math.abs(docs.doc_cafe.reading_progress - (pages - 1) / pages) < 0.001, "the position went to Reader: "
    .. tostring(docs.doc_cafe.reading_progress))
B.eq(r.sent.edits, 1)
B.eq(tag_names(docs.doc_cafe), "france, kobo, programming, travel", "tags merged from both sides")
B.eq(docs.doc_cafe.notes, "Read on the Kobo.", "the document note")
B.eq(record("doc_cafe").edits, nil, "no edits wait any more")
B.eq(r.taken.highlights, 1, "the highlight added in Reader was taken")
B.eq(r.taken.notes, 1)
B.eq(r.taken.positions, 1)
B.eq(record("doc_canal").remote_progress, 0.8, "the never opened book keeps Reader's new place")
B.eq(r.pending, 1)

-- 6. What was taken shows when the book is opened.
ui = open("doc_small_tools")
items, n = by_rw_id(ui)
B.eq(n, 6, "the new highlight is in the book")
B.eq(items.hl_new_in_reader.note, "Added in Reader")
B.eq(items.hl_inside_paragraph.note, "Core idea, revised", "a note changed in Reader, written while the book was closed")
B.screenshot("small-tools-after-sync")
-- The owner deletes one here.
for index, item in ipairs(ui.annotation.annotations) do
    if item.rw_id == "hl_code_entities" then
        ui.highlight:deleteHighlight(index)
        break
    end
end
B.eq(by_rw_id(ui).hl_code_entities, nil)

-- 7. Archive chosen in the menu, for the email.
ui = open("doc_email")
doc_items = Menu.document_items(plugin())
local archive = menu_item(doc_items, "Archive at the next sync")
B.eq(archive.checked_func(), false)
archive.callback()
B.eq(archive.checked_func(), true, "Archive is ticked")
B.eq(record("doc_email").edits.location, "archive")

-- 8. The long article opens at the place Reader moved to.
ui = open("doc_canal")
pages = ui.document:getPageCount()
B.fact("canal_pages", pages)
B.eq(ui.document:getCurrentPage(), Position.page(0.8, pages), "opened at Reader's place")
B.screenshot("canal-at-readers-place")
ui.link:onGoBackLink()
B.sleep(0.3)
B.eq(ui.document:getCurrentPage(), 1, "Back returns to where the book opened")
ui:handleEvent(Event:new("GotoPage", Position.page(0.8, pages)))
B.sleep(0.2)
-- The café article is marked finished with KOReader's own button, and
-- Reader moves the open one out of the inbox.
require("apps/filemanager/filemanagerutil").genStatusButtonsRow(files.doc_cafe, function() end)[3].callback()
B.eq(B.sidecar_data(files.doc_cafe).summary.status, "complete")
B.control("POST", "/__set", { id = "doc_canal", fields = { location = "later" } })

-- 9. Sync with the long article open.
r, shown = sync("4-leaving")
B.eq(r.ok, true)
docs = reader()
B.eq(r.sent.deleted, 1)
B.eq(docs.hl_code_entities, nil, "the highlight deleted here is deleted in Reader")
B.eq(r.sent.moved, 2, "finished and Archive")
B.eq(docs.doc_cafe.location, "archive")
B.eq(docs.doc_cafe.reading_progress, 1, "finished is the end")
B.eq(docs.doc_email.location, "archive")
B.eq(r.removed, 2)
for _, id in ipairs({ "doc_cafe", "doc_email" }) do
    B.eq(record(id), nil, id .. " has no record any more")
    B.check(not exists(files[id]), id .. ": the file is gone")
    B.check(not exists(files[id]:gsub("%.epub$", ".sdr")), id .. ": its sidecar folder is gone")
end
B.eq(#r.problems, 1, "one thing to look at: " .. problems(r))
B.check(problems(r):find("Kept on the device, it is open", 1, true), problems(r))
B.check(exists(files.doc_canal) and record("doc_canal"), "the open book stays")
B.check(shown:find("To look at (1)", 1, true), "the report lists it: " .. shown)

-- 10. Closed, the next sync lets it go.
B.close()
r, shown = sync("5-after-close")
B.eq(problems(r), "")
B.eq(r.removed, 1)
B.check(not exists(files.doc_canal), "the long article left the device")
B.eq(record("doc_canal"), nil)
B.check(exists(files.doc_small_tools) and record("doc_small_tools"), "the one still in the inbox stays")
Menu.items(plugin())[1].callback()
B.sleep(0.3)
B.screenshot("library-at-the-end")

-- 11. And nothing is left to do.
r, shown = sync("6-quiet")
B.check(shown:find("Nothing had changed on either side.", 1, true), "quiet at the end: " .. shown)
