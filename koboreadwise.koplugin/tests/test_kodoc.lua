local T = require("helper")
local Kodoc = require("koboreadwise.kodoc")

local BOOK = "/mnt/onboard/Readwise/article.epub"
local SIDECAR = "/mnt/onboard/Readwise/article.sdr/metadata.epub.lua"

local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = copy(x) end
    return out
end

--[[
Fakes that behave like the KOReader code kodoc relies on:
  DocSettings  findSidecarFile (docsettings.lua:159), open (221: reads
               the sidecar, deletes it when it does not load), readSetting
               / saveSetting, flush (317: writes, returns the folder),
               getSidecarFilename (143), updateLocation (433: with no new
               path, deletes the sidecar)
  Event        ui/event.lua: Event:new(name, ...) -> { handler = "on"..name, args }
  ui           ReaderUI with annotation (readerannotation.lua addItem,
               onAnnotationsModified), handleEvent broadcasting to it,
               link, view, highlight, doc_settings, document
A sidecar's content is a table, or a string for one that does not load.
]]
local function env()
    local e = { files = {}, mtimes = {}, removed = {}, dirty = 0, history = {}, collections = {}, booklist = {} }
    e.files[BOOK] = "epub bytes"
    local function load(path)
        local c = e.files[path]
        if type(c) ~= "table" then error("cannot load " .. path) end
        return copy(c)
    end
    local DocSettings = {}
    function DocSettings:findSidecarFile(file)
        local path = file:gsub("%.epub$", ".sdr/metadata.epub.lua")
        if e.files[path] ~= nil then return path end
    end
    function DocSettings.getSidecarFilename() return "metadata.epub.lua" end
    function DocSettings:open(file)
        local path = file:gsub("%.epub$", ".sdr/metadata.epub.lua")
        local ds = { data = {}, sidecar_filename = "metadata.epub.lua" }
        if e.files[path] ~= nil then
            local ok, data = pcall(load, path)
            if ok and next(data) ~= nil then
                ds.data = data
                ds.source_candidate = path
            else
                e.files[path] = nil -- as KOReader does
            end
        end
        ds.data.doc_path = file
        function ds:readSetting(k) return self.data[k] end
        function ds:saveSetting(k, v) self.data[k] = v end
        function ds:flush()
            if e.flush_fails then return nil end
            e.files[path] = copy(self.data)
            e.mtimes[path] = 999
            return (path:gsub("/metadata%.epub%.lua$", ""))
        end
        return ds
    end
    function DocSettings.updateLocation(file)
        local path = file:gsub("%.epub$", ".sdr/metadata.epub.lua")
        e.files[path] = nil
        e.purged = file
    end
    local Event = {}
    function Event:new(name, ...)
        return { handler = "on" .. name, name = name, args = { ... } }
    end
    e.modules = {
        DocSettings = DocSettings,
        Event = Event,
        UIManager = { setDirty = function() e.dirty = e.dirty + 1 end },
        ReadHistory = { fileDeleted = function(_, f) e.history[#e.history + 1] = f end },
        ReadCollection = { removeItem = function(_, f) e.collections[#e.collections + 1] = f end },
        BookList = { resetBookInfoCache = function(f) e.booklist[#e.booklist + 1] = f end },
        lfs = {
            attributes = function(path, what)
                if what == "modification" then return e.mtimes[path] end
            end,
            touch = function(path, a, m) e.mtimes[path] = m end,
        },
        util = { cleanupSelectedText = function(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end },
        date = function() return "2026-12-18 10:00:00" end,
        time = function() return 5000 end,
        dofile = load,
        remove = function(path)
            if e.files[path] == nil then return nil, "no such file" end
            e.files[path] = nil
            e.removed[#e.removed + 1] = path
            return true
        end,
    }
    return e
end

local function highlight(datetime, pos0, pos1, text, extra)
    local item = { datetime = datetime, page = pos0, pos0 = pos0, pos1 = pos1, text = text,
        drawer = "lighten", color = "yellow", chapter = "One", pageno = 1 }
    for k, v in pairs(extra or {}) do item[k] = v end
    return item
end

local ARTICLE = require("koboreadwise.epub").ARTICLE
local HEAD = "/body/DocFragment/body/div[1]"

-- An open book in a fake ReaderUI.
local function open_ui(e, annotations)
    local ui = { events = {}, stack = 0, saved = 0, rolling = {} }
    ui.dialog = ui
    ui.document = {
        file = BOOK,
        info = { doc_height = 1000 },
        getCurrentPage = function() return 7 end,
        getPageCount = function() return 20 end,
        getEPubCFIRangeFromXPointers = function(_, a, b) return "cfi(" .. a .. "," .. b .. ")" end,
        clearSelection = function(self) self.cleared = (self.cleared or 0) + 1 end,
        findAllText = function(self, pattern, ci, ctx, max, regex, flags)
            self.find_args = { pattern, ci, ctx, max, regex, flags }
            if pattern == "none" then return nil end
            if pattern == "word" then
                -- In the title block, inside "words", and a word of its own.
                return {
                    { start = HEAD .. "/p/text().3", ["end"] = HEAD .. "/p/text().7" },
                    { start = ARTICLE .. "/p[1]/text().0", ["end"] = ARTICLE .. "/p[1]/text().4",
                        matched_word_suffix = "s" },
                    { start = ARTICLE .. "/p[2]/text().9", ["end"] = ARTICLE .. "/p[2]/text().13",
                        prev_text = "a ", next_text = " of" },
                }
            end
            return { { start = "/body/p[1]/text().0", ["end"] = "/body/p[1]/text().5" } }
        end,
        isXPointerInDocument = function(self, xp) return self.built and xp == ARTICLE end,
        getTextFromXPointers = function(self, a, b)
            if self.built and a == ARTICLE then
                -- 26 characters, two of them of two bytes.
                return "na\195\175ve caf\195\169 and twenty more"
            end
            return "text " .. a .. " " .. b
        end,
        compareXPointers = function(_, a, b)
            if a == b then return 0 end
            return a < b and 1 or -1
        end,
        getPosFromXPointer = function() return 250 end,
    }
    ui.annotation = { annotations = annotations or {} }
    -- readerannotation.lua:520
    function ui.annotation:addItem(item)
        item.datetime = item.datetime or "2026-12-18 10:00:00"
        item.pageno = 3
        local index = #self.annotations + 1
        for i, v in ipairs(self.annotations) do
            if item.page < v.page then index = i break end
        end
        table.insert(self.annotations, index, item)
        return index
    end
    -- readerannotation.lua:529
    function ui.annotation:onAnnotationsModified(items)
        if items.index_modified == nil or items.modify_datetime then
            items[1].datetime_updated = "2026-12-18 10:00:00"
        end
    end
    function ui:handleEvent(ev)
        self.events[#self.events + 1] = ev
        if ev.name == "AnnotationsModified" then
            self.annotation:onAnnotationsModified(ev.args[1])
        end
    end
    ui.link = { addCurrentLocationToStack = function() ui.stack = ui.stack + 1 end }
    ui.view = { highlight = { saved_drawer = "underscore", saved_color = "blue" },
        footer = { maybeUpdateFooter = function() ui.footer = true end } }
    ui.highlight = {
        getHighlightChapter = function() return "Chapter Two" end,
        writePdfAnnotation = function() ui.pdf_written = true end,
    }
    -- ReaderUI.doc_settings (docsettings.lua readSetting / saveSetting)
    ui.doc_settings = { data = { summary = { status = "reading" } } }
    function ui.doc_settings:readSetting(k) return self.data[k] end
    function ui.doc_settings:saveSetting(k, v) self.data[k] = v end
    function ui:saveSettings() self.saved = self.saved + 1 end
    return ui
end

local function with_env(fn)
    return function()
        local e = env()
        local before = Kodoc.modules
        Kodoc.modules = e.modules
        local ok, err = pcall(fn, e)
        Kodoc.modules = before
        if not ok then error(err, 0) end
    end
end

local A = highlight("2026-12-01 09:00:00", "/body/p[2]/text().0", "/body/p[2]/text().9", "Highlight", { note = "n", rw_id = "r1" })
local B = highlight("2026-12-02 09:00:00", "/body/p[3]/text().0", "/body/p[3]/text().4", "Second")
local MARK = { datetime = "2026-12-03 09:00:00", page = "/body/p[4]", text = "in One", chapter = "One" }

local function sidecar(extra)
    local data = { annotations = { copy(A), copy(MARK), copy(B) }, doc_pages = 40, percent_finished = 0.25,
        summary = { status = "reading" } }
    for k, v in pairs(extra or {}) do data[k] = v end
    return data
end

T.case("the module loads without KOReader", function()
    T.truthy(Kodoc.modules.date == os.date)
    T.eq(Kodoc.modules.DocSettings, nil, "nothing to require outside KOReader")
end)

T.case("is_open", with_env(function(e)
    local ui = open_ui(e)
    T.truthy(Kodoc.is_open(ui, BOOK))
    T.falsy(Kodoc.is_open(ui, "/other.epub"))
    T.falsy(Kodoc.is_open(nil, BOOK))
    T.falsy(Kodoc.is_open({}, BOOK), "the file manager has no document")
    e.modules.realpath = function(p) return (p:gsub("^/mnt/onboard/%./", "/mnt/onboard/")) end
    T.truthy(Kodoc.is_open(ui, "/mnt/onboard/./Readwise/article.epub"))
end))

T.case("read: a closed book never opened is not known", with_env(function()
    local r = Kodoc.read(nil, BOOK)
    T.same(r, { ok = true, open = false, known = false, linked = false, highlights = {}, finished = false })
end))

T.case("read: an empty sidecar counts as none", with_env(function(e)
    e.files[SIDECAR] = {}
    T.eq(Kodoc.read(nil, BOOK).known, false)
end))

T.case("read: a closed book from its sidecar", with_env(function(e)
    e.files[SIDECAR] = sidecar()
    e.mtimes[SIDECAR] = 1234
    local r = Kodoc.read(nil, BOOK)
    T.truthy(r.ok)
    T.eq(r.open, false)
    T.eq(r.known, true)
    T.eq(#r.highlights, 2, "the page bookmark is left out")
    T.same(r.highlights[1], { key = Kodoc.key(A), rw_id = "r1", text = "Highlight", note = "n",
        datetime = A.datetime, pos0 = A.pos0, pos1 = A.pos1 })
    T.eq(r.highlights[2].rw_id, nil)
    T.eq(r.page, 10, "percent_finished is page / pages")
    T.eq(r.pages, 40)
    T.eq(r.finished, false)
    T.eq(r.last_read, 1234)
    T.eq(r.linked, false, "no mark in this sidecar")
    e.files[SIDECAR] = sidecar({ koboreadwise_linked = true })
    T.eq(Kodoc.read(nil, BOOK).linked, true)
end))

T.case("read: finished, no position yet", with_env(function(e)
    e.files[SIDECAR] = sidecar({ summary = { status = "complete" }, percent_finished = false, doc_pages = false })
    local r = Kodoc.read(nil, BOOK)
    T.eq(r.finished, true)
    T.eq(r.page, nil)
    T.eq(r.pages, nil)
end))

T.case("read: a sidecar that does not load is reported and left alone", with_env(function(e)
    e.files[SIDECAR] = "garbage"
    local r = Kodoc.read(nil, BOOK)
    T.eq(r.ok, false)
    T.eq(r.kind, "unreadable")
    T.eq(e.files[SIDECAR], "garbage", "KOReader's open would have deleted it")
end))

T.case("read: highlights in the old format are not read as none", with_env(function(e)
    e.files[SIDECAR] = { highlight = { [1] = {} }, bookmarks = {} }
    T.eq(Kodoc.read(nil, BOOK).kind, "old_format")
end))

T.case("read: the open book, live", with_env(function(e)
    e.files[SIDECAR] = sidecar({ annotations = {} }) -- stale on disk; the live list counts
    local ui = open_ui(e, { copy(A), copy(MARK) })
    local r = Kodoc.read(ui, BOOK)
    T.truthy(r.ok)
    T.eq(r.open, true)
    T.eq(r.known, true)
    T.eq(#r.highlights, 1)
    T.eq(r.highlights[1].rw_id, "r1")
    T.eq(r.page, 7)
    T.eq(r.pages, 20)
    T.eq(r.finished, false)
    T.eq(r.last_read, 5000)
    T.eq(r.linked, false)
    ui.doc_settings.data.koboreadwise_linked = true
    T.eq(Kodoc.read(ui, BOOK).linked, true)
end))

T.case("link: open book, in memory, no event", with_env(function(e)
    local ui = open_ui(e, { copy(A), copy(B) })
    local r = Kodoc.link(ui, BOOK, Kodoc.key(B), "r2")
    T.truthy(r.ok)
    T.eq(ui.annotation.annotations[2].rw_id, "r2")
    T.eq(#ui.events, 0)
    T.eq(ui.doc_settings.data.koboreadwise_linked, true, "the linked mark")
    T.eq(Kodoc.link(ui, BOOK, "nope", "r3").kind, "not_found")
    Kodoc.save(ui, BOOK)
    T.eq(ui.saved, 1)
end))

T.case("link: closed book, written to the sidecar, modification time kept", with_env(function(e)
    e.files[SIDECAR] = sidecar()
    e.mtimes[SIDECAR] = 1234
    local r = Kodoc.link(nil, BOOK, Kodoc.key(B), "r2")
    T.truthy(r.ok, r.error)
    T.eq(e.files[SIDECAR].annotations[3].rw_id, "r2")
    T.eq(e.files[SIDECAR].annotations[1].rw_id, "r1")
    T.eq(e.files[SIDECAR].annotations[2].text, "in One", "the bookmark is untouched")
    T.eq(e.files[SIDECAR].annotations[3].datetime_updated, nil, "linking is not an edit")
    T.eq(e.mtimes[SIDECAR], 1234)
    T.eq(e.files[SIDECAR].koboreadwise_linked, true, "the linked mark, in the same write")
    T.eq(Kodoc.read(nil, BOOK).linked, true)
    T.same(e.booklist, { BOOK }, "the file browser's cache is reset")
end))

T.case("link: closed book failures", with_env(function(e)
    T.eq(Kodoc.link(nil, BOOK, Kodoc.key(B), "r2").kind, "no_sidecar")
    e.files[SIDECAR] = "garbage"
    T.eq(Kodoc.link(nil, BOOK, Kodoc.key(B), "r2").kind, "unreadable")
    T.eq(e.files[SIDECAR], "garbage")
    e.files[SIDECAR] = sidecar()
    T.eq(Kodoc.link(nil, BOOK, "nope", "r2").kind, "not_found")
    T.eq(e.files[SIDECAR].koboreadwise_linked, nil, "no mark when nothing was linked")
    e.flush_fails = true
    T.eq(Kodoc.link(nil, BOOK, Kodoc.key(B), "r2").kind, "write")
end))

T.case("set_note: open book, highlight becomes a note: counts event", with_env(function(e)
    local ui = open_ui(e, { copy(A), copy(B) })
    local r = Kodoc.set_note(ui, BOOK, Kodoc.key(B), "a note")
    T.same(r, { ok = true, changed = true })
    local item = ui.annotation.annotations[2]
    T.eq(item.note, "a note")
    T.eq(item.datetime_updated, "2026-12-18 10:00:00")
    T.eq(#ui.events, 1)
    T.eq(ui.events[1].name, "AnnotationsModified")
    T.eq(ui.events[1].args[1].nb_highlights_added, -1)
    T.eq(ui.events[1].args[1].nb_notes_added, 1)
    T.eq(ui.events[1].args[1][1], item)
    T.truthy(ui.pdf_written)
    T.eq(e.dirty, 1)
end))

T.case("set_note: open book, note edited: datetime_updated only", with_env(function(e)
    local ui = open_ui(e, { copy(A) })
    T.truthy(Kodoc.set_note(ui, BOOK, Kodoc.key(A), "changed").changed)
    T.eq(ui.annotation.annotations[1].note, "changed")
    T.eq(ui.annotation.annotations[1].datetime_updated, "2026-12-18 10:00:00")
    T.eq(#ui.events, 0)
end))

T.case("set_note: open book, empty note removes it, note becomes highlight", with_env(function(e)
    local ui = open_ui(e, { copy(A) })
    Kodoc.set_note(ui, BOOK, Kodoc.key(A), "")
    T.eq(ui.annotation.annotations[1].note, nil)
    T.eq(ui.events[1].args[1].nb_highlights_added, 1)
    T.eq(ui.events[1].args[1].nb_notes_added, -1)
end))

T.case("set_note: the same note changes nothing", with_env(function(e)
    local ui = open_ui(e, { copy(A) })
    T.same(Kodoc.set_note(ui, BOOK, Kodoc.key(A), "n"), { ok = true, changed = false })
    T.eq(ui.annotation.annotations[1].datetime_updated, nil)
    e.files[SIDECAR] = sidecar()
    e.mtimes[SIDECAR] = 1
    T.same(Kodoc.set_note(nil, BOOK, Kodoc.key(A), "n"), { ok = true, changed = false })
    T.eq(e.mtimes[SIDECAR], 1, "not written")
end))

T.case("set_note: closed book", with_env(function(e)
    e.files[SIDECAR] = sidecar()
    local r = Kodoc.set_note(nil, BOOK, Kodoc.key(B), "from Reader")
    T.same(r, { ok = true, changed = true })
    T.eq(e.files[SIDECAR].koboreadwise_linked, nil, "a note is not a link")
    T.eq(e.files[SIDECAR].annotations[3].note, "from Reader")
    T.eq(e.files[SIDECAR].annotations[3].datetime_updated, "2026-12-18 10:00:00")
    Kodoc.set_note(nil, BOOK, Kodoc.key(A), nil)
    T.eq(e.files[SIDECAR].annotations[1].note, nil)
    T.eq(Kodoc.set_note(nil, BOOK, "nope", "x").kind, "not_found")
end))

T.case("add: drawn like a highlight the owner made", with_env(function(e)
    local ui = open_ui(e, { copy(A), copy(B) })
    local r = Kodoc.add(ui, BOOK, { pos0 = "/body/p[2]/text().20", pos1 = "/body/p[2]/text().30",
        text = " placed text ", rw_id = "r7" })
    T.truthy(r.ok, r.error)
    local item = ui.annotation.annotations[2]
    T.eq(item.rw_id, "r7")
    T.eq(item.page, item.pos0)
    T.eq(item.text, "placed text")
    T.eq(item.drawer, "underscore")
    T.eq(item.color, "blue")
    T.eq(item.chapter, "Chapter Two")
    T.eq(item.epubcfi, "cfi(/body/p[2]/text().20,/body/p[2]/text().30)")
    T.eq(item.note, nil)
    T.eq(item.datetime, "2026-12-18 10:00:00")
    T.eq(r.key, Kodoc.key(item))
    local ev = ui.events[1]
    T.eq(ev.name, "AnnotationsModified")
    T.eq(ev.args[1].nb_highlights_added, 1)
    T.eq(ev.args[1].index_modified, 2)
    T.eq(item.datetime_updated, nil, "an added item is not an edit")
    T.eq(ui.doc_settings.data.koboreadwise_linked, true, "the linked mark")
    T.truthy(ui.footer)
    T.eq(e.dirty, 1)
    T.eq(Kodoc.read(ui, BOOK).highlights[2].rw_id, "r7")
end))

T.case("add: with a note counts a note", with_env(function(e)
    local ui = open_ui(e)
    Kodoc.add(ui, BOOK, { pos0 = "/a", pos1 = "/b", text = "t", note = "a note", rw_id = "r8" })
    T.eq(ui.annotation.annotations[1].note, "a note")
    T.eq(ui.events[1].args[1].nb_notes_added, 1)
end))

T.case("add: never twice for one Reader id", with_env(function(e)
    local ui = open_ui(e, { copy(A) })
    local r = Kodoc.add(ui, BOOK, { pos0 = "/a", pos1 = "/b", text = "t", rw_id = "r1" })
    T.eq(r.kind, "exists")
    T.eq(r.key, Kodoc.key(A))
    T.eq(#ui.annotation.annotations, 1)
    T.eq(ui.doc_settings.data.koboreadwise_linked, nil, "nothing written, no mark")
end))

T.case("add: only the open book, only with positions", with_env(function(e)
    T.eq(Kodoc.add(nil, BOOK, { pos0 = "/a", pos1 = "/b", text = "t" }).kind, "not_open")
    local ui = open_ui(e)
    T.eq(Kodoc.add(ui, "/other.epub", { pos0 = "/a", pos1 = "/b", text = "t" }).kind, "not_open")
    T.eq(Kodoc.add(ui, BOOK, { pos0 = "/a", text = "t" }).kind, "invalid")
    T.eq(Kodoc.add(ui, BOOK, { pos0 = "/a", pos1 = "/b", text = "" }).kind, "invalid")
end))

T.case("book: the adapter over the open document", with_env(function(e)
    local ui = open_ui(e)
    local book = Kodoc.book(ui)
    local hits = book.find("Hello")
    T.same(hits, { { start = "/body/p[1]/text().0", finish = "/body/p[1]/text().5" } })
    T.same(ui.document.find_args, { "Hello", false, 1, Kodoc.MAX_HITS, false, Kodoc.SEARCH_FLAGS })
    T.eq(ui.document.cleared, 1, "the search selection is cleared")
    T.same(book.find("none"), {})
    T.eq(book.text("/a", "/b"), "text /a /b")
    T.eq(book.before("/a", "/b"), true)
    T.eq(book.before("/b", "/a"), false)
    T.eq(book.before("/a", "/a"), false)
    T.near(book.ratio("/a"), 0.25, nil, "not a book of this plugin: how far down the page")
    T.near(book.rough("/a"), 0.25)
    T.eq(Kodoc.book(nil), nil)
    T.eq(Kodoc.book({}), nil)
end))

T.case("book: in a book this plugin built, hits are in the article and places are counted in its characters", with_env(function(e)
    local ui = open_ui(e)
    ui.document.built = true
    local book = Kodoc.book(ui, 104)
    T.same(book.find("word"), {
        { start = ARTICLE .. "/p[1]/text().0", finish = ARTICLE .. "/p[1]/text().4", suffix = true },
        { start = ARTICLE .. "/p[2]/text().9", finish = ARTICLE .. "/p[2]/text().13" },
    }, "the hit in the title block is left out; the one inside a longer word says so")
    T.near(book.ratio(ARTICLE .. "/p[2]/text().9"), 0.25, nil, "26 characters of 104")
    T.near(book.rough(ARTICLE .. "/p[2]/text().9"), 0.25)
    T.near(Kodoc.book(ui, 10).ratio("/x"), 1, nil, "never more than 1")
    T.near(Kodoc.book(ui).ratio("/x"), 0.25, nil, "without the text's length: how far down the page")
end))

T.case("jump: location stack first, then the page", with_env(function(e)
    local ui = open_ui(e)
    local r = Kodoc.jump(ui, 0.5)
    T.same(r, { ok = true, page = 11, moved = true })
    T.eq(ui.stack, 1)
    T.eq(ui.events[1].name, "GotoPage")
    T.eq(ui.events[1].args[1], 11)
    T.eq(Kodoc.jump(nil, 0.5).kind, "not_open")
    -- Already on that page (the fake shows page 7 of 20): nothing happens.
    T.same(Kodoc.jump(ui, 0.3), { ok = true, page = 7, moved = false })
    T.eq(ui.stack, 1)
    T.eq(#ui.events, 1)
end))

T.case("remove_file: as the file manager does", with_env(function(e)
    e.files[SIDECAR] = sidecar({ annotations = { copy(A), copy(MARK) } })
    local r = Kodoc.remove_file(BOOK)
    T.truthy(r.ok, r.error)
    T.eq(e.files[BOOK], nil)
    T.eq(e.files[SIDECAR], nil)
    T.eq(e.purged, BOOK)
    T.same(e.history, { BOOK })
    T.same(e.collections, { BOOK })
    T.same(e.booklist, { BOOK })
end))

T.case("remove_file: a path through a link is resolved before the file goes", with_env(function(e)
    local LINK = "/mnt/link/article.epub"
    -- ffi/util realpath: nil for a path that does not exist (any more).
    e.modules.realpath = function(p)
        if p == LINK and e.files[BOOK] ~= nil then return BOOK end
        if e.files[p] ~= nil then return p end
    end
    e.files[SIDECAR] = sidecar({ annotations = { copy(A) } })
    local r = Kodoc.remove_file(LINK)
    T.truthy(r.ok, r.error)
    T.eq(e.files[BOOK], nil)
    T.eq(e.purged, BOOK)
    T.same(e.history, { BOOK }, "the history is kept by real path")
    T.same(e.collections, { BOOK })
    T.same(e.booklist, { BOOK })
end))

T.case("remove_file: a book never opened", with_env(function(e)
    T.truthy(Kodoc.remove_file(BOOK).ok)
    T.eq(e.files[BOOK], nil)
end))

T.case("remove_file: keeps the open book, unsynced highlights, unreadable sidecars", with_env(function(e)
    local ui = open_ui(e)
    T.eq(Kodoc.remove_file(BOOK, ui).kind, "open")
    e.files[SIDECAR] = sidecar()
    T.eq(Kodoc.remove_file(BOOK).kind, "unsynced")
    e.files[SIDECAR] = "garbage"
    T.eq(Kodoc.remove_file(BOOK).kind, "unreadable")
    T.eq(e.files[BOOK], "epub bytes")
    e.files[SIDECAR] = nil
    e.files[BOOK] = nil
    T.eq(Kodoc.remove_file(BOOK).kind, "remove")
end))

T.case("remove_file: older KOReader without BookList", with_env(function(e)
    e.modules.BookList = nil
    T.truthy(Kodoc.remove_file(BOOK).ok)
end))
