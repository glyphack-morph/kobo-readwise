-- Single words and the shapes of a real account (fixtures/words.json), end
-- to end in the real KOReader: a word highlighted in Reader lands on the
-- right one of its places in the book, though the book has it several
-- times, inside longer words and in the title block, and though Reader's
-- offset is only near it; a passage over a paragraph and a block quote and
-- one made with the browser extension are placed; a word highlighted on
-- the device goes to Reader once and stays where the owner put it.
-- bench: server=words timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Kodoc = require("koboreadwise.kodoc")

local DOC = "doc_slow_water"

L.setup()

-- 1. The first sync takes the document and its highlights.
local r = L.sync("1-first")
B.eq(L.problems(r), "", "first sync: nothing to look at")
B.eq(r.taken.documents, 1)
B.eq(r.taken.highlights, 5, "five highlights; their notes are not highlights")
B.eq(L.record(DOC).highlights.hl_tide.note, "tide → جزر و مد", "a note in another script arrives whole")

-- 2. Opening the book places them.
local ui = L.open(DOC)
local items, n = L.by_rw_id(ui)
B.fact("unplaced", (function()
    local out = {}
    for id, entry in pairs(L.record(DOC).highlights) do
        if entry.state ~= "placed" then out[#out + 1] = id .. ": " .. tostring(entry.state) .. " " .. tostring(entry.reason) end
    end
    table.sort(out)
    return table.concat(out, "; ")
end)())
B.eq(n, 5, "all five are in the book")

-- The place of a phrase the book has exactly once.
local function once(phrase)
    local hits = ui.document:findAllText(phrase, false, 0, 10, false, Kodoc.SEARCH_FLAGS)
    ui.document:clearSelection()
    B.eq(hits and #hits or 0, 1, "the book has this once: " .. phrase)
    return hits[1]
end
-- How often the book has a word, anywhere.
local function count(word)
    local hits = ui.document:findAllText(word, false, 0, 50, false, Kodoc.SEARCH_FLAGS)
    ui.document:clearSelection()
    return hits and #hits or 0
end
B.fact("book_has", "tide " .. count("tide") .. " times, water " .. count("water") .. ", art " .. count("art"))
B.check(count("tide") >= 7 and count("water") >= 6 and count("art") >= 8, "the words are there many times")

B.eq(items.hl_tide.pos0, once("tide went out again").start,
    "tide: the whole word Reader means, not the nearer one inside tides")
B.eq(items.hl_tide.text, "tide")
B.eq(items.hl_tide.note, "tide → جزر و مد")
B.eq(items.hl_water.pos0, once("water was back").start,
    "water: the one after the picture, not the one before it or the one in the title")
B.eq(items.hl_water.text, "water")
B.eq(items.hl_art.pos0, once("art of waiting").start,
    "art: a whole word, though Reader's offset is nearer to charts")
B.eq(items.hl_art.text, "art")
B.eq(items.hl_quote.pos0, once("The harbour master is quoted as saying:").start, "the paragraph and the block quote: its start")
B.eq(items.hl_quote.pos1, once("your intention to come back.")["end"], "and its end")
B.eq(items.hl_web.pos0, once("Most of the time a delay").start, "made with the browser extension: its start")
B.eq(items.hl_web.pos1, once("The level may not be right yet.")["end"], "and its end, three block quotes on")
B.check(items.hl_web.note:find("\n", 1, true), "its note of two lines")
B.screenshot("words-placed")

-- 3. A word highlighted on the device, on the second of its places, with a
-- note, and the same word once more further on.
local before = L.reader()
local ferry = L.owner_highlight(ui, "ferry", nil, 2)
ferry.note = "ferry → کشتی"
local again = L.owner_highlight(ui, "ferry", nil, 4)
local placed = { ferry.pos0, again.pos0 }
B.check(placed[1] ~= placed[2], "two different places")
r = L.sync("2-word-from-the-device")
B.eq(L.problems(r), "", "second sync: nothing to look at")
B.eq(r.sent.highlights, 1, "the word goes to Reader once")
local docs = L.reader()
local made = {}
for id, d in pairs(docs) do
    if d.category == "highlight" and not before[id] then made[#made + 1] = d end
end
B.eq(#made, 1, "Reader has one new highlight")
B.eq(made[1].content, "ferry")
B.eq(made[1].notes, "ferry → کشتی", "with the note")
B.eq(made[1].parent_id, DOC)
B.eq(ferry.rw_id, made[1].id, "the device's highlight is linked to it")
B.eq(again.rw_id, made[1].id, "and so is the same word further on")
B.eq(ferry.pos0, placed[1], "both stay where the owner put them")
B.eq(again.pos0, placed[2])
local _, total = L.by_rw_id(ui)
B.eq(total, 7, "nothing was placed a second time")

-- 4. Again: nothing to do, nothing doubled.
r = L.sync("3-nothing")
B.eq(L.problems(r), "")
B.eq(r.sent.highlights, 0)
B.eq(r.taken.highlights, 0)
local after = L.reader()
local count_highlights = 0
for _, d in pairs(after) do
    if d.category == "highlight" then count_highlights = count_highlights + 1 end
end
B.eq(count_highlights, 6, "Reader has the five and the one from the device")
B.eq(#ui.annotation.annotations, 7, "the book has the five and the owner's two")
