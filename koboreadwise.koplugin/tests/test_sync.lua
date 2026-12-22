local T = require("helper")
local Sync = require("koboreadwise.sync")
local Store = require("koboreadwise.store")
local Api = require("koboreadwise.api")
local FakeReader = require("fake_reader")
local FakeDevice = require("fake_device")

local FOLDER = "/books"

-- A file system in memory for the store.
local function store_fs()
    local fs = { files = {}, dirs = {} }
    function fs.mode(p) return fs.files[p] and "file" or fs.dirs[p] and "directory" or nil end
    function fs.read(p) return fs.files[p] end
    function fs.write_open(p)
        local parts, f = {}, {}
        function f.write(_, s) parts[#parts + 1] = s return f end
        function f.flush() return f end
        function f.close() fs.files[p] = table.concat(parts) return true end
        return f
    end
    function fs.rename(a, b) fs.files[b], fs.files[a] = fs.files[a], nil return true end
    function fs.remove(p) fs.files[p] = nil return true end
    function fs.mkdir(p) fs.dirs[p] = true return true end
    return fs
end

local n = 0
local function setup()
    n = n + 1
    local e = { reader = FakeReader.new(), dev = FakeDevice.new(), progress = {} }
    e.store = assert(Store.open({ path = "/data/sync" .. n .. "/library.json", fs = store_fs() }))
    e.settings = {
        get = function(_, key) assert(key == "folder") return FOLDER end,
        skips = function(_, category) return category == "video" end,
    }
    e.ctx = {
        api = e.reader, store = e.store, settings = e.settings,
        kodoc = e.dev.kodoc, epub = e.dev.epub, zip = function() end, fs = e.dev.fs, ui = e.dev.ui,
        fetch = function() return nil, "no pictures here" end,
        progress = function(text) e.progress[#e.progress + 1] = text end,
        cancelled = function() return e.cancel ~= nil and e.cancel() end,
    }
    function e.sync() return Sync.run(e.ctx) end
    function e.file(title) return FOLDER .. "/" .. title .. ".epub" end
    return e
end

-- The problems as the report shows them: the document's title, then the text.
local function texts(report)
    local out = {}
    for _, p in ipairs(report.problems) do out[#out + 1] = (p.title and (p.title .. ": ") or "") .. p.text end
    return table.concat(out, "\n")
end

local function no_problems(report)
    T.eq(texts(report), "", "problems")
    T.truthy(report.ok, "the sync stopped: " .. tostring(report.stopped and report.stopped.error))
end

local function count(t)
    local c = 0
    for _ in pairs(t or {}) do c = c + 1 end
    return c
end

-- A synced library with document d1 ("One") on the device, opened once.
local function synced_one(html)
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", html = html or "<p>The quick brown fox jumps over the lazy dog.</p>" }
    no_problems(e.sync())
    e.dev:open(e.file("One"))
    e.dev:close()
    return e, e.file("One")
end

T.case("first sync: downloads the inbox, imports Reader's highlights as pending, skips video", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "First: a/b", author = "Ann", tags = { "Work", "art" }, notes = "doc note",
        html = "<p>Alpha beta gamma.</p><p>Delta epsilon.</p>" }
    e.reader:add_doc{ id = "d2", title = "Second" }
    e.reader:add_doc{ id = "v1", title = "A video", category = "video" }
    e.reader:add_doc{ id = "l1", title = "Later", location = "later" }
    local h1 = e.reader:add_highlight("d1", "beta gamma", "nice", 6)
    local other = e.reader:add_highlight("l1", "elsewhere")
    local r = e.sync()
    no_problems(r)
    T.eq(r.taken.documents, 2)
    T.eq(r.taken.highlights, 1)
    T.eq(r.pending, 1)
    local rec = e.store:get("d1")
    T.eq(rec.file, FOLDER .. "/First a b From Ann.epub")
    T.eq(rec.author, "Ann")
    T.same(rec.tags, { "Work", "art" })
    T.eq(rec.note, "doc note")
    T.eq(rec.text_length, #e.dev.books[rec.file].text)
    T.eq(rec.progress, 0)
    T.eq(rec.remote_progress, nil)
    T.same(rec.highlights[h1], { text = "beta gamma", note = "nice", offset = 6, state = "pending" })
    T.eq(rec.highlights_fetched, true)
    T.eq(e.store:get("v1"), nil, "a skipped category gets no record")
    T.eq(e.store:get("l1"), nil, "not in the inbox")
    T.eq(e.dev.dirs[FOLDER], true, "the folder was made")
    T.eq(e.store:cursor("highlights_after"), e.reader.docs[other].updated_at, "the newest updated_at seen")
    -- The fetch started at the oldest new document.
    local lists = e.reader:calls_of("list")
    T.eq(lists[1].location, "new")
    T.eq(lists[2].category, "highlight")
    T.eq(lists[2].updatedAfter, e.reader.docs.d1.created_at)
    T.eq(lists[3].id, "d1")
    T.eq(lists[3].withHtmlContent, true)
    T.truthy(table.concat(e.progress, "\n"):find("Downloading 1 of 2: First: a/b", 1, true))
    -- A second sync changes nothing and asks only from the cursor.
    local r2 = e.sync()
    no_problems(r2)
    T.eq(r2.taken.documents, 0)
    T.eq(#e.dev.built, 2, "nothing is built again")
    lists = e.reader:calls_of("list")
    T.eq(lists[#lists].updatedAfter, e.store:cursor("highlights_after"))
end)

T.case("place_pending places in the open book, not found becomes unplaced, closed books are left", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", html = "<p>Alpha beta gamma. Delta.</p>" }
    local h1 = e.reader:add_highlight("d1", "beta gamma", "nice", 6)
    local h2 = e.reader:add_highlight("d1", "not in this book")
    e.sync()
    local file = e.file("One")
    T.same(Sync.place_pending(e.ctx, "d1"), { placed = 0, unplaced = 0 }, "the book is not open")
    T.eq(e.store:get("d1").highlights[h1].state, "pending")
    e.dev:open(file)
    T.same(Sync.place_pending(e.ctx, "d1"), { placed = 1, unplaced = 1 })
    local rec = e.store:get("d1")
    T.eq(rec.highlights[h1].state, "placed")
    T.eq(rec.highlights[h2].state, "unplaced")
    T.eq(rec.highlights[h2].reason, "not_found")
    local item = e.dev:by_rw_id(file)[h1]
    T.eq(item.text, "beta gamma")
    T.eq(item.note, "nice")
    T.eq(e.dev.saves, 1)
    -- The next sync is quiet: the placed one is linked, nothing is sent.
    e.dev:close()
    local r = e.sync()
    T.eq(r.sent.highlights + r.sent.notes + r.sent.deleted, 0)
    T.eq(r.unplaced, 1)
    T.eq(r.pending, 0)
end)

T.case("the open book: pending highlights are placed during the sync", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", html = "<p>Alpha beta gamma.</p>" }
    e.sync()
    local file = e.file("One")
    e.dev:open(file)
    local h1 = e.reader:add_highlight("d1", "Alpha beta")
    local r = e.sync()
    no_problems(r)
    T.eq(r.taken.highlights, 1)
    T.eq(r.placed, 1)
    T.eq(e.store:get("d1").highlights[h1].state, "placed")
    T.truthy(e.dev:by_rw_id(file)[h1])
    T.truthy(e.dev.saves >= 1, "the open book was saved")
end)

T.case("a highlight made on the device is created in Reader and linked", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "my note")
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.highlights, 1)
    local creates = e.reader:calls_of("create_highlight")
    T.eq(#creates, 1)
    T.eq(creates[1].parent_id, "d1")
    T.eq(creates[1].content, "quick brown fox")
    T.eq(creates[1].notes, "my note")
    local rid = item.rw_id
    T.truthy(rid, "linked on the device")
    T.eq(e.reader.docs[rid].notes, "my note")
    T.same(e.store:get("d1").highlights[rid], { text = "quick brown fox", note = "my note", state = "placed" })
    T.eq(e.dev.books[file].linked, true)
    local r2 = e.sync()
    T.eq(r2.sent.highlights, 0)
    T.eq(#e.reader:calls_of("create_highlight"), 1, "not created again")
end)

T.case("notes: changed on the device, in Reader, and on both (merged)", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    e.sync()
    local rid = item.rw_id
    -- Device side.
    item.note = "device edit"
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.notes, 1)
    T.eq(e.reader.docs[rid].notes, "device edit")
    T.eq(e.store:get("d1").highlights[rid].note, "device edit")
    -- Reader side.
    e.reader:edit(rid, { notes = "reader edit" })
    r = e.sync()
    no_problems(r)
    T.eq(r.taken.notes, 1)
    T.eq(r.sent.notes, 0)
    T.eq(item.note, "reader edit")
    T.eq(e.store:get("d1").highlights[rid].note, "reader edit")
    -- Both.
    item.note = "kobo text"
    e.reader:edit(rid, { notes = "reader text" })
    r = e.sync()
    no_problems(r)
    local merged = "On the Kobo:\nkobo text\n\nIn Reader:\nreader text"
    T.eq(e.reader.docs[rid].notes, merged)
    T.eq(item.note, merged)
    T.eq(e.store:get("d1").highlights[rid].note, merged)
    T.eq(r.sent.notes, 1)
end)

T.case("a note the device does not take is not stored as agreed, and the cursor stays", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    e.sync()
    local rid = item.rw_id
    local cursor = e.store:cursor("highlights_after")
    e.reader:edit(rid, { notes = "reader edit" })
    e.dev.write_fails = true
    local r = e.sync()
    T.truthy(texts(r):find("KOReader could not set a note", 1, true))
    T.eq(e.store:get("d1").highlights[rid].note, "first")
    T.eq(e.store:cursor("highlights_after"), cursor, "the change will be fetched again")
    e.dev.write_fails = nil
    no_problems(e.sync())
    T.eq(item.note, "reader edit")
    T.eq(e.store:get("d1").highlights[rid].note, "reader edit")
end)

T.case("a highlight deleted on the device is deleted in Reader", function()
    local e, file = synced_one()
    local a = e.dev:highlight(file, "quick brown fox")
    local b = e.dev:highlight(file, "lazy dog")
    e.sync()
    local rid = a.rw_id
    e.dev:remove_item(file, a)
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.deleted, 1)
    T.eq(e.reader.docs[rid], nil)
    T.eq(e.store:get("d1").highlights[rid], nil)
    T.truthy(e.store:get("d1").highlights[b.rw_id])
end)

T.case("lost: a sidecar without the mark brings highlights back instead of deleting them", function()
    local e, file = synced_one()
    local a = e.dev:highlight(file, "quick brown fox")
    e.dev:highlight(file, "lazy dog")
    e.sync()
    local rid = a.rw_id
    -- KOReader's Reset: the sidecar is new, no highlights, no mark.
    e.dev.books[file].items = {}
    e.dev.books[file].linked = false
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.deleted, 0)
    T.eq(#e.reader:calls_of("delete"), 0)
    T.truthy(e.reader.docs[rid], "still in Reader")
    T.eq(e.store:get("d1").highlights[rid].state, "pending")
    e.dev:open(file)
    T.eq(Sync.place_pending(e.ctx, "d1").placed, 2)
end)

T.case("a rejected passage is remembered, not retried, and keeps the file", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "words Reader does not have")
    local r = e.sync()
    T.eq(r.sent.highlights, 0)
    T.truthy(texts(r):find("Reader could not find this passage: words Reader does not have", 1, true))
    local refused = e.store:get("d1").rejected[require("koboreadwise.kodoc").key(item)]
    T.eq(refused.text, "words Reader does not have")
    T.truthy(refused.reason:find("Could not find the highlight", 1, true))
    T.eq(#e.reader:calls_of("create_highlight"), 1)
    e.sync()
    T.eq(#e.reader:calls_of("create_highlight"), 1, "not sent again")
    -- Archived in Reader: the file stays while the rejected one is there.
    e.reader:edit("d1", { location = "archive" })
    r = e.sync()
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[file])
    T.truthy(texts(r):find("Kept on the device, Reader refused a highlight in it", 1, true))
    -- The owner deletes it on the device: now the file goes.
    e.dev:remove_item(file, item)
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 1)
    T.eq(e.dev.files[file], nil)
    T.eq(e.store:get("d1"), nil)
end)

T.case("position: sent from the device, then no bounce", function()
    local e, file = synced_one()
    local book = e.dev.books[file]
    book.page, book.last_read = 41, 1
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.positions, 1)
    T.near(e.reader.docs.d1.reading_progress, 0.4)
    T.near(e.store:get("d1").progress, 0.4)
    r = e.sync()
    T.eq(r.sent.positions + r.taken.positions, 0, "no bounce")
    T.eq(#e.reader:calls_of("update"), 1)
end)

T.case("position: taken with the book open jumps at once", function()
    local e, file = synced_one()
    e.dev:open(file)
    e.reader:edit("d1", { reading_progress = 0.5 })
    local r = e.sync()
    no_problems(r)
    T.eq(r.taken.positions, 1)
    T.same(e.dev.jumps, { 0.5 })
    T.eq(e.dev.books[file].page, 51)
    T.eq(e.store:get("d1").progress, 0.5)
    T.eq(e.store:get("d1").remote_progress, nil)
    r = e.sync()
    T.eq(r.sent.positions + r.taken.positions, 0, "no bounce")
end)

T.case("position: taken with the book closed waits in remote_progress until it is opened", function()
    local e, file = synced_one()
    e.dev.books[file].page = 11
    e.sync() -- agreed 0.1
    e.reader:edit("d1", { reading_progress = 0.5 })
    local r = e.sync()
    T.eq(r.taken.positions, 1)
    T.eq(e.store:get("d1").remote_progress, 0.5)
    T.near(e.store:get("d1").progress, 0.1)
    -- Later syncs do not send the device's old place back, nor count again.
    r = e.sync()
    T.eq(r.sent.positions + r.taken.positions, 0)
    T.eq(e.store:get("d1").remote_progress, 0.5, "the waiting position is kept")
    T.near(e.reader.docs.d1.reading_progress, 0.5)
    -- Left the inbox meanwhile: Reader's side unknown, still waiting.
    T.eq(Sync.apply_position(e.ctx, "d1"), false, "not open")
    e.dev:open(file)
    T.eq(Sync.apply_position(e.ctx, "d1"), true)
    T.same(e.dev.jumps, { 0.5 })
    T.eq(e.store:get("d1").progress, 0.5)
    T.eq(e.store:get("d1").remote_progress, nil)
    T.eq(Sync.apply_position(e.ctx, "d1"), false, "nothing waits any more")
    r = e.sync()
    T.eq(r.sent.positions + r.taken.positions, 0, "no bounce after the jump")
end)

T.case("a new download keeps Reader's position as remote_progress", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", reading_progress = 0.3 }
    e.sync()
    local rec = e.store:get("d1")
    T.eq(rec.progress, 0.3)
    T.eq(rec.remote_progress, 0.3)
    local r = e.sync()
    T.eq(r.sent.positions, 0, "the never opened book sends nothing")
    e.dev:open(e.file("One"))
    T.eq(Sync.apply_position(e.ctx, "d1"), true)
    T.eq(e.dev.books[e.file("One")].page, 31)
end)

T.case("tags merged three ways and the document note merged", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", tags = { "a", "b", "c" }, notes = "base" }
    e.sync()
    local rec = e.store:get("d1")
    -- Device: remove b, add d. Reader meanwhile: remove c, add e.
    rec.edits = { tags = { "a", "c", "d" }, note = "kobo note" }
    e.reader:edit("d1", { tags = { "a", "b", "e" }, notes = "reader note" })
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.edits, 1)
    local u = e.reader:calls_of("update")
    T.same(u[#u].fields.tags, { "a", "d", "e" })
    T.eq(u[#u].fields.notes, "On the Kobo:\nkobo note\n\nIn Reader:\nreader note")
    rec = e.store:get("d1")
    T.same(rec.tags, { "a", "d", "e" })
    T.eq(rec.note, u[#u].fields.notes)
    T.eq(rec.edits, nil)
    -- A note edit while Reader's is unchanged is sent as it is.
    rec.edits = { note = "plain edit" }
    e.sync()
    T.eq(e.reader.docs.d1.notes, "plain edit")
    -- Without edits the record takes Reader's.
    e.reader:edit("d1", { tags = { "z" }, notes = "from reader", title = "Renamed" })
    e.sync()
    rec = e.store:get("d1")
    T.same(rec.tags, { "z" })
    T.eq(rec.note, "from reader")
    T.eq(rec.title, "Renamed")
end)

T.case("finished: archived in Reader with position 1, and the file removed when all was confirmed", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox")
    e.dev.books[file].finished = true
    local r = e.sync()
    no_problems(r)
    T.truthy(item.rw_id)
    local u = e.reader:calls_of("update")
    T.eq(u[#u].fields.location, "archive")
    T.eq(u[#u].fields.reading_progress, 1)
    T.eq(e.reader.docs.d1.location, "archive")
    T.eq(r.sent.moved, 1)
    T.eq(r.removed, 1)
    T.eq(e.dev.files[file], nil)
    T.eq(e.store:get("d1"), nil)
end)

T.case("finished, but a note was refused: not archived, the file stays", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox")
    e.sync()
    item.note = "new"
    e.dev.books[file].finished = true
    e.reader:fail("update", 1, "rejected", "bad note")
    local r = e.sync()
    T.truthy(texts(r):find("Reader refused a note", 1, true))
    T.eq(e.reader.docs.d1.location, "new")
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[file])
    -- The next sync sends it all.
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 1)
    T.eq(e.reader.docs.d1.location, "archive")
end)

T.case("Archive and Move to Later chosen on the device", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    e.reader:add_doc{ id = "d2", title = "Two" }
    e.sync()
    e.store:get("d1").edits = { location = "archive" }
    e.store:get("d2").edits = { location = "later" }
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.moved, 2)
    T.eq(r.removed, 2)
    T.eq(e.reader.docs.d1.location, "archive")
    T.eq(e.reader.docs.d2.location, "later")
end)

T.case("a document that left the inbox is removed, but not while it is open", function()
    local e, file = synced_one()
    e.dev:open(file)
    e.reader:edit("d1", { location = "archive" })
    local r = e.sync()
    T.eq(r.removed, 0)
    T.truthy(texts(r):find("One: Kept on the device, it is open.", 1, true))
    T.truthy(e.store:get("d1"))
    e.dev:close()
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 1)
    T.same(e.dev.removed, { file })
end)

T.case("nothing is removed after a failed or a cancelled listing", function()
    local e, file = synced_one()
    e.reader:edit("d1", { location = "archive" })
    e.reader:fail("list", 1, "timeout", "timed out")
    local r = e.sync()
    T.eq(r.ok, false)
    T.same(r.stopped, { kind = "timeout", error = "timed out", step = "list" })
    T.truthy(e.dev.files[file])
    -- A second page that fails.
    for i = 1, 120 do e.reader:add_doc{ id = string.format("x%03d", i), category = "video" } end
    e.reader:fail("list", 2, "status")
    r = e.sync()
    T.eq(r.stopped.step, "list")
    T.truthy(e.dev.files[file])
    T.eq(#e.reader:calls_of("update"), 0)
    -- Cancelled before the listing.
    e.cancel = function() return true end
    r = e.sync()
    T.same(r.stopped, { kind = "cancelled", error = "cancelled", step = "list" })
    T.truthy(e.dev.files[file])
    e.cancel = nil
    T.eq(e.sync().removed, 1)
end)

T.case("a fatal failure midway keeps the cursor and loses nothing; the next run completes", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", html = "<p>alpha beta gamma</p>" }
    e.reader:add_doc{ id = "d2", title = "Two", html = "<p>delta epsilon zeta</p>" }
    e.sync()
    local cursor = e.store:cursor("highlights_after")
    local a = e.dev:highlight(e.file("One"), "alpha beta")
    local b = e.dev:highlight(e.file("Two"), "delta epsilon")
    local rh = e.reader:add_highlight("d2", "zeta", "from reader")
    e.reader:add_doc{ id = "d3", title = "Three" }
    e.reader:fail("create_highlight", 2, "status", "Reader answered 502")
    local r = e.sync()
    T.eq(r.ok, false)
    T.same(r.stopped, { kind = "status", error = "Reader answered 502", step = "highlights" })
    T.eq(r.sent.highlights, 1, "the first document's highlight went")
    T.truthy(a.rw_id)
    T.eq(b.rw_id, nil)
    T.truthy(e.store:get("d1").highlights[a.rw_id], "saved")
    T.eq(e.store:cursor("highlights_after"), cursor, "the cursor did not move")
    T.eq(e.store:get("d3"), nil, "the download had not started")
    -- The next run does the rest.
    r = e.sync()
    no_problems(r)
    T.eq(r.sent.highlights, 1)
    T.truthy(b.rw_id)
    T.eq(e.store:get("d2").highlights[rh].state, "pending")
    T.truthy(e.store:get("d3"))
    T.eq(#e.reader:highlights_of("d1"), 1, "nothing sent twice")
    T.truthy(e.store:cursor("highlights_after") > cursor)
end)

T.case("a fatal failure of a document's update stops at step documents", function()
    local e, file = synced_one()
    e.dev.books[file].page = 30
    e.reader:fail("update", 1, "rate_limited", "Reader is busy")
    local r = e.sync()
    T.same(r.stopped, { kind = "rate_limited", error = "Reader is busy", step = "documents" })
    T.eq(r.sent.positions, 0)
    T.eq(e.store:get("d1").progress, 0, "not claimed")
    T.eq(e.sync().sent.positions, 1)
end)

T.case("cancel between documents and during a download", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    e.reader:add_doc{ id = "d2", title = "Two" }
    e.sync()
    for _, title in ipairs({ "One", "Two" }) do
        e.dev:open(e.file(title))
        e.dev.books[e.file(title)].page = 50
    end
    e.dev:close()
    local asked = 0
    e.cancel = function()
        asked = asked + 1
        return asked > 4 -- the inbox, the highlights, document 1, its update; then stop
    end
    local r = e.sync()
    T.eq(r.ok, false)
    T.eq(r.stopped.kind, "cancelled")
    T.eq(r.sent.positions, 1)
    -- During a download: Epub's progress asks too.
    e.cancel = nil
    e.reader:add_doc{ id = "d3", title = "Three" }
    e.cancel = function() return #e.dev.built > 2 end
    r = e.sync()
    T.same(r.stopped, { kind = "cancelled", error = "cancelled", step = "download" })
    T.eq(e.store:get("d3"), nil)
    e.cancel = nil
    no_problems(e.sync())
    T.truthy(e.store:get("d3"))
end)

T.case("a file deleted by hand is marked removed and not downloaded again", function()
    local e, file = synced_one()
    e.dev.files[file] = nil
    local r = e.sync()
    no_problems(r)
    local rec = e.store:get("d1")
    T.eq(rec.removed, true)
    T.eq(rec.file, nil)
    T.eq(#e.dev.built, 1)
    e.sync()
    T.eq(#e.dev.built, 1, "not downloaded again")
    e.reader:edit("d1", { location = "archive" })
    e.sync()
    T.eq(e.store:get("d1"), nil, "forgotten once it left the inbox")
end)

T.case("no_content is recorded as skipped once; another build failure is tried again", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "Empty", html = "   " }
    e.reader:add_doc{ id = "d2", title = "Broken" }
    e.dev.epub_fail.d2 = "write"
    local r = e.sync()
    T.truthy(r.ok)
    T.truthy(texts(r):find("Empty: Reader has no text for this document", 1, true))
    T.truthy(texts(r):find("Could not make the book", 1, true))
    T.eq(e.store:get("d1").skipped, "no_content")
    T.eq(e.store:get("d1").file, nil)
    T.eq(e.store:get("d2"), nil)
    T.eq(e.store:cursor("highlights_after"), nil, "a document not handled keeps the cursor")
    e.dev.epub_fail.d2 = nil
    r = e.sync()
    no_problems(r)
    T.eq(#e.dev.built, 3, "only d2 built again")
    T.truthy(e.store:get("d2").file)
    e.reader:edit("d1", { location = "archive" })
    e.sync()
    T.eq(e.store:get("d1"), nil)
end)

T.case("file names: title From author, safe for FAT, each part with its own limit, numbered when taken", function()
    local name = Sync.file_name
    T.eq(name("Slow Water", "Ann Lee"), "Slow Water From Ann Lee")
    T.eq(name('a/b\\c:d*e?"f', 'g<h>i|j'), "a b c d e f From g h i j")
    T.eq(name("  ..Dots and spaces.. ", " . Ann . "), "Dots and spaces From Ann")
    T.eq(name("tab\there\1"), "tab here")
    for _, nobody in ipairs({ "", "  ", "...", ". ." }) do
        T.eq(name("Title", nobody), "Title", "no author")
    end
    T.eq(name("..."), "Untitled")
    T.eq(name(nil, nil), "Untitled")
    T.eq(name(nil, "Ann"), "Untitled From Ann")
    local e_acute = "\195\169"
    T.eq(name(e_acute:rep(50), e_acute:rep(50)), e_acute:rep(40) .. " From " .. e_acute:rep(20))
    T.eq(name("a" .. e_acute:rep(50)), "a" .. e_acute:rep(39), "not cut inside a character")
    T.eq(name(string.rep("x", 79) .. " y", string.rep("z", 39) .. " y"),
        string.rep("x", 79) .. " From " .. string.rep("z", 39), "no trailing space after the cut")
    local e = setup()
    e.dev.files[FOLDER .. "/Same From Ann.epub"] = "a file of the owner"
    e.reader:add_doc{ id = "d1", title = "Same", author = "Ann" }
    e.reader:add_doc{ id = "d2", title = "Same", author = "Ann" }
    e.reader:add_doc{ id = "d3", title = "Same" }
    no_problems(e.sync())
    T.eq(e.store:get("d1").file, FOLDER .. "/Same From Ann (2).epub")
    T.eq(e.store:get("d2").file, FOLDER .. "/Same From Ann (3).epub")
    T.eq(e.store:get("d3").file, FOLDER .. "/Same.epub")
    -- A file on the device keeps its name whatever changes in Reader.
    e.reader:edit("d3", { title = "Other", author = "Bob" })
    no_problems(e.sync())
    T.eq(e.store:get("d3").title, "Other")
    T.eq(e.store:get("d3").file, FOLDER .. "/Same.epub")
end)

T.case("cursor: a new document older than the cursor is fetched from its created_at", function()
    local e = setup()
    local old = e.reader:now()
    local old_highlight = e.reader:tick()
    e.reader:tick(100)
    e.reader:add_doc{ id = "d1", title = "One" }
    e.reader:add_highlight("d1", "Text")
    e.sync()
    local cursor = e.store:cursor("highlights_after")
    -- A document saved long ago comes back into the inbox, with a
    -- highlight older than the cursor.
    e.reader:add_doc{ id = "d0", title = "Old", created_at = old, location = "later" }
    e.reader.docs.d0.updated_at = old
    local hid = e.reader:add_highlight("d0", "Text")
    e.reader.docs[hid].updated_at = old_highlight
    e.reader.docs.d0.location = "new"
    local r = e.sync()
    no_problems(r)
    local lists = e.reader:calls_of("list")
    T.eq(lists[5].category, "highlight")
    T.eq(lists[5].updatedAfter, old)
    T.eq(e.store:get("d0").highlights[hid].state, "pending")
    T.eq(e.store:cursor("highlights_after"), cursor, "never moves back")
end)

T.case("cursor: an unreadable sidecar with a Reader change holds and keeps the cursor", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox")
    e.sync()
    local cursor = e.store:cursor("highlights_after")
    e.reader:edit(item.rw_id, { notes = "changed in Reader" })
    e.dev.books[file].unreadable = true
    e.dev.books[file].finished = true
    local r = e.sync()
    T.truthy(texts(r):find("Could not read this book's highlights", 1, true))
    T.truthy(texts(r):find("could not be read", 1, true))
    T.eq(e.store:cursor("highlights_after"), cursor)
    e.dev.books[file].unreadable = nil
    e.dev.books[file].finished = false
    no_problems(e.sync())
    T.eq(item.note, "changed in Reader", "fetched again and applied")
    T.truthy(e.store:cursor("highlights_after") > cursor)
end)

T.case("no fetch without a cursor and without a document to fetch for", function()
    local e = setup()
    e.reader:add_doc{ id = "v1", category = "video" }
    no_problems(e.sync())
    T.eq(#e.reader:calls_of("list"), 1)
    T.eq(e.store:cursor("highlights_after"), nil)
end)

T.case("the report's counts match what happened", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One", html = "<p>alpha beta gamma delta</p>" }
    e.reader:add_doc{ id = "d2", title = "Two" }
    e.sync()
    local f1 = e.file("One")
    local a = e.dev:highlight(f1, "alpha beta", "n1")
    local b = e.dev:highlight(f1, "gamma delta")
    e.sync()
    a.note = "n2"
    e.dev:remove_item(f1, b)
    e.dev:highlight(f1, "brand new")          -- rejected
    e.dev:highlight(f1, "beta gamma")         -- created
    e.dev.books[f1].page = 21
    e.reader:add_highlight("d2", "Text of", "x") -- imported
    e.reader:edit("d2", { reading_progress = 0.25 })
    e.reader:edit("d2", { location = "later" })
    e.reader:add_doc{ id = "d3", title = "Three" }
    local r = e.sync()
    T.truthy(r.ok)
    T.same(r.sent, { links = 0, highlights = 1, notes = 1, deleted = 1, positions = 1, edits = 0, moved = 0 })
    T.same(r.taken, { documents = 1, highlights = 1, notes = 0, positions = 0 })
    T.eq(r.removed, 1, "d2 left the inbox")
    T.eq(r.pending, 0, "d2's pending highlight left with it")
    T.eq(#r.problems, 1)
    T.eq(r.problems[1].id, "d1")
    T.eq(r.problems[1].title, "One")
end)

T.case("the token never appears in a problem or progress text", function()
    local TOKEN = "TopSecretToken0123456789abcdefghijklmnop"
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    e.sync()
    e.dev:open(e.file("One"))
    e.dev:close()
    e.dev.books[e.file("One")].page = 40
    -- The real Api over a client that answers the list and fails the update
    -- with a body quoting the token.
    local answers = {
        { status = 200, body = '{"results":[{"id":"d1","title":"One","category":"article","reading_progress":0}],"nextPageCursor":null}' },
        { status = 400, body = "bad request for Token " .. TOKEN },
        { status = 500, body = "server error, token " .. TOKEN },
    }
    e.ctx.api = assert(Api.new({
        token = function() return TOKEN end,
        https = { request = function() local a = table.remove(answers, 1) a.ok = a.status < 300 a.kind = not a.ok and "status" or nil a.headers = {} return a end },
    }))
    e.store:set_cursor("highlights_after", nil)
    e.store:get("d1").highlights_fetched = true
    local r = e.sync()
    T.truthy(texts(r):find("Reader refused the reading position", 1, true))
    for _, p in ipairs(r.problems) do T.falsy(p.text:find(TOKEN, 1, true), "token in a problem") end
    for _, p in ipairs(e.progress) do T.falsy(p:find(TOKEN, 1, true), "token in progress") end
    -- And in a fatal stop.
    answers = { { status = 500, body = "token " .. TOKEN } }
    r = e.sync()
    T.eq(r.stopped.kind, "status")
    T.falsy(r.stopped.error:find(TOKEN, 1, true))
end)

T.case("position: a book never opened here takes the place Reader moved to", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    e.sync()
    T.eq(e.store:get("d1").remote_progress, nil)
    e.reader:edit("d1", { reading_progress = 0.6 })
    local r = e.sync()
    no_problems(r)
    T.eq(r.taken.positions, 1)
    T.eq(e.store:get("d1").remote_progress, 0.6)
    T.eq(#e.reader:calls_of("update"), 0, "nothing is sent for a book never opened")
    r = e.sync()
    T.eq(r.taken.positions, 0, "not counted again")
    e.dev:open(e.file("One"))
    T.eq(Sync.apply_position(e.ctx, "d1"), true)
    T.eq(e.dev.books[e.file("One")].page, 61)
end)

T.case("position: none is sent for a PDF, Reader's is still taken", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "Paper", category = "pdf" }
    e.sync()
    local file = e.file("Paper")
    e.dev:open(file)
    e.dev:close()
    e.dev.books[file].page = 41
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.positions, 0)
    T.eq(#e.reader:calls_of("update"), 0)
    -- Finished still archives it, without a position.
    e.dev.books[file].finished = true
    r = e.sync()
    no_problems(r)
    local u = e.reader:calls_of("update")
    T.same(u[#u].fields, { location = "archive" })
    T.eq(r.removed, 1)
end)

T.case("a refused update is sent again part by part: one refused field does not hold the others", function()
    local e, file = synced_one()
    e.dev.books[file].page = 41
    e.store:get("d1").edits = { tags = { "kept" }, location = "archive" }
    -- Reader refuses the whole update, then the position alone.
    e.reader:fail("update", 1, "rejected", "bad field")
    e.reader:fail("update", 2, "rejected", "reading_progress is not allowed")
    local r = e.sync()
    T.truthy(r.ok)
    T.eq(#r.problems, 1)
    T.eq(texts(r), "One: Reader refused the reading position (reading_progress is not allowed)")
    local u = e.reader:calls_of("update")
    T.eq(#u, 4, "all at once, then position, tags, move")
    T.same(u[3].fields, { tags = { "kept" } })
    T.same(u[4].fields, { location = "archive" })
    T.eq(r.sent.edits, 1)
    T.eq(r.sent.moved, 1)
    T.eq(r.sent.positions, 0)
    T.eq(r.removed, 1, "a refused position does not keep the file")
    T.eq(e.reader.docs.d1.location, "archive")
end)

T.case("a refused note of the document holds the move back, the tags still go", function()
    local e, file = synced_one()
    e.store:get("d1").edits = { tags = { "kept" }, note = "my note", location = "archive" }
    e.reader:fail("update", 1, "rejected", "bad field")
    e.reader:fail("update", 3, "rejected", "the note is too long")
    local r = e.sync()
    T.eq(texts(r), "One: Reader refused the note (the note is too long)")
    local u = e.reader:calls_of("update")
    T.eq(#u, 3, "all at once, tags, note; no move")
    T.eq(e.reader.docs.d1.location, "new")
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[file])
    local edits = e.store:get("d1").edits
    T.eq(edits.tags, nil, "the tags went through")
    T.eq(edits.note, "my note")
    T.eq(edits.location, "archive")
    T.same(e.store:get("d1").tags, { "kept" })
    -- Nothing is lost: the next sync sends the rest.
    r = e.sync()
    no_problems(r)
    T.eq(e.reader.docs.d1.notes, "my note")
    T.eq(e.reader.docs.d1.location, "archive")
    T.eq(r.removed, 1)
end)

T.case("a document without text is asked for again once Reader changed it", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "Late", html = "" }
    local r = e.sync()
    T.eq(e.store:get("d1").skipped, "no_content")
    local asked = #e.dev.built
    r = e.sync()
    no_problems(r)
    T.eq(#e.dev.built, asked, "not asked again while nothing changed")
    -- Reader finished reading the page.
    e.reader:edit("d1", { html_content = "<p>Here it is.</p>" })
    r = e.sync()
    no_problems(r)
    T.eq(r.taken.documents, 1)
    T.eq(e.store:get("d1").skipped, nil)
    T.truthy(e.dev.files[e.file("Late")])
end)

T.case("a fault in the plugin concerns one document: the others sync, its file and the cursor stay", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    e.reader:add_doc{ id = "d2", title = "Two" }
    e.sync()
    local cursor = e.store:cursor("highlights_after")
    for _, title in ipairs({ "One", "Two" }) do
        e.dev:open(e.file(title))
        e.dev:close()
    end
    e.dev.books[e.file("Two")].page = 41
    e.reader:add_highlight("d2", "Text of d2.")
    e.reader:edit("d1", { location = "archive" })
    local traces = {}
    e.ctx.log = function(text) traces[#traces + 1] = text end
    local read = e.dev.kodoc.read
    e.dev.kodoc.read = function(ui, file)
        if file == e.file("One") then error("attempt to index a nil value") end
        return read(ui, file)
    end
    local r = e.sync()
    T.truthy(r.ok, "the sync went on")
    T.truthy(texts(r):find("A fault in the plugin", 1, true))
    T.truthy(texts(r):find("attempt to index a nil value", 1, true))
    T.truthy(texts(r):find("One: A fault in the plugin", 1, true))
    T.eq(#traces, 1)
    T.truthy(traces[1]:find("stack traceback", 1, true))
    T.eq(r.sent.positions, 1, "the other document synced")
    T.eq(r.taken.highlights, 1)
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[e.file("One")], "the document that faulted keeps its file")
    T.eq(e.store:cursor("highlights_after"), cursor, "the cursor stays")
    -- Mended: the next sync finishes.
    e.dev.kodoc.read = read
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 1)
end)

T.case("seconds: ISO times in UTC and with offsets", function()
    T.eq(Sync.seconds("1970-01-01T00:00:00Z"), 0)
    T.eq(Sync.seconds("2000-03-01T00:00:00+00:00"), 951868800)
    T.eq(Sync.seconds("2000-03-01T01:00:00+01:00"), 951868800)
    T.near(Sync.seconds("2026-12-18T10:00:00.250000Z") - Sync.seconds("2026-12-18T10:00:00Z"), 0.25)
    T.eq(Sync.seconds("yesterday"), nil)
    T.same(Sync.tag_names({ b = { name = "B" }, a = { name = "A" } }), { "A", "B" })
    T.same(Sync.tag_names({ "y", "x" }), { "x", "y" })
end)

T.case("links saved on the device go to Reader first, once, and their pages come down in the same sync", function()
    local e = setup()
    e.reader:add_doc{ id = "d1", title = "One" }
    T.truthy(e.store:add_link("https://example.org/a"))
    T.truthy(e.store:add_link("https://example.org/b"))
    local r = e.sync()
    no_problems(r)
    T.eq(r.sent.links, 2)
    T.eq(r.links, 0, "none waits any more")
    T.same(e.reader:calls_of("save_url"), { "https://example.org/a", "https://example.org/b" })
    T.eq(e.reader.calls[1].method, "save_url", "before the inbox is read")
    T.eq(r.taken.documents, 3, "the document that was there and the two pages")
    T.same(e.store:links(), {})
    T.eq(e.progress[1], "Saving link 1 of 2")
    r = e.sync()
    T.eq(r.sent.links, 0)
    T.eq(#e.reader:calls_of("save_url"), 2, "not sent again")
end)

T.case("a page Reader is still fetching comes down at the sync after it has its text", function()
    local e = setup()
    e.reader.fetching = true
    e.store:add_link("https://example.org/slow")
    local r = e.sync()
    T.eq(r.sent.links, 1)
    T.eq(r.taken.documents, 0)
    T.eq(texts(r), "Saved 1: Reader is still fetching this page. It comes down at a later Sync")
    T.same(e.store:links(), {}, "the link itself is with Reader")
    local doc = e.reader.docs.saved1
    doc.html_content = "<p>The page, fetched.</p>"
    doc.updated_at = e.reader:tick()
    r = e.sync()
    no_problems(r)
    T.eq(r.taken.documents, 1)
    T.eq(#e.reader:calls_of("save_url"), 1, "saved once")
end)

T.case("a link Reader refuses is named in the report and no longer waits; the others are sent", function()
    local e = setup()
    e.store:add_link("https://example.org/broken")
    e.store:add_link("https://example.org/fine")
    e.reader:fail("save_url", 1, "rejected", "Enter a valid URL.")
    local r = e.sync()
    T.truthy(r.ok, "the sync goes on")
    T.eq(r.sent.links, 1)
    T.eq(texts(r), "Reader refused a link (Enter a valid URL.): https://example.org/broken")
    T.same(e.store:links(), {})
end)

T.case("when Reader cannot be reached the links keep waiting", function()
    local e = setup()
    e.store:add_link("https://example.org/a")
    e.store:add_link("https://example.org/b")
    e.reader:fail("save_url", 2, "status", "HTTP 502")
    local r = e.sync()
    T.falsy(r.ok)
    T.eq(r.stopped.step, "links")
    T.eq(r.sent.links, 1, "the first one went")
    T.eq(r.links, 1, "the second waits")
    T.same(e.store:links(), { "https://example.org/b" })
    r = e.sync()
    no_problems(r)
    T.eq(r.sent.links, 1)
    T.same(e.reader:calls_of("save_url"), { "https://example.org/a", "https://example.org/b", "https://example.org/b" })
end)

-- A document deleted in Reader while the device holds something new.
local STAYS = "One: It left Reader's Inbox, but holds text of yours that Reader never took."
    .. " The book stays on the device as a normal book and is not synced any more. Delete the file when you are done with it."

-- The book stays with the owner's text, said once, and no later sync
-- touches it; the record goes with the file.
local function stays_as_normal_book(e, file)
    local r = e.sync()
    T.truthy(r.ok)
    T.eq(r.removed, 0)
    T.eq(texts(r), STAYS)
    T.truthy(e.dev.files[file], "the file is there")
    local calls = #e.reader.calls
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[file], "and stays")
    T.eq(#e.reader.calls, calls + 2, "nothing about it is asked of Reader, only the two lists")
    e.dev.books[file].finished = true
    e.dev:highlight(file, "lazy dog")
    no_problems(e.sync())
    T.eq(#e.reader.calls, calls + 4, "not even once finished")
    T.truthy(e.dev.files[file])
    e.dev.files[file] = nil
    no_problems(e.sync())
    T.eq(e.store:get("d1"), nil, "forgotten once the owner deleted the file")
end

T.case("deleted in Reader: a note changed on a synced highlight keeps the book", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    no_problems(e.sync())
    item.note = "written on the train"
    e.reader:drop("d1")
    stays_as_normal_book(e, file)
    T.eq(item.note, "written on the train")
end)

T.case("deleted in Reader: a linked highlight the record does not know keeps the book for its note", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    no_problems(e.sync())
    e.store:get("d1").highlights = {}
    item.note = "written on the train"
    e.reader:drop("d1")
    stays_as_normal_book(e, file)
    T.eq(item.note, "written on the train")
end)

T.case("deleted in Reader: a document note not sent keeps the book, and the note stays readable", function()
    local e, file = synced_one()
    e.store:get("d1").edits = { note = "thoughts", tags = { "x" }, location = "archive" }
    e.reader:drop("d1")
    local check = e.store:get("d1")
    stays_as_normal_book(e, file)
    T.eq(check.note, "thoughts")
    T.eq(check.edits, nil, "nothing waits for Reader")
end)

T.case("deleted in Reader: a new highlight keeps the book, and is not listed as refused", function()
    local e, file = synced_one()
    e.dev:highlight(file, "quick brown fox")
    e.reader:drop("d1")
    local record = e.store:get("d1")
    stays_as_normal_book(e, file)
    T.eq(record.rejected, nil)
end)

T.case("deleted in Reader while the book is open: it is a normal book at once", function()
    local e, file = synced_one()
    e.dev:highlight(file, "quick brown fox")
    e.dev:open(file)
    e.reader:drop("d1")
    T.eq(texts(e.sync()), STAYS)
    e.dev:close()
    no_problems(e.sync())
    T.truthy(e.dev.files[file])
end)

T.case("deleted in Reader with nothing of the owner's waiting: the file leaves", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    no_problems(e.sync())
    -- A position, a tag and a note that was cleared are no text.
    e.dev.books[file].page = 40
    e.store:get("d1").edits = { tags = { "x" } }
    item.note = nil
    e.reader:drop("d1")
    local r = e.sync()
    T.eq(texts(r), "One: Deleted in Reader")
    T.eq(r.removed, 1)
    T.eq(e.dev.files[file], nil)
    T.eq(e.store:get("d1"), nil)
end)

T.case("only archived in Reader: what waits is sent and the file leaves", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    no_problems(e.sync())
    item.note = "second"
    e.dev:highlight(file, "lazy dog")
    e.store:get("d1").edits = { note = "thoughts" }
    e.reader:edit("d1", { location = "archive" })
    local r = e.sync()
    no_problems(r)
    T.eq(e.reader.docs[item.rw_id].notes, "second")
    T.eq(e.reader.docs.d1.notes, "thoughts")
    T.eq(#e.reader:highlights_of("d1"), 2)
    T.eq(r.removed, 1)
end)

T.case("archived in Reader with the note and tags changed on both sides: merged before the file leaves", function()
    local e = synced_one()
    e.store:get("d1").edits = { note = "from the Kobo", tags = { "kobo" } }
    e.reader:edit("d1", { location = "archive", notes = "from Reader", tags = { "reader" } })
    local r = e.sync()
    no_problems(r)
    T.eq(e.reader.docs.d1.notes, "On the Kobo:\nfrom the Kobo\n\nIn Reader:\nfrom Reader")
    T.same(Sync.tag_names(e.reader.docs.d1.tags), { "kobo", "reader" })
    T.eq(r.removed, 1)
end)

T.case("deleted in Reader after it refused a highlight: that highlight keeps the book too", function()
    local e, file = synced_one()
    e.dev:highlight(file, "words Reader does not have")
    e.sync()
    e.reader:drop("d1")
    stays_as_normal_book(e, file)
end)

T.case("Reader refuses to show a document: no proof that it was deleted, and tags, note and move wait", function()
    local e, file = synced_one()
    e.store:get("d1").edits = { note = "from the Kobo", tags = { "kobo" }, location = "archive" }
    e.reader:edit("d1", { location = "later", notes = "from Reader", tags = { "reader" } })
    e.reader:fail("list", 3, "rejected", "bad id")
    local r = e.sync()
    T.eq(r.ok, true)
    T.truthy(texts(r):find("Reader did not show its tags and note", 1, true), texts(r))
    T.eq(e.reader.docs.d1.notes, "from Reader")
    T.same(Sync.tag_names(e.reader.docs.d1.tags), { "reader" })
    T.eq(e.reader.docs.d1.location, "later", "the move goes last")
    T.truthy(e.dev.files[file])
    T.same(e.store:get("d1").edits, { note = "from the Kobo", tags = { "kobo" }, location = "archive" })
    -- The next sync gets the document: both sides are kept.
    r = e.sync()
    no_problems(r)
    T.eq(e.reader.docs.d1.notes, "On the Kobo:\nfrom the Kobo\n\nIn Reader:\nfrom Reader")
    T.same(Sync.tag_names(e.reader.docs.d1.tags), { "kobo", "reader" })
    T.eq(e.reader.docs.d1.location, "archive")
    T.eq(e.dev.files[file], nil)
end)

T.case("only the highlight deleted in Reader: its changed note keeps the book when the document leaves", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    no_problems(e.sync())
    item.note = "second"
    e.reader.docs[item.rw_id] = nil
    no_problems(e.sync())
    T.eq(e.store:get("d1").highlights[item.rw_id].state, "gone")
    T.eq(e.store:get("d1").detached, nil, "the document is still in the Inbox: it syncs on")
    e.reader:edit("d1", { location = "archive" })
    stays_as_normal_book(e, file)
end)

T.case("deleted in Reader, and the sync stops right after: the next one keeps the book all the same", function()
    local e, file = synced_one()
    e.reader:add_doc{ id = "d2", title = "Two" }
    no_problems(e.sync())
    e.dev:highlight(file, "quick brown fox")
    e.store:get("d1").edits = { note = "thoughts" }
    e.reader:drop("d1")
    e.store:get("d2").edits = { note = "x" }
    e.reader:fail("update", 1, "status", "HTTP 502")
    T.eq(e.sync().ok, false)
    T.truthy(e.dev.files[file])
    T.eq(e.store:get("d1").edits.note, "thoughts")
    stays_as_normal_book(e, file)
end)

-- One document only (ctx.only), what is sent while Wi-Fi is on.
local function send(e, id)
    e.ctx.only = id
    local r = e.sync()
    e.ctx.only = nil
    return r
end

T.case("one document: its tags, note, highlights and move go to Reader and nothing else happens", function()
    local e, file = synced_one()
    e.reader:add_doc{ id = "d2", title = "Two" }
    e.store:add_link("https://example.org/a")
    e.dev.books[file].page, e.dev.books[file].pages = 9, 10
    local item = e.dev:highlight(file, "quick brown fox", "mine")
    e.store:get("d1").edits = { tags = { "x" }, note = "thoughts", location = "archive" }
    e.reader:add_doc{ id = "d0", title = "Zero", created_at = "2020-01-01T00:00:00Z" }
    e.store:put({ id = "d0", file = file, title = "Zero", created_at = "2020-01-01T00:00:00Z", edits = { note = "other" } })
    T.truthy(Sync.waiting(e.ctx, "d1"))
    local cursor, before = e.store:cursor("highlights_after"), #e.reader.calls
    local r = send(e, "d1")
    no_problems(r)
    T.eq(r.sent.highlights, 1)
    T.eq(r.sent.edits, 1)
    T.eq(r.sent.moved, 1)
    T.truthy(item.rw_id)
    local doc = e.reader.docs.d1
    T.eq(doc.notes, "thoughts")
    T.eq(doc.location, "archive")
    T.eq(e.store:get("d0").edits.note, "other", "another document is left alone")
    local lists = e.reader:calls_of("list")
    T.truthy(lists[#lists - 1].updatedAfter > "2026", "and does not widen the fetch: " .. tostring(lists[#lists - 1].updatedAfter))
    e.store:forget("d0")
    e.reader:drop("d0")
    T.eq(doc.reading_progress or 0, 0, "the position waits for a Sync")
    T.falsy(Sync.waiting(e.ctx, "d1"))
    T.truthy(e.dev.files[file], "the file stays until a Sync")
    T.eq(e.store:get("d2"), nil, "nothing is downloaded")
    T.eq(#e.store:links(), 1)
    T.eq(e.store:cursor("highlights_after"), cursor)
    T.eq(#e.reader.calls, before + 4, "changed highlights, the document, the highlight, the update")
    -- The next Sync finds nothing left to send but does the rest.
    r = e.sync()
    no_problems(r)
    T.eq(r.sent.highlights + r.sent.edits + r.sent.moved, 0)
    T.eq(r.removed, 1)
    T.truthy(e.store:get("d2"))
end)

T.case("one document with nothing new: not a single request", function()
    local e, file = synced_one()
    e.dev:highlight(file, "quick brown fox")
    e.sync()
    local before = #e.reader.calls
    T.falsy(Sync.waiting(e.ctx, "d1"))
    no_problems(send(e, "d1"))
    T.eq(#e.reader.calls, before)
    T.falsy(Sync.waiting(e.ctx, "nobody"))
    e.store:get("d1").edits = { note = "x" }
    e.dev.files[file] = nil
    T.falsy(Sync.waiting(e.ctx, "d1"), "the file is gone: left to a Sync")
    send(e, "d1")
    T.truthy(e.store:get("d1"))
end)

T.case("one document: a note changed on both sides is merged, tags too", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "first")
    e.sync()
    e.reader:edit(item.rw_id, { notes = "from the computer" })
    e.reader:edit("d1", { notes = "Reader's own" })
    item.note = "from the Kobo"
    e.store:get("d1").edits = { note = "the Kobo's own" }
    no_problems(send(e, "d1"))
    for _, note in ipairs({ item.note, e.reader.docs[item.rw_id].notes }) do
        T.truthy(note:find("from the computer", 1, true) and note:find("from the Kobo", 1, true), note)
    end
    local note = e.reader.docs.d1.notes
    T.truthy(note:find("Reader's own", 1, true) and note:find("the Kobo's own", 1, true), note)
end)

T.case("one document: Reader refuses to show it: a highlight goes, the changed tags wait", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox")
    e.store:get("d1").edits = { tags = { "kobo" } }
    e.reader:edit("d1", { tags = { "reader" } })
    e.reader:fail("list", 2, "rejected", "bad id")
    send(e, "d1")
    T.truthy(item.rw_id)
    T.same(Sync.tag_names(e.reader.docs.d1.tags), { "reader" })
    T.eq(Sync.waiting(e.ctx, "d1"), 1)
    no_problems(send(e, "d1"))
    T.same(Sync.tag_names(e.reader.docs.d1.tags), { "kobo", "reader" })
    T.falsy(Sync.waiting(e.ctx, "d1"))
end)

T.case("one document: a failure or a deleted document leaves everything waiting for the next Sync", function()
    local e, file = synced_one()
    local item = e.dev:highlight(file, "quick brown fox", "mine")
    e.store:get("d1").edits = { note = "thoughts" }
    e.reader:fail("create_highlight", 1, "connect")
    local r = send(e, "d1")
    T.falsy(r.ok)
    T.truthy(Sync.waiting(e.ctx, "d1"))
    T.eq(item.rw_id, nil)
    T.eq(e.store:get("d1").edits.note, "thoughts")
    e.reader:drop("d1")
    send(e, "d1")
    T.truthy(e.dev.files[file])
    T.eq(e.store:get("d1").edits.note, "thoughts")
    stays_as_normal_book(e, file)
end)

-- Reader answers 404 for something in a document it has.
T.case("a 404 while Reader has the document: the highlight waits, the next sync sends it", function()
    for _, only in ipairs({ false, true }) do
        local e, file = synced_one()
        local item = e.dev:highlight(file, "quick brown fox", "mine")
        e.store:get("d1").edits = { location = "archive" }
        e.reader:fail("create_highlight", 1, "gone")
        local r = only and send(e, "d1") or e.sync()
        T.truthy(r.ok)
        T.eq(e.store:get("d1").detached, nil)
        T.eq(e.store:get("d1").rejected, nil)
        T.eq(e.reader.docs.d1.location, "new", "not moved without its highlight")
        T.truthy(texts(r):find("One: Reader did not take a highlight, although it has the document", 1, true), texts(r))
        T.truthy(Sync.waiting(e.ctx, "d1"))
        r = e.sync()
        no_problems(r)
        T.eq(r.sent.highlights, 1)
        T.truthy(item.rw_id)
        T.eq(r.removed, 1)
    end
end)

T.case("a 404 for the update while Reader has the document: the edits wait", function()
    local e, file = synced_one()
    e.store:get("d1").edits = { note = "thoughts", tags = { "x" } }
    for i = 1, 3 do e.reader:fail("update", i, "gone") end
    local r = e.sync()
    T.truthy(r.ok)
    T.eq(e.store:get("d1").detached, nil)
    T.truthy(e.dev.files[file])
    T.same(e.store:get("d1").edits, { note = "thoughts", tags = { "x" } })
    no_problems(e.sync())
    T.eq(e.reader.docs.d1.notes, "thoughts")
end)

T.case("a book kept as a normal one is synced again once its document is in the Inbox, and loses nothing", function()
    local e, file = synced_one()
    local same = e.dev:highlight(file, "The quick", "same")
    local changed = e.dev:highlight(file, "brown fox", "first")
    local dropped = e.dev:highlight(file, "jumps over", "gone there")
    no_problems(e.sync())
    -- As v0.3.0 left it after one 404 for a new highlight.
    local new = e.dev:highlight(file, "lazy dog", "new")
    changed.note = "changed here"
    e.reader:edit(changed.rw_id, { notes = "changed there" })
    e.reader:edit("d1", { notes = "Reader's note" })
    e.reader.docs[dropped.rw_id] = nil
    dropped.note = "changed after"
    local record = e.store:get("d1")
    record.detached, record.note, record.highlights = true, "the Kobo's note", nil
    local r = e.sync()
    T.truthy(r.ok)
    T.eq(texts(r), "One: It is in Reader's Inbox, so it is synced again.")
    T.eq(record.detached, nil)
    T.truthy(new.rw_id)
    T.eq(e.reader.docs[new.rw_id].notes, "new")
    T.eq(same.note, "same")
    for _, note in ipairs({ changed.note, e.reader.docs[changed.rw_id].notes }) do
        T.truthy(note:find("changed here", 1, true) and note:find("changed there", 1, true), note)
    end
    local note = e.reader.docs.d1.notes
    T.truthy(note:find("the Kobo's note", 1, true) and note:find("Reader's note", 1, true), note)
    no_problems(e.sync())
    -- Archived: the note Reader never took still keeps the file.
    e.reader:edit("d1", { location = "archive" })
    r = e.sync()
    T.eq(r.removed, 0)
    T.truthy(e.dev.files[file])
    T.eq(e.store:get("d1").detached, true)
    T.eq(dropped.note, "changed after")
end)

-- A library of three documents. e.inbox(answer) changes Reader's answer
-- about the Inbox, e.now is the device's clock.
local function three()
    local e = setup()
    e.now = 1800000000
    e.ctx.time = function() return e.now end
    for i = 1, 3 do e.reader:add_doc{ id = "d" .. i, title = "T" .. i } end
    no_problems(e.sync())
    local list = e.reader.list
    function e.inbox(answer)
        e.reader.list = answer and function(self, params)
            local r = list(self, params)
            return params.location == "new" and answer(r) or r
        end or nil
    end
    function e.files()
        local names = {}
        for i = 1, 3 do names[i] = e.dev.files[e.file("T" .. i)] and "T" .. i or "-" end
        return table.concat(names, " ")
    end
    return e
end

T.case("an Inbox answer with fewer documents than its count removes nothing that is still there", function()
    local e = three()
    e.inbox(function(r) table.remove(r.results, 2) return r end)
    local r = e.sync()
    T.truthy(r.ok)
    T.eq(r.removed, 0)
    T.eq(e.files(), "T1 T2 T3")
    T.eq(texts(r), "Reader's answer about the Inbox looked incomplete, so 1 document stays on the device for now.")
    e.inbox(nil)
    no_problems(e.sync())
    T.eq(e.store:get("d2").missing_since, nil)
end)

T.case("an empty Inbox answer removes nothing that is still there", function()
    local e = three()
    e.inbox(function() return { ok = true, results = {}, count = 0 } end)
    T.eq(e.sync().removed, 0)
    T.eq(e.files(), "T1 T2 T3")
end)

T.case("an Inbox emptied on purpose empties the device in the same sync", function()
    local e = three()
    e.reader:edit("d1", { location = "archive" })
    e.reader:edit("d2", { location = "later" })
    e.reader:edit("d3", { location = "feed" })
    local r = e.sync()
    no_problems(r)
    T.eq(r.removed, 3)
    T.eq(e.files(), "- - -")
end)

T.case("documents archived on the device itself need no second question", function()
    local e = three()
    for i = 1, 3 do e.store:get("d" .. i).edits = { location = "archive" } end
    local before = #e.reader.calls
    local r = e.sync()
    no_problems(r)
    T.eq(r.removed, 3)
    T.eq(#e.reader.calls, before + 5, "two lists and three updates")
end)

T.case("a count that means something else blocks nothing: what left goes, what was deleted goes after a day", function()
    local e = three()
    e.inbox(function(r) r.count = 1134 return r end)
    e.reader:edit("d1", { location = "archive" })
    e.reader:drop("d2")
    local r = e.sync()
    T.eq(r.removed, 1)
    T.eq(e.files(), "- T2 T3")
    -- Asked again soon after, by an owner who wonders: still there.
    e.now = e.now + 3600
    T.eq(e.sync().removed, 0)
    T.eq(e.files(), "- T2 T3")
    e.now = e.now + 24 * 3600
    r = e.sync()
    no_problems(r)
    T.eq(r.removed, 1)
    T.eq(e.files(), "- - T3")
end)

T.case("Reader answers with nothing at all, twice: nothing leaves and nothing is let go", function()
    local e = three()
    e.dev:open(e.file("T1"))
    e.dev:close()
    e.dev:highlight(e.file("T1"), "T1")
    e.store:get("d2").edits = { note = "thoughts" }
    local list = e.reader.list
    e.reader.list = function() return { ok = true, results = {}, count = 0 } end
    for _ = 1, 2 do
        T.eq(e.sync().removed, 0)
        T.eq(e.files(), "T1 T2 T3")
        T.eq(e.store:get("d2").detached, nil)
    end
    T.eq(e.store:get("d2").edits.note, "thoughts")
    -- The clock was set back meanwhile: the day starts again.
    e.now = e.now - 100 * 24 * 3600
    T.eq(e.sync().removed, 0)
    e.now = e.now + 3600
    T.eq(e.sync().removed, 0)
    e.reader.list = list
    e.sync()
    T.eq(e.reader.docs.d2.notes, "thoughts")
    T.eq(e.files(), "T1 T2 T3")
end)

T.case("many documents left in Reader and only one stays: no question asked", function()
    local e = three()
    e.reader:edit("d1", { location = "archive" })
    e.reader:drop("d2")
    local before = #e.reader.calls
    local r = e.sync()
    no_problems(r)
    T.eq(r.removed, 2)
    T.eq(#e.reader.calls, before + 2)
end)

T.case("one document in pieces: a stop comes after a change was sent, never before, and the rest follows", function()
    local words = {}
    for i = 1, 40 do words[i] = "word" .. i .. " here" end
    local e, file = synced_one("<p>" .. table.concat(words, ". ") .. ".</p>")
    for i = 1, 40 do e.dev:highlight(file, words[i], "note " .. i) end
    e.store:get("d1").edits = { note = "thoughts" }
    T.eq(Sync.waiting(e.ctx, "d1"), 41)
    -- The time is always up: the smallest piece there is.
    e.ctx.cancelled = function(written) return written == true end
    for left = 40, 1, -1 do
        local before = #e.reader.calls
        local r = send(e, "d1")
        T.eq(r.stopped.kind, "cancelled")
        T.eq(#e.reader.calls, before + 3, "changed highlights, the document, one highlight")
        T.eq(Sync.waiting(e.ctx, "d1"), left)
    end
    T.truthy(send(e, "d1").ok)
    T.eq(Sync.waiting(e.ctx, "d1"), nil)
    T.eq(#e.reader:highlights_of("d1"), 40)
    T.eq(e.reader.docs.d1.notes, "thoughts")
    for _, item in ipairs(e.dev.books[file].items) do T.truthy(item.rw_id) end
end)
