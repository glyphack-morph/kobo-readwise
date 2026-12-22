-- Documents deleted in Reader while the Kobo was offline, in the real
-- KOReader: a note changed on a synced highlight, a document note and a new
-- highlight each keep their book as a normal book with the owner's text in
-- it, said once and never synced or removed again; a document with nothing
-- of the owner's waiting leaves the device.
-- bench: server=basic timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Menu = require("koboreadwise.menu")

L.setup()
B.eq(L.sync("1-first").taken.documents, 4)
local files = {}
for _, id in ipairs({ "doc_small_tools", "doc_cafe", "doc_canal", "doc_email" }) do
    files[id] = L.record(id).file
end

-- Offline: something new in three of them.
local ui = L.open("doc_small_tools")
L.by_rw_id(ui).hl_inside_paragraph.note = "Written on the train"
ui = L.open("doc_cafe")
Menu.edit_note(B.plugin("koboreadwise"))
B.sleep(0.2)
L.fill_dialog("Thoughts on the café")
ui = L.open("doc_canal")
local mine = L.owner_highlight(ui, L.hit(ui, "canal") and "canal")
B.close()

-- Meanwhile all four are deleted in Reader.
for id in pairs(files) do
    B.control("POST", "/__set", { delete = id })
end
local r, shown = L.sync("2-deleted")
B.eq(r.ok, true)
B.eq(r.removed, 1, "only the email leaves")
B.eq(L.exists(files.doc_email), false)
B.eq(#r.problems, 3, "one line for each book that stays: " .. shown)
for _, id in ipairs({ "doc_small_tools", "doc_cafe", "doc_canal" }) do
    B.check(L.exists(files[id]), id .. " stays")
    B.eq(L.record(id).detached, true, id)
end
B.check(shown:find("holds text of yours that Reader never took", 1, true), shown)

-- Finished or not, later syncs leave them alone and say nothing.
B.control("DELETE", "/__log")
r, shown = L.sync("3-again")
B.check(shown:find("Nothing had changed on either side.", 1, true), "said once: " .. shown)
local _, log = L.reader()
B.eq(#log, 2, "nothing is asked about them")

-- The text is in the books.
ui = L.open("doc_small_tools")
B.eq(L.by_rw_id(ui).hl_inside_paragraph.note, "Written on the train")
ui = L.open("doc_canal")
local found = false
for _, item in ipairs(ui.annotation.annotations) do
    found = found or item.text == mine.text and item.rw_id == nil
end
B.check(found, "the new highlight is there")
L.open("doc_cafe")
local items = Menu.document_items(B.plugin("koboreadwise"))
B.eq(L.texts(items), "Note", "a book that is no longer synced only has its note in the menu")
items[1].callback()
B.sleep(0.2)
B.eq(L.top():getInputText(), "Thoughts on the café")
B.close_dialogs()
B.close()

-- The owner deletes one: its record goes.
os.remove(files.doc_cafe)
r = L.sync("4-file-deleted")
B.eq(r.ok, true)
B.eq(L.record("doc_cafe"), nil)
