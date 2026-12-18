--[[
Placement.find with Kodoc.book(ui), then Kodoc.add, in the real KOReader,
for every highlight of the basic fixture, on EPUBs built with the real
Epub.build (as in epub.lua). The passage is what the stand-in returns for
the highlight through the API (Api.highlight(doc).text); offset_ratio is
its highlight_offset / text_length. Each must land on the right text (the
repeated sentence on its second occurrence) and be drawn.

Then the other direction: the text KOReader stored for each placed
highlight, and for owner highlights over the characters the fixture does
not cover (no-break spaces, a soft hyphen, a non-breaking hyphen, lines
of a pre block), is sent to the stand-in as a new highlight
(api:create_highlight) after the fixture's highlights are deleted there,
so that the stand-in has to find the passage. Results in
facts.place_table and facts.create_table.

  bench/run.sh bench/scenarios/placement.lua
]]
-- bench: server=basic timeout=300
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_epubs.lua")(B)
local Kodoc = require("koboreadwise.kodoc")
local Placement = require("koboreadwise.placement")
local Event = require("ui/event")
local util = require("util")
local socket = require("socket")

local built = L.build_all(B.docs)
local highlights = L.highlights()
local plain = L.plain_texts()
local api = L.api()

-- Highlights by document, in a fixed order.
local by_doc = {}
local ids = {}
for id in pairs(highlights) do ids[#ids + 1] = id end
table.sort(ids)
for _, id in ipairs(ids) do
    local h = highlights[id]
    by_doc[h.parent_id] = by_doc[h.parent_id] or {}
    table.insert(by_doc[h.parent_id], h)
end

-- What the book's text must be for each, normalized: Reader's text, and for
-- the repeated sentence also where (the second hit of the sentence).
local place_table, failures = {}, {}
local placed_items = {} -- { parent_id, id, text = KOReader's stored text }

-- Owner highlights over characters the fixture's highlights do not cover:
-- found with KOReader's search as the owner would select them.
local EXTRA = {
    doc_cafe = {
        { name = "nbsp", pattern = "The owner, Mme Beno\195\174t, has run the place for 31 years." },
        { name = "soft_hyphen", pattern = "tried to put it in a spreadsheet." },
        { name = "nb_hyphen", pattern = "Never ask for the Wi-Fi password before ordering." },
        { name = "curly_double", pattern = "\226\128\156It is not data,\226\128\157 she told him," },
    },
    doc_small_tools = {
        { name = "pre_lines", pattern = "for f in *.txt; do" , extend_to = "wc -l" },
        { name = "entities_amp", pattern = "you chain commands with a && b;" },
    },
    doc_canal = {
        { name = "nbsp_entity", pattern = "The marker stone said 8 mi & the path turned" },
    },
}

for _, doc_id in ipairs(L.ARTICLES) do
    local b = built[doc_id]
    local ui = B.open(b.path)
    local book = Kodoc.book(ui)
    for _, h in ipairs(by_doc[doc_id] or {}) do
        local ratio = h.offset and b.result.text_length and h.offset / b.result.text_length or nil
        local t0 = socket.gettime()
        local searches = 0
        local counted = { find = function(p) searches = searches + 1 return book.find(p) end,
            text = book.text, before = book.before, ratio = book.ratio }
        local found = Placement.find{ text = h.text, offset_ratio = ratio, book = counted }
        local ms = math.floor((socket.gettime() - t0) * 1000 + 0.5)
        local row = { id = h.id, reader_text = L.vis(h.text), offset = h.offset, ratio = ratio,
            found = found.ok or found.kind, searches = searches, ms = ms }
        if found.ok then
            local r = Kodoc.add(ui, b.path, { pos0 = found.pos0, pos1 = found.pos1, text = found.text,
                note = h.note, rw_id = h.id })
            row.added = r.ok or r.kind
            local item
            for _, a in ipairs(ui.annotation.annotations) do
                if a.rw_id == h.id then item = a end
            end
            row.stored_text = item and L.vis(item.text)
            row.pageno = item and item.pageno
            row.same_after_normalize = item and Placement.normalize(item.text) == Placement.normalize(h.text)
            if h.id == "hl_second_occurrence" then
                local hits = book.find("Measure before you cut.")
                row.second_hit = hits[2] and hits[2].start
                row.pos0 = found.pos0
                row.on_second = hits[2] ~= nil and found.pos0 == hits[2].start
                if not row.on_second then failures[#failures + 1] = h.id .. " not on the second occurrence" end
            end
            if not row.same_after_normalize then failures[#failures + 1] = h.id .. " stored text differs" end
            if item then
                placed_items[#placed_items + 1] = { parent_id = doc_id, id = h.id, text = item.text }
                ui:handleEvent(Event:new("GotoPage", item.pageno))
                B.sleep(0.2)
                B.screenshot("place-" .. h.id)
            end
        else
            failures[#failures + 1] = h.id .. " " .. tostring(found.kind)
        end
        place_table[#place_table + 1] = row
    end
    for _, x in ipairs(EXTRA[doc_id] or {}) do
        local doc = ui.document
        local hits = doc:findAllText(x.pattern, false, 0, 1, false, Kodoc.SEARCH_FLAGS)
        doc:clearSelection()
        if not (hits and hits[1]) then
            failures[#failures + 1] = "extra " .. x.name .. " not found by KOReader's search"
        else
            local pos1 = hits[1]["end"]
            if x.extend_to then
                local more = doc:findAllText(x.extend_to, false, 0, 1, false, Kodoc.SEARCH_FLAGS)
                doc:clearSelection()
                pos1 = more[1]["end"]
            end
            local raw = doc:getTextFromXPointers(hits[1].start, pos1)
            local item = { page = hits[1].start, pos0 = hits[1].start, pos1 = pos1,
                text = util.cleanupSelectedText(raw), drawer = "lighten", color = "yellow" }
            ui.annotation:addItem(item)
            placed_items[#placed_items + 1] = { parent_id = doc_id, id = "owner:" .. x.name, text = item.text, raw = raw }
        end
    end
    B.close()
end
B.fact("place_table", place_table)

-- The other direction: the stand-in must find each stored text itself.
for _, id in ipairs(ids) do
    B.control("POST", "/__set", { delete = id })
end
local create_table = {}
for _, p in ipairs(placed_items) do
    local r = api:create_highlight{ parent_id = p.parent_id, content = p.text }
    local row = { id = p.id, koreader_text = L.vis(p.text), result = r.ok and (r.existed and "200 existing" or "201 created")
        or (tostring(r.status) .. " " .. tostring(r.kind)), error = not r.ok and r.error or nil }
    if r.ok then
        for _, d in ipairs(B.server_state().documents) do
            if d.id == r.id then row.offset = d.highlight_offset end
        end
    end
    -- What a stricter matcher than the stand-in's would see: equal to
    -- Reader's plain text after collapsing ASCII white space only?
    local ascii = p.text:gsub("[ \t\r\n]+", " ")
    local strict = plain[p.parent_id]:gsub("[ \t\r\n]+", " ")
    row.in_plain_text_ascii_ws = strict:find(ascii, 1, true) ~= nil
    create_table[#create_table + 1] = row
end
B.fact("create_table", create_table)

B.fact("failures", failures)
B.eq(#failures, 0, "placement failures: " .. table.concat(failures, "; "))
