--[[
Epub.build in the real KOReader: an EPUB from each fixture article, built
with the real builder and zip writer from what the stand-in serves through
the plugin's own API client and HTTPS client, then opened in KOReader.
Checks: opens without a dialog, every block of Reader's plain text is in
the book's text (nothing swallowed after an unclosed <img> or <br>), named
entities show as their characters, pictures are drawn (screenshots), the
table of contents has the headings, KOReader finds the cover, title and
author are the document's. Records text_length against the stand-in's
plain_text length.

  bench/run.sh bench/scenarios/epub.lua
]]
-- bench: server=basic timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_epubs.lua")(B)
local Placement = require("koboreadwise.placement")

local books = L.build_all(B.docs)
local plain = L.plain_texts()

-- The text of the whole book (its body node; KOReader puts nothing
-- between blocks here).
local function book_text(doc)
    return doc:getTextFromXPointer("/body/DocFragment[1]/body") or ""
end

-- Goes to the page holding `pattern` and takes a screenshot.
local function shot_at(ui, pattern, name)
    local hits = ui.document:findAllText(pattern, false, 0, 1, false, 0xFF)
    ui.document:clearSelection()
    B.check(hits and hits[1], "found " .. pattern)
    local page = ui.document:getPageFromXPointer(hits[1].start)
    ui:handleEvent(require("ui/event"):new("GotoPage", page))
    B.sleep(0.2)
    B.screenshot(name)
    return page
end

-- Pages with pictures, and characters named entities must give.
local PICTURES = {
    doc_small_tools = { "Three programs, one pipeline.", "What to leave out" },
    doc_cafe = { "The waiter called it" },
    doc_canal = { "Mile\194\160" .. "3, looking east.", "Mile\194\160" .. "6, looking east." },
}
local ENTITIES = {
    doc_small_tools = { "std::vector<T>", "a && b" },
    doc_cafe = { "Mme\194\160" .. "Beno\195\174t", "Wi\226\128\145" .. "Fi" },
    doc_canal = { "8\194\160mi & the path turned\226\128\166", "St Mary\226\128\153s rang ten" },
}

local summary = {}
for _, id in ipairs(L.ARTICLES) do
    local b = books[id]
    local fact = {
        images = b.result.images,
        skipped = b.result.skipped,
        cover = b.result.cover,
        text_length = b.result.text_length,
        plain_text_length = L.utf8_len(plain[id]),
        fetched = #b.fetched,
    }
    fact.text_length_ratio = fact.text_length / fact.plain_text_length
    B.log(id, "built", fact)

    local ui = B.open(b.path)
    local doc = ui.document
    fact.window_stack = B.window_stack()
    fact.pages = doc:getPageCount()
    B.eq(#B.window_stack(), 1, id .. ": nothing above the reader after opening")

    -- Title and author as KOReader shows them.
    fact.title = ui.doc_props.display_title
    fact.authors = ui.doc_props.authors
    B.eq(ui.doc_props.title, b.doc.title, id .. ": title")
    B.eq(ui.doc_props.authors, b.doc.author, id .. ": author")

    -- Table of contents.
    ui.toc:fillToc()
    local toc = {}
    for _, e in ipairs(ui.toc.toc or {}) do
        toc[#toc + 1] = { title = e.title, page = e.page, depth = e.depth }
    end
    fact.toc = toc

    -- Cover.
    local cover = doc:getCoverPageImage()
    fact.cover_found = cover ~= nil
    if cover then
        fact.cover_size = cover:getWidth() .. "x" .. cover:getHeight()
        cover:free()
    end

    -- Text: every block of Reader's plain text, normalized, inside the
    -- book's normalized text.
    local whole = book_text(doc)
    fact.book_text_chars = L.utf8_len(whole)
    local norm_book = Placement.normalize(whole)
    local missing = {}
    local blocks = 0
    for line in (plain[id] .. "\n"):gmatch("([^\n]*)\n") do
        local p = Placement.normalize(line)
        if p ~= "" then
            blocks = blocks + 1
            if not norm_book:find(p, 1, true) then
                missing[#missing + 1] = L.vis(p:sub(1, 120))
            end
        end
    end
    fact.blocks = blocks
    fact.blocks_missing = missing
    fact.book_text_tail = L.vis(whole:sub(-160))
    local soft = whole:match("spread.-sheet")
    if soft then fact.spreadsheet_in_body_text = L.vis(soft) end
    for _, e in ipairs(ENTITIES[id]) do
        B.check(whole:find(e, 1, true), id .. ": the book's text has " .. L.vis(e))
    end
    fact.picture_pages = {}
    for i, pattern in ipairs(PICTURES[id]) do
        fact.picture_pages[i] = shot_at(ui, pattern, id .. "-picture-" .. i)
    end
    summary[id] = fact
    B.fact(id, fact)

    B.eq(#missing, 0, id .. ": blocks of Reader's text missing from the book")
    B.check(fact.cover_found == b.result.cover, id .. ": KOReader finds the cover when there is one")
    B.check(math.abs(fact.text_length_ratio - 1) < 0.02, id .. ": text_length within 2 % of plain_text")
    local labels = {}
    for _, e in ipairs(toc) do labels[#labels + 1] = e.title end
    local heading_count = 0
    for _ in b.doc.html_content:gmatch("<h[123][ >]") do heading_count = heading_count + 1 end
    B.eq(#toc, heading_count, id .. ": one entry per heading (the title once): " .. table.concat(labels, " | "))
end
