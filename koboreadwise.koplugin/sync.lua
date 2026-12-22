--[[
The sync engine: runs the steps of "The sync steps" in the README in order
and returns a report. Everything from outside comes in through ctx, so
tests pass a fake Reader account and a fake KOReader side:

  api        an Api (api.lua); it waits out 429 answers itself
  store      a Store (store.lua)
  settings   get("folder"), skips(category)
  kodoc      the Kodoc module (default koboreadwise.kodoc)
  epub, zip  the Epub module (default koboreadwise.epub) and the zip writer
             for Epub.build
  fetch(url, max_bytes)  a picture's bytes, or nil and an error
  fs         mode(path), make_dir(path), and rename, remove for Epub.build
  ui         ReaderUI or FileManager, only handed on to kodoc (may be nil)
  progress(text)  optional
  cancelled(written)  optional: true to stop here; written is true once
             this run has sent Reader a change
  log(text)  optional: the trace of a fault in the plugin's own code
  time()     optional: the device's clock (default os.time)
  only       optional: the id of one document. Then what the owner changed
             in it is sent and nothing else happens: no links, no inbox, no
             download, no file removed, no reading position moved.

Sync.run(ctx) -> report (see new_report)
Sync.waiting(ctx, id) -> how many changes the owner made in that document
             that Reader does not have yet (its tags, note and place are
             one), nil when none
Sync.place_pending(ctx, id) -> { placed, unplaced }
Sync.apply_position(ctx, id) -> true when it went to another page
The last two are what also happens when a book is opened; they never
touch the network.

A failure of kind "rejected" (400) or "gone" (404) concerns one thing: it
is noted and the sync goes on. Any other kind is fatal: the sync stops at
once, the store is saved, and the next run picks up, because every step
is safe to repeat. Stopping is an error({ sync_stop = ... }) caught in
Sync.run, so the steps read straight through.

The highlights cursor moves only at the end of a run that handled every
document: a run that stops early, or leaves a fetched change unapplied,
fetches the same highlights again next time.
]]

local Api = require("koboreadwise.api")
local Highlights = require("koboreadwise.highlights")
local Placement = require("koboreadwise.placement")
local Position = require("koboreadwise.position")

local Sync = {}

Sync.PAGE = 100
-- Characters of a passage or a title quoted in a problem line.
Sync.QUOTE_CHARS = 60
-- Bytes of the title and of the author in a file name.
Sync.TITLE_BYTES = 80
Sync.AUTHOR_BYTES = 40
-- Bytes of the passage and of Reader's reason kept in rejected.
Sync.REASON_CHARS = 120
-- Seconds a document must be missing in Reader before its file goes, when
-- the Inbox answers are doubtful (left).
Sync.MISSING = 24 * 3600

-- Why a highlight from Reader is not in the book, by Placement.find's
-- kinds. The one wording for the report and the menu.
Sync.UNPLACED = {
    not_found = "not found in the text",
    ambiguous = "found more than once",
    mismatch = "the text here differs from Reader's",
    invalid = "it has no text",
}

local function prepare(ctx)
    local c = {}
    for k, v in pairs(ctx) do
        c[k] = v
    end
    c.kodoc = c.kodoc or require("koboreadwise.kodoc")
    c.epub = c.epub or require("koboreadwise.epub")
    c.progress = c.progress or function() end
    c.cancelled = c.cancelled or function() return false end
    c.time = c.time or os.time
    return c
end

local function is_continuation(s, i)
    local b = s:byte(i)
    return b ~= nil and b >= 0x80 and b < 0xC0
end

-- The first `bytes` bytes of s, never cutting a UTF-8 character.
local function cut_utf8(s, bytes)
    if #s <= bytes then
        return s
    end
    local cut = bytes
    while cut > 0 and is_continuation(s, cut + 1) do
        cut = cut - 1
    end
    return s:sub(1, cut)
end

-- text on one line, at most n bytes, "..." when cut.
local function quote(text, n)
    text = tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    local cut = cut_utf8(text, n or Sync.QUOTE_CHARS)
    return cut == text and text or cut .. "..."
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function same_note(a, b)
    return trim(a) == trim(b)
end

-- Days since 1970-01-01 of a civil date (Howard Hinnant's algorithm), so
-- Reader's times turn into seconds without the device's time zone.
local function days_from_civil(y, m, d)
    if m <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

-- Seconds since the epoch of an ISO 8601 time as Reader sends it
-- ("2026-12-18T10:00:00.123456Z", or with an offset), nil when it is not
-- one. Only for comparing; the original string is what is sent.
function Sync.seconds(iso)
    if type(iso) ~= "string" then
        return nil
    end
    local y, mo, d, h, mi, s, zone = iso:match("^(%d%d%d%d)-(%d%d)-(%d%d)[T ](%d%d):(%d%d):(%d%d%.?%d*)(.*)$")
    if not y then
        return nil
    end
    local t = days_from_civil(tonumber(y), tonumber(mo), tonumber(d)) * 86400
        + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
    local sign, oh, om = zone:match("^([+-])(%d%d):?(%d%d)$")
    if sign then
        local offset = tonumber(oh) * 3600 + tonumber(om) * 60
        t = sign == "+" and t - offset or t + offset
    end
    return t
end

-- Reader's tags (an object keyed by tag key with { name } values, or a
-- list of names) as a sorted list of names.
function Sync.tag_names(tags)
    local set, out = {}, {}
    for k, v in pairs(type(tags) == "table" and tags or {}) do
        local name = type(v) == "table" and (v.name or (type(k) == "string" and k)) or v
        if type(name) == "string" and name ~= "" and not set[name] then
            set[name] = true
            out[#out + 1] = name
        end
    end
    table.sort(out)
    return out
end

local function as_set(list)
    local s = {}
    for _, v in ipairs(list or {}) do
        s[v] = true
    end
    return s
end

-- Three way merge of tag lists: Reader's current tags, plus what the
-- device's edit added to the last seen ones, minus what it removed.
local function merge_tags(base, edit, reader)
    local b, e, out = as_set(base), as_set(edit), as_set(reader)
    for name in pairs(e) do
        if not b[name] then out[name] = true end
    end
    for name in pairs(b) do
        if not e[name] then out[name] = nil end
    end
    local list = {}
    for name in pairs(out) do
        list[#list + 1] = name
    end
    table.sort(list)
    return list
end

local function same_list(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- text as a part of a file name on a FAT file system: no / \ : * ? " < > |
-- or control characters, no leading or trailing dots and spaces, at most
-- `bytes` bytes cut at a character boundary. May be empty.
local function name_part(text, bytes)
    local function strip(s)
        return (s:gsub("^[%. ]+", ""):gsub("[%. ]+$", ""))
    end
    local part = tostring(text or ""):gsub('[%c/\\:%*%?"<>|]', " "):gsub("%s+", " ")
    return strip(cut_utf8(strip(part), bytes))
end

--[[
The file name of a document, without ".epub": "{title} From {author}",
the title alone when there is no author, "Untitled" for no title. Each part
has its own limit, so a long title does not push the author out.
]]
function Sync.file_name(title, author)
    local name, by = name_part(title, Sync.TITLE_BYTES), name_part(author, Sync.AUTHOR_BYTES)
    if name == "" then
        name = "Untitled"
    end
    return by == "" and name or name .. " From " .. by
end

-- folder/<file name>.epub for a new document, with " (2)", " (3)" when the
-- file exists or another record uses that path. A file that is there keeps
-- its name for good: kobo-draw's page notes name their book by its path, and
-- Draw could not open them from its list any more after a rename.
local function file_path(run, folder, doc)
    local used = {}
    for _, record in run.store:each() do
        if record.file then used[record.file] = true end
    end
    local base = folder .. "/" .. Sync.file_name(doc.title, doc.author)
    local path, n = base .. ".epub", 1
    while used[path] or run.ctx.fs.mode(path) ~= nil do
        n = n + 1
        path = base .. " (" .. n .. ").epub"
    end
    return path
end

local function new_report()
    return {
        ok = true,
        stopped = nil,
        sent = { links = 0, highlights = 0, notes = 0, deleted = 0, positions = 0, edits = 0, moved = 0 },
        taken = { documents = 0, highlights = 0, notes = 0, positions = 0 },
        placed = 0, unplaced = 0, pending = 0, links = 0,
        removed = 0,
        problems = {},
    }
end

-- One line of the report's "to look at": the document it concerns (the
-- screen shows its title before the text, so the text does not name it).
local function problem(run, item, text)
    local p = run.report.problems
    p[#p + 1] = { id = item and item.id, title = item and item.title, text = text }
end

local function title_of(item)
    return quote(item and item.title or "Untitled")
end

local function stop(kind, err, step)
    error({ sync_stop = { kind = kind, error = err, step = step } }, 0)
end

local function check_cancel(run, step)
    if run.ctx.cancelled(run.written) then
        stop("cancelled", "cancelled", step)
    end
end

--[[
Runs one document's part of a step. A stop passes through. A fault in
the plugin's own code concerns this document only: it is noted, the
document is not confirmed (so its file stays), the cursor stays, and the
sync goes on with the next document.
]]
local function guarded(run, item, fn)
    local ok, err = xpcall(fn, function(e)
        if type(e) == "table" then
            return e
        end
        return debug.traceback(tostring(e), 2)
    end)
    if ok then
        return
    end
    if type(err) == "table" and err.sync_stop then
        error(err, 0)
    end
    err = tostring(err)
    if run.ctx.log then
        run.ctx.log(err)
    end
    run.unhandled = true
    run.confirmed[item.id] = nil
    problem(run, item, "A fault in the plugin (" .. quote(err:match("^[^\n]*"), Sync.REASON_CHARS) .. ")")
end

-- One request: cancel is asked first, a fatal failure stops the sync.
-- Returns the result, which is ok or of kind rejected or gone.
local function request(run, step, fn)
    check_cancel(run, step)
    local r = fn()
    if not r.ok and r.kind ~= "rejected" and r.kind ~= "gone" then
        stop(r.kind or "error", r.error or r.kind or "the request failed", step)
    end
    return r
end

-- A request that changes something in Reader.
local function write(run, step, fn)
    local r = request(run, step, fn)
    run.written = true
    return r
end

local function save(run)
    local ok, err = run.store:save()
    if not ok then
        stop("save", "the library could not be saved: " .. tostring(err), "documents")
    end
end

--[[
Sends the links the owner saved for Reader (Store:links), before the inbox
is read, so that a page Reader has already made a document of comes down
in this same sync (Reader fetches a saved page on its own time, so it
can also be a later one; download() says so). A link is taken off the
list once Reader has it. One that Reader refuses is taken off too and named in the report: it would be
refused again. Any other failure stops the sync with the links still
waiting.
]]
local function send_links(run)
    local waiting = {}
    for i, url in ipairs(run.store:links()) do
        waiting[i] = url
    end
    for i, url in ipairs(waiting) do
        run.ctx.progress(string.format("Saving link %d of %d", i, #waiting))
        local r = write(run, "links", function() return run.ctx.api:save_url(url) end)
        run.store:remove_link(url)
        if r.ok then
            run.report.sent.links = run.report.sent.links + 1
            run.saved[r.id] = true
        else
            problem(run, nil, "Reader refused a link (" .. quote(r.error or r.kind, Sync.REASON_CHARS) .. "): " .. url)
        end
    end
end

-- Every page of a list; any failure stops the sync, a list cut short
-- being nothing to decide on. Also returns the largest count Reader gave.
local function list_all(run, step, params)
    local out, cursor, count = {}, nil, 0
    repeat
        params.pageCursor = cursor
        local r = request(run, step, function() return run.ctx.api:list(params) end)
        if not r.ok then
            stop(r.kind, r.error, step)
        end
        for _, doc in ipairs(r.results) do
            out[#out + 1] = doc
        end
        if r.next ~= nil and r.next == cursor then
            stop("bad_reply", "Reader's list repeats a page", step)
        end
        cursor = r.next
        count = math.max(count, r.count or 0)
    until cursor == nil
    return out, count
end

--[[
Step 1. Sets run.doubt when the answer may be incomplete: it has fewer
documents than Reader's own count, or none while several documents of the
library would have to leave. Nobody has checked what the count means on
every account, so this only makes remove_left ask about each document.
]]
local function list_inbox(run)
    run.ctx.progress("Reading the inbox")
    local listed, count = list_all(run, "list", { location = "new", limit = Sync.PAGE })
    local ids, distinct = {}, 0
    for _, doc in ipairs(listed) do
        if type(doc) == "table" and doc.id ~= nil and not ids[doc.id] then
            ids[doc.id], distinct = true, distinct + 1
        end
        if type(doc) == "table" and type(doc.id) == "string" and doc.parent_id == nil
                and doc.category ~= "highlight" and doc.category ~= "note" then
            if not run.inbox[doc.id] then
                run.order[#run.order + 1] = doc
            end
            run.inbox[doc.id] = doc
        end
    end
    for _, doc in ipairs(run.order) do
        local record = run.store:get(doc.id)
        if record then
            record.missing_since = nil
        end
        -- A document Reader had no text for is asked for again once Reader
        -- changed it (it may have been saved a moment before the sync).
        local again = record and record.skipped and record.updated_at ~= doc.updated_at
        if (not record or again) and not run.ctx.settings:skips(doc.category) then
            run.to_download[#run.to_download + 1] = doc
        end
    end
    local leaving = 0
    for id, record in run.store:each() do
        if record.file and not record.detached and not run.inbox[id] then
            leaving = leaving + 1
        end
    end
    run.doubt = distinct < count or (#run.order == 0 and leaving > 1)
end

-- Reader's copy of one document, or nil and whether Reader answered that it
-- has none (a 400 is no such answer). Asked for once in a sync.
local function ask(run, step, id)
    local a = run.asked[id]
    if not a then
        local r = request(run, step, function() return run.ctx.api:list{ id = id } end)
        local copy = r.ok and r.results[1] or nil
        a = { copy = copy, gone = r.kind == "gone" or (r.ok and copy == nil) }
        run.asked[id] = a
    end
    return a.copy, a.gone
end

--[[
A book kept as a normal one (detach) whose document is in the inbox is
synced again: the owner moved it back, or v0.3.0 took one 404 for a deleted
document. What was agreed with Reader is not known any more, so
everything is compared from nothing, which keeps the text of both sides:
all of Reader's highlights are fetched again, those linked on the device
count as gone from Reader until that fetch shows them, and the note on the
document is an edit.
]]
local function attach_again(run)
    local ctx = run.ctx
    for id, record in run.store:each() do
        if record.detached and run.inbox[id] and ctx.fs.mode(record.file) ~= nil then
            local state = ctx.kodoc.read(ctx.ui, record.file)
            if state.ok then
                record.detached, record.highlights_fetched, record.highlights = nil, nil, {}
                for _, h in ipairs(state.highlights) do
                    if h.rw_id ~= nil then
                        record.highlights[h.rw_id] = { text = h.text, note = "", state = "gone" }
                    end
                end
                if trim(record.note) ~= "" then
                    record.edits, record.note = { note = record.note }, ""
                end
                problem(run, record, "It is in Reader's Inbox, so it is synced again.")
            end
        end
    end
end

-- Step 2. Sets run.fetched (Reader highlights by parent id), run.fetch_for
-- (the documents this fetch covers) and run.new_cursor.
local function fetch_highlights(run)
    local cursor = run.store:cursor("highlights_after")
    local since, since_s = cursor, Sync.seconds(cursor)
    local everything = false
    local function cover(id, created_at)
        run.fetch_for[id] = true
        local s = Sync.seconds(created_at)
        if not s then
            -- Without its time the only safe bound is none.
            everything = true
        elseif not since_s or s < since_s then
            since, since_s = created_at, s
        end
    end
    local only = run.ctx.only
    for id, record in run.store:each() do
        if record.file and not record.detached and record.highlights_fetched ~= true and (not only or id == only) then
            cover(id, record.created_at)
        end
    end
    for _, doc in ipairs(run.to_download) do
        cover(doc.id, doc.created_at)
    end
    if since == nil and not everything then
        return
    end
    run.ctx.progress("Fetching highlights from Reader")
    local results = list_all(run, "highlights", {
        category = "highlight", updatedAfter = not everything and since or nil, limit = Sync.PAGE,
    })
    local newest, newest_s = cursor, Sync.seconds(cursor)
    for _, doc in ipairs(results) do
        if type(doc) == "table" then
            local h = Api.highlight(doc)
            if h.parent_id ~= nil then
                run.fetched[h.parent_id] = run.fetched[h.parent_id] or {}
                table.insert(run.fetched[h.parent_id], h)
            end
            local s = Sync.seconds(h.updated_at)
            if s and (not newest_s or s > newest_s) then
                newest, newest_s = h.updated_at, s
            end
        end
    end
    run.fetched_done = true
    run.new_cursor = newest or since
end

--[[
Places the record's pending highlights in the open book (3.3). Returns
{ placed, unplaced, changed (the book was written to), lines (problem
texts) }. Shared by Sync.run and Sync.place_pending.
]]
local function place(ctx, record)
    local out = { placed = 0, unplaced = 0, changed = false, lines = {} }
    local book = ctx.kodoc.book(ctx.ui, record.text_length)
    if not book then
        return out
    end
    local ids = {}
    for hid, entry in pairs(record.highlights or {}) do
        if entry.state == "pending" then ids[#ids + 1] = hid end
    end
    table.sort(ids)
    for _, hid in ipairs(ids) do
        local entry = record.highlights[hid]
        local ratio = (entry.offset and record.text_length and record.text_length > 0)
            and entry.offset / record.text_length or nil
        local found = Placement.find{ text = entry.text, offset_ratio = ratio, book = book }
        if found.ok then
            local r = ctx.kodoc.add(ctx.ui, record.file, {
                pos0 = found.pos0, pos1 = found.pos1, text = found.text, note = entry.note, rw_id = hid,
            })
            if r.ok or r.kind == "exists" then
                entry.state, entry.reason = "placed", nil
                out.placed = out.placed + 1
                out.changed = out.changed or r.ok
            else
                out.lines[#out.lines + 1] = "KOReader could not add a highlight (" .. tostring(r.error or r.kind)
                    .. "): " .. quote(entry.text)
            end
        else
            entry.state, entry.reason = "unplaced", found.kind
            out.unplaced = out.unplaced + 1
            out.lines[#out.lines + 1] = "A highlight from Reader was not placed ("
                .. (Sync.UNPLACED[found.kind] or tostring(found.kind)) .. "): " .. quote(entry.text)
        end
    end
    return out
end

-- The "take" of a position: go there now when the book is open, else keep
-- it for when it is opened. Returns whether the book now agrees with it,
-- and whether that changed the page shown.
local function take_position(ctx, record, value)
    if ctx.kodoc.is_open(ctx.ui, record.file) then
        local r = ctx.kodoc.jump(ctx.ui, value)
        if r.ok then
            record.progress = value
            record.remote_progress = nil
            return true, r.moved ~= false
        end
    end
    record.remote_progress = value
    return false, false
end

-- A kodoc change: true when done; otherwise a problem, the document is
-- not confirmed, and the cursor stays (a fetched change was not applied).
local function kodoc_ok(run, d, record, r, what)
    if r.ok then
        d.touched = true
        return true
    end
    problem(run, record, "KOReader could not " .. what .. " (" .. tostring(r.error or r.kind) .. ")")
    d.failed = true
    run.unhandled = true
    return false
end

local function set_notes(run, d, record, keys, note)
    for _, key in ipairs(keys or {}) do
        if not kodoc_ok(run, d, record, run.ctx.kodoc.set_note(run.ctx.ui, record.file, key, note), "set a note") then
            return false
        end
    end
    return true
end

local function link_keys(run, d, record, keys, rid)
    for _, key in ipairs(keys or {}) do
        if not kodoc_ok(run, d, record, run.ctx.kodoc.link(run.ctx.ui, record.file, key, rid), "link a highlight") then
            return false
        end
    end
    return true
end

-- The highlight actions of highlights.lua, carried out. d is the
-- document's run state: failed, rejected, touched, there when this sync has
-- seen the document in Reader, and gone when Reader does not have it any
-- more. A 404 for something in a document that is there says nothing about
-- the document: that thing waits for the next sync.
local ACT = {}

function ACT.link(run, d, id, record, a)
    if link_keys(run, d, record, a.keys, a.id) then
        record.highlights[a.id] = { text = a.text, note = a.note, offset = a.offset, state = "placed" }
    end
end

function ACT.create(run, d, id, record, a)
    local r = write(run, "highlights", function()
        -- create_highlight applies Api.passage itself.
        return run.ctx.api:create_highlight{ parent_id = id, content = a.text, notes = a.note }
    end)
    if r.kind == "gone" then
        if d.there then
            problem(run, record, "Reader did not take a highlight, although it has the document. It is tried again: "
                .. quote(a.text))
            d.failed = true
        else
            d.gone = true
        end
        return
    end
    if not r.ok then
        record.rejected = record.rejected or {}
        for _, key in ipairs(a.keys) do
            record.rejected[key] = { text = quote(a.text, Sync.REASON_CHARS),
                reason = quote(r.error or r.kind, Sync.REASON_CHARS) }
        end
        d.rejected = true
        problem(run, record, "Reader could not find this passage: " .. quote(a.text))
        return
    end
    run.report.sent.highlights = run.report.sent.highlights + 1
    -- Reader has it now, so the record says so even when a link fails:
    -- the next plan links the device highlight by its text.
    link_keys(run, d, record, a.keys, r.id)
    record.highlights[r.id] = Highlights.after_create(record.highlights[r.id], { text = a.text, note = a.note }, r)
end

local function send_note(run, d, id, record, a)
    local entry = record.highlights[a.id]
    if not entry then return end -- its link failed just before
    local r = write(run, "highlights", function() return run.ctx.api:update(a.id, { notes = a.note }) end)
    if not r.ok then
        if r.kind == "gone" then
            entry.state = "gone"
        else
            problem(run, record, "Reader refused a note (" .. quote(r.error) .. "): " .. quote(entry.text))
            d.failed = true
        end
        return
    end
    run.report.sent.notes = run.report.sent.notes + 1
    if set_notes(run, d, record, a.keys, a.note) then
        entry.note = a.note
    end
end
ACT.send_note = send_note
ACT.merge_note = send_note

function ACT.take_note(run, d, id, record, a)
    local entry = record.highlights[a.id]
    if not entry then return end
    if set_notes(run, d, record, a.keys, a.note) then
        entry.note = a.note
        run.report.taken.notes = run.report.taken.notes + 1
    end
end

function ACT.delete_there(run, d, id, record, a)
    local r = write(run, "highlights", function() return run.ctx.api:delete(a.id) end)
    if r.ok then
        record.highlights[a.id] = nil
        run.report.sent.deleted = run.report.sent.deleted + 1
    else
        problem(run, record, "Reader refused to delete a highlight (" .. quote(r.error) .. ")")
        d.failed = true
    end
end

function ACT.import(run, d, id, record, a)
    record.highlights[a.id] = { text = a.text, note = a.note, offset = a.offset, state = "pending" }
    run.report.taken.highlights = run.report.taken.highlights + 1
end

function ACT.hold(run, d, id, record, a)
    local entry = record.highlights[a.id] or {}
    problem(run, record, "A highlight was changed in Reader but this book's highlights could not be read: "
        .. quote(entry.text))
    d.failed = true
    if a.refetch then
        run.refetch = true
    end
end

function ACT.forget(run, d, id, record, a)
    record.highlights[a.id] = nil
end

-- What Highlights.plan makes of one document, `there` being Reader's
-- changed highlights (nil when none were fetched). A passage Reader
-- refused before is not sent again.
local function plan(record, state, there)
    local out = {}
    for _, a in ipairs(Highlights.plan{
        known = record.highlights,
        here = state and state.known and state.highlights or nil,
        there = there,
        lost = (state and state.known and not state.linked) or false,
    }) do
        if not (a.op == "create" and record.rejected and record.rejected[a.key]) then
            out[#out + 1] = a
        end
    end
    return out
end

-- The actions that bring something of the owner's to Reader.
local SENDS = { link = true, create = true, send_note = true, delete_there = true }

-- How many of them wait.
local function highlights_wait(record, state)
    local n = 0
    for _, a in ipairs(plan(record, state)) do
        if SENDS[a.op] then n = n + 1 end
    end
    return n
end

-- 3.2
local function sync_highlights(run, d, id, record, state)
    local here = state and state.known and state.highlights or nil
    record.highlights = record.highlights or {}
    -- A rejected highlight the owner has since deleted no longer keeps
    -- the file.
    if here and record.rejected then
        local present = {}
        for _, h in ipairs(here) do present[h.key] = true end
        for key in pairs(record.rejected) do
            if not present[key] then record.rejected[key] = nil end
        end
        if next(record.rejected) == nil then record.rejected = nil end
    end
    for _, a in ipairs(plan(record, state, run.fetched[id])) do
        ACT[a.op](run, d, id, record, a)
    end
end

-- One field of the document's PATCH: its value, and what to do once
-- Reader took it. The update is the list of them, in the order added.
local function add_part(update, field, value, done)
    update[#update + 1] = { field = field, value = value, done = done }
end

-- 3.4. Adds the position to the update when the device's wins.
local function sync_position(run, record, doc, state, update)
    if not state then
        return
    end
    local here
    if state.finished or (state.page and state.pages) then
        here = Position.fraction(state.page, state.pages, state.finished)
    else
        -- Never opened on the device: it has not moved, Reader may have.
        here = record.progress or 0
    end
    -- Without the inbox document Reader's side is unknown: it has not moved.
    local there = record.progress
    if doc then
        there = doc.reading_progress or 0
    end
    local verdict, agreed = Position.decide{
        base = record.progress, here = here, there = there, pages = state.pages,
        here_time = state.last_read, there_time = doc and Sync.seconds(doc.last_opened_at) or nil,
    }
    if verdict == "send" then
        -- Reader keeps no reading_progress for a PDF (its API page).
        if record.category ~= "pdf" then
            add_part(update, "reading_progress", here, function()
                record.progress, record.remote_progress = agreed, nil
                run.report.sent.positions = run.report.sent.positions + 1
            end)
        end
    elseif verdict == "take" then
        -- Taking the same waiting position again is not news.
        local news = record.remote_progress ~= there
        if take_position(run.ctx, record, there) or news then
            run.report.taken.positions = run.report.taken.positions + 1
        end
    elseif agreed ~= nil then
        record.progress = agreed
    end
end

-- 3.5. doc is Reader's copy, nil when Reader refused to give it. Tags and
-- note replace what Reader has, so without that copy they are not sent: a
-- tag set or a note written in Reader would be lost. They wait for the next
-- sync, and the document and its move with them.
local function sync_edits(run, d, record, doc, update)
    local edits = record.edits or {}
    record.edits = edits
    if not doc then
        if edits.tags or edits.note then
            d.failed = true
            problem(run, record, "Reader did not show its tags and note, so the changed ones were not sent. They are tried again")
        end
        return
    end
    local counted = false
    local function sent()
        if not counted then
            counted = true
            run.report.sent.edits = run.report.sent.edits + 1
        end
    end
    if edits.tags then
        local reader = Sync.tag_names(doc.tags)
        local new = merge_tags(record.tags, edits.tags, reader)
        if same_list(new, reader) then
            record.tags, edits.tags = new, nil
        else
            add_part(update, "tags", new, function()
                record.tags, edits.tags = new, nil
                sent()
            end)
        end
    else
        record.tags = Sync.tag_names(doc.tags)
    end
    if edits.note then
        local note, reader = edits.note, doc.notes or ""
        if same_note(reader, note) then
            record.note, edits.note = reader, nil
        else
            if not same_note(reader, record.note) then
                note = Highlights.merge_notes(note, reader)
            end
            add_part(update, "notes", note, function()
                record.note, edits.note = note, nil
                sent()
            end)
        end
    else
        record.note = doc.notes or ""
    end
    record.title = doc.title or record.title
    record.author = doc.author or record.author
end

-- 3.6: where the document goes in Reader. Always the last part: it is
-- sent only when everything else for the document went through (rejected
-- highlights stay on the device anyway).
local function sync_location(run, id, record, state, update)
    local edits = record.edits
    local location
    if (state and state.finished) or edits.location == "archive" then
        location = "archive"
    elseif edits.location == "later" then
        location = "later"
    end
    if location then
        add_part(update, "location", location, function()
            edits.location = nil
            run.moved[id], run.sent_off[id] = true, true
            run.report.sent.moved = run.report.sent.moved + 1
        end)
    end
end

-- What a refused part is called in a problem line.
local PART_NAMES = {
    reading_progress = "the reading position", tags = "the tags", notes = "the note",
    location = "the move",
}

--[[
One PATCH carries every part. When Reader refuses it and it carries more
than one, each part is sent alone, so one refused field does not hold the
others back. A refused position is only noted: it is nothing the owner
wrote, and Reader would refuse it again. Any other refused part leaves
the document unconfirmed, and the move is not sent after one.
]]
local function send_update(run, d, id, record, update)
    local function patch(parts)
        local fields = {}
        for _, part in ipairs(parts) do
            fields[part.field] = part.value
        end
        local r = write(run, "documents", function() return run.ctx.api:update(id, fields) end)
        if r.ok then
            for _, part in ipairs(parts) do part.done() end
        elseif r.kind == "gone" and not d.there then
            d.gone = true
        end
        return r
    end
    local parts = {}
    for _, part in ipairs(update) do
        if part.field ~= "location" or not d.failed then
            parts[#parts + 1] = part
        end
    end
    if #parts == 0 then
        return
    end
    local r = patch(parts)
    if r.ok or d.gone then
        return
    end
    for _, part in ipairs(parts) do
        if part.field == "location" and d.failed then
            break
        end
        if #parts > 1 then
            r = patch({ part })
            if d.gone then
                return
            end
        end
        if not r.ok then
            problem(run, record, "Reader refused " .. PART_NAMES[part.field] .. " (" .. quote(r.error) .. ")")
            if part.field ~= "reading_progress" then
                d.failed = true
            end
        end
    end
end

-- Step 3 for one document.
local function sync_document(run, id, record)
    local ctx = run.ctx
    local doc = run.inbox[id]
    if ctx.fs.mode(record.file) == nil then
        -- Deleted by hand: not downloaded again while Reader has it.
        if doc then
            record.removed, record.file = true, nil
        else
            run.store:forget(id)
        end
        return
    end
    local d = { failed = false, rejected = false, touched = false }
    local state = ctx.kodoc.read(ctx.ui, record.file)
    if not state.ok then
        problem(run, record, "Could not read this book's highlights in KOReader (" .. tostring(state.kind) .. ")")
        d.failed = true
        state = nil
    end
    local open = state and state.open
    if open then
        run.open_file = record.file
    end
    -- Reader's own copy of the document, for merging the edits. One that
    -- is not in the inbox is asked for only when something waits for it; an
    -- empty answer means that Reader no longer has it.
    local copy = doc
    if not doc and (record.edits or record.rejected or highlights_wait(record, state) > 0) then
        copy, d.gone = ask(run, "documents", id)
    end
    d.there = copy ~= nil
    if not d.gone then
        sync_highlights(run, d, id, record, state)
    end
    if open then
        local placed = place(ctx, record)
        run.report.placed = run.report.placed + placed.placed
        d.touched = d.touched or placed.changed
        for _, line in ipairs(placed.lines) do problem(run, record, line) end
    end
    if open and d.touched then
        ctx.kodoc.save(ctx.ui, record.file)
    end
    run.open_file = nil
    if not d.gone then
        local update = {}
        if not ctx.only then
            sync_position(run, record, doc, state, update)
        end
        sync_edits(run, d, record, copy, update)
        sync_location(run, id, record, state, update)
        send_update(run, d, id, record, update)
        if next(record.edits) == nil then
            record.edits = nil
        end
    end
    local note = d.gone and record.edits and record.edits.note
    if trim(note) ~= "" or Highlights.stranded(record.highlights, state and state.highlights, d.gone) then
        run.stranded[id] = true
    elseif d.gone and not run.doubt then
        problem(run, record, "Deleted in Reader")
    end
    if d.gone then
        run.moved[id] = true
    end
    if not d.failed and not d.rejected and record.rejected == nil then
        run.confirmed[id] = true
    end
end

local function sync_documents(run)
    local ids = {}
    for id, record in run.store:each() do
        if record.detached then
            if run.ctx.fs.mode(record.file) == nil then run.store:forget(id) end
        elseif record.file and not record.removed and (not run.ctx.only or id == run.ctx.only) then
            ids[#ids + 1] = id
        end
    end
    for i, id in ipairs(ids) do
        check_cancel(run, "documents")
        local record = run.store:get(id)
        run.ctx.progress(string.format("Document %d of %d: %s", i, #ids, title_of(record)))
        guarded(run, record, function() sync_document(run, id, record) end)
        if run.open_file then
            -- Left by a fault: what was changed in the open book is written.
            pcall(run.ctx.kodoc.save, run.ctx.ui, run.open_file)
            run.open_file = nil
        end
        save(run)
    end
end

-- Step 4 for one document.
local function download_one(run, doc, folder, label)
    local ctx = run.ctx
    local r = request(run, "download", function()
        return ctx.api:list{ id = doc.id, withHtmlContent = true }
    end)
    local full = r.ok and r.results[1]
    if not full then
        problem(run, doc, "Reader did not send the text")
        run.unhandled = true
        return
    end
    local path = file_path(run, folder, doc)
    local built = ctx.epub.build{
        html = full.html_content, id = doc.id, title = doc.title, author = doc.author,
        source_url = doc.source_url, site_name = doc.site_name, language = doc.language,
        published_date = doc.published_date, image_url = doc.image_url,
        out_path = path, zip = ctx.zip, fs = ctx.fs,
        fetch = function(url, max_bytes)
            local body, err = ctx.fetch(url, max_bytes)
            if body then return { ok = true, body = body } end
            return { ok = false, error = err }
        end,
        progress = function(done, total)
            if ctx.cancelled() then return false end
            if done < total then
                ctx.progress(string.format("%s, picture %d of %d", label, done + 1, total))
            end
        end,
    }
    if not built.ok then
        if built.kind == "cancelled" then
            stop("cancelled", "cancelled", "download")
        elseif built.kind == "no_content" then
            run.store:put({ id = doc.id, title = doc.title, author = doc.author, category = doc.category,
                created_at = doc.created_at, updated_at = doc.updated_at, skipped = "no_content" })
            problem(run, doc, run.saved[doc.id] and "Reader is still fetching this page. It comes down at a later Sync"
                or "Reader has no text for this document")
        else
            problem(run, doc, "Could not make the book (" .. tostring(built.error or built.kind) .. ")")
            run.unhandled = true
        end
        return
    end
    local progress = tonumber(doc.reading_progress) or 0
    local record = {
        id = doc.id, file = path, title = doc.title, author = doc.author, category = doc.category,
        source_url = doc.source_url, site_name = doc.site_name, word_count = doc.word_count,
        created_at = doc.created_at, saved_at = doc.saved_at, text_length = built.text_length,
        tags = Sync.tag_names(doc.tags), note = doc.notes or "",
        progress = progress, remote_progress = progress > 0 and progress or nil,
        highlights = {},
    }
    for _, a in ipairs(Highlights.plan{ known = {}, here = nil, there = run.fetched[doc.id] }) do
        if a.op == "import" then
            ACT.import(run, nil, doc.id, record, a)
        end
    end
    run.store:put(record)
    run.report.taken.documents = run.report.taken.documents + 1
end

local function download(run)
    if #run.to_download == 0 then
        return
    end
    local ctx = run.ctx
    local folder = ctx.settings:get("folder")
    if ctx.fs.mode(folder) ~= "directory" then
        local ok, why = ctx.fs.make_dir(folder)
        if not ok then
            problem(run, nil, "Could not make the folder " .. tostring(folder) .. ": " .. tostring(why))
            run.unhandled = true
            return
        end
    end
    for i, doc in ipairs(run.to_download) do
        check_cancel(run, "download")
        local label = string.format("Downloading %d of %d: %s", i, #run.to_download, title_of(doc))
        ctx.progress(label)
        guarded(run, doc, function() download_one(run, doc, folder, label) end)
        save(run)
    end
end

-- The document left the inbox, but the device holds text of the owner's
-- that Reader never took and never will (Highlights.stranded, or a note on
-- the document): from now on it is a normal book of the owner's. The
-- record stays for its note, and so that it is not taken for a new one.
local function detach(run, record)
    problem(run, record, "It left Reader's Inbox, but holds text of yours that Reader never took."
        .. " The book stays on the device as a normal book and is not synced any more."
        .. " Delete the file when you are done with it.")
    record.detached = true
    record.note = record.edits and record.edits.note or record.note
    record.edits, record.highlights, record.rejected, record.remote_progress = nil, nil, nil, nil
end

--[[
Whether a document that is not in the inbox has really left it. In doubt
(run.doubt) Reader is asked about it by its id: one it places elsewhere has
left. One it does not know may be deleted, or the answer is as bad as the
inbox was, so that must stay so for a day: asking twice in a row proves
nothing.
]]
local function left(run, id, record)
    if not run.doubt or run.sent_off[id] then
        return true
    end
    local copy = ask(run, "remove", id)
    if copy then
        record.missing_since = nil
        return copy.location ~= nil and copy.location ~= "new"
    end
    local now = run.ctx.time()
    if not record.missing_since or record.missing_since > now then
        record.missing_since = now
    end
    return now - record.missing_since >= Sync.MISSING
end

-- Step 5: only reached when the whole inbox was read and nothing stopped.
local function remove_left(run)
    local ctx = run.ctx
    local held = 0
    for id, record in run.store:each() do
        if not record.detached and (not run.inbox[id] or run.moved[id]) then
            if not left(run, id, record) then
                held = held + 1
            elseif not record.file then
                run.store:forget(id)
            elseif run.stranded[id] then
                detach(run, record)
            elseif ctx.kodoc.is_open(ctx.ui, record.file) then
                problem(run, record, "Kept on the device, it is open. It leaves after it is closed and you sync again.")
            elseif record.rejected then
                problem(run, record, "Kept on the device, Reader refused a highlight in it (see Highlights not placed)."
                    .. " It leaves once that highlight is deleted, or delete the file.")
            elseif not run.confirmed[id] then
                problem(run, record, "Kept on the device until everything in it is in Reader")
            else
                local r = ctx.kodoc.remove_file(record.file, ctx.ui)
                if r.ok then
                    run.store:forget(id)
                    run.report.removed = run.report.removed + 1
                else
                    problem(run, record, "Could not remove the file (" .. tostring(r.error or r.kind) .. ")")
                end
            end
        end
    end
    if held > 0 then
        problem(run, nil, string.format("Reader's answer about the Inbox looked incomplete, so %d %s on the device for now.",
            held, held == 1 and "document stays" or "documents stay"))
    end
end

local function finish_cursor(run)
    if not run.fetched_done or run.unhandled or run.refetch then
        return
    end
    if run.new_cursor ~= nil then
        run.store:set_cursor("highlights_after", run.new_cursor)
    end
    for id in pairs(run.fetch_for) do
        local record = run.store:get(id)
        if record and record.file then
            record.highlights_fetched = true
        end
    end
end

local function count_waiting(run)
    run.report.links = #run.store:links()
    for _, record in run.store:each() do
        for _, entry in pairs(record.highlights or {}) do
            if entry.state == "pending" then
                run.report.pending = run.report.pending + 1
            elseif entry.state == "unplaced" then
                run.report.unplaced = run.report.unplaced + 1
            end
        end
    end
end

-- How many changes the owner made since Reader last had them: to the
-- document's tags, note and place (0 or 1), and to its highlights. A document that is not on the
-- device, or not synced any more, has nothing to send.
local function waits(ctx, id)
    local record = ctx.store:get(id)
    if not record or record.detached or not record.file or ctx.fs.mode(record.file) == nil then
        return 0, 0
    end
    local state = ctx.kodoc.read(ctx.ui, record.file)
    return record.edits and 1 or 0, state.ok and highlights_wait(record, state) or 0
end

function Sync.waiting(ctx, id)
    local edits, highlights = waits(prepare(ctx), id)
    return edits + highlights > 0 and edits + highlights or nil
end

-- The steps for ctx.only: step 3 for that document, which asks Reader for
-- it, after Reader's changed highlights, so that a note changed on both
-- sides is merged here too.
local function send_one(run)
    local edits, highlights = waits(run.ctx, run.ctx.only)
    if highlights > 0 then
        fetch_highlights(run)
    end
    if edits + highlights > 0 then
        sync_documents(run)
    end
end

local function everything(run)
    send_links(run)
    list_inbox(run)
    attach_again(run)
    fetch_highlights(run)
    sync_documents(run)
    download(run)
    check_cancel(run, "remove")
    remove_left(run)
    finish_cursor(run)
    save(run)
end

function Sync.run(ctx)
    ctx = prepare(ctx)
    local run = {
        ctx = ctx, store = ctx.store, report = new_report(),
        inbox = {}, order = {}, to_download = {},
        fetched = {}, fetch_for = {}, confirmed = {}, moved = {}, saved = {}, stranded = {},
        asked = {}, sent_off = {},
    }
    local ok, err = pcall(ctx.only and send_one or everything, run)
    if not ok then
        if type(err) ~= "table" or not err.sync_stop then
            error(err, 0)
        end
        -- Changes made in the open book before the stop are written too.
        if run.open_file then
            ctx.kodoc.save(ctx.ui, run.open_file)
        end
        run.store:save()
        run.report.ok = false
        run.report.stopped = err.sync_stop
    end
    count_waiting(run)
    return run.report
end

local function open_record(ctx, id)
    local record = ctx.store:get(id)
    if record and record.file and ctx.kodoc.is_open(ctx.ui, record.file) then
        return record
    end
end

function Sync.place_pending(ctx, id)
    ctx = prepare(ctx)
    local record = open_record(ctx, id)
    if not record then
        return { placed = 0, unplaced = 0 }
    end
    local out = place(ctx, record)
    if out.changed then
        ctx.kodoc.save(ctx.ui, record.file)
    end
    if out.placed > 0 or out.unplaced > 0 then
        ctx.store:save()
    end
    return { placed = out.placed, unplaced = out.unplaced }
end

function Sync.apply_position(ctx, id)
    ctx = prepare(ctx)
    local record = open_record(ctx, id)
    if not record or record.remote_progress == nil then
        return false
    end
    local agreed, moved = take_position(ctx, record, record.remote_progress)
    if agreed then
        ctx.store:save()
    end
    return moved
end

return Sync
