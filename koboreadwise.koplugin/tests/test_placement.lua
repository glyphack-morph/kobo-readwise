local T = require("helper")
local Placement = require("koboreadwise.placement")

--[[
A fake open book. `blocks` is a list of paragraphs, each a list of text
nodes (an inline tag such as <em> splits a paragraph into nodes). As in
crengine, a search never crosses two paragraphs; with enhanced = true it
crosses the nodes of one paragraph (KOReader's newer search flags), with
enhanced = false it stays inside one text node (older KOReader).
Positions are strings "b.n.o" (paragraph, node, byte offset), like
xpointers opaque to Placement.
]]
local function fake_book(blocks, enhanced)
    local book = { searches = {}, texts = 0 }
    local function pos(b, n, o) return b .. "." .. n .. "." .. o end
    local function parse(p)
        local b, n, o = p:match("^(%d+)%.(%d+)%.(%d+)$")
        return tonumber(b), tonumber(n), tonumber(o)
    end
    -- Global byte index of a position, paragraphs joined by one "\n".
    local function index(p)
        local b, n, o = parse(p)
        local i = 0
        for bi = 1, b - 1 do
            for _, node in ipairs(blocks[bi]) do i = i + #node end
            i = i + 1
        end
        for ni = 1, n - 1 do i = i + #blocks[b][ni] end
        return i + o
    end
    local function whole()
        local parts = {}
        for bi, block in ipairs(blocks) do parts[bi] = table.concat(block) end
        return table.concat(parts, "\n")
    end
    -- The node and offset of byte `o` (0 based) of paragraph b.
    local function locate(b, o, is_end)
        local acc = 0
        for ni, node in ipairs(blocks[b]) do
            if o < acc + #node or (is_end and o == acc + #node) then
                return pos(b, ni, o - acc)
            end
            acc = acc + #node
        end
        return pos(b, #blocks[b], #blocks[b][#blocks[b]])
    end
    function book.find(pattern)
        book.searches[#book.searches + 1] = pattern
        local hits = {}
        for bi, block in ipairs(blocks) do
            if enhanced then
                local text = table.concat(block)
                local from = 1
                while true do
                    local s, e = text:find(pattern, from, true)
                    if not s then break end
                    -- As crengine does: a hit says when it begins or
                    -- ends inside a word.
                    hits[#hits + 1] = { start = locate(bi, s - 1), finish = locate(bi, e, true),
                        prefix = text:sub(s - 1, s - 1):match("%a") and true or nil,
                        suffix = text:sub(e + 1, e + 1):match("%a") and true or nil }
                    from = s + 1
                end
            else
                for ni, node in ipairs(block) do
                    local from = 1
                    while true do
                        local s, e = node:find(pattern, from, true)
                        if not s then break end
                        hits[#hits + 1] = { start = pos(bi, ni, s - 1), finish = pos(bi, ni, e) }
                        from = s + 1
                    end
                end
            end
        end
        return hits
    end
    function book.text(a, b)
        book.texts = book.texts + 1
        local i, j = index(a), index(b)
        if j < i then i, j = j, i end
        return whole():sub(i + 1, j)
    end
    function book.before(a, b)
        return index(a) < index(b)
    end
    function book.ratio(p)
        return index(p) / #whole()
    end
    return book
end

local filler = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor."

T.case("normalize: spaces, non-breaking spaces, soft hyphens", function()
    T.eq(Placement.normalize("  a \n\t b\194\160c  "), "a b c")
    T.eq(Placement.normalize("hy\194\173phen"), "hyphen")
    T.eq(Placement.normalize("zero\226\128\139width"), "zerowidth")
    T.eq(Placement.normalize(nil), "")
end)

T.case("a short passage found once: one search", function()
    local book = fake_book({ { filler }, { "The quick brown fox jumps." }, { filler } }, true)
    local r = Placement.find{ text = "quick brown fox", book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.text, "quick brown fox")
    T.eq(book.text(r.pos0, r.pos1), "quick brown fox")
    T.eq(#book.searches, 1)
end)

T.case("the stored text is the book's, whitespace differences allowed", function()
    local book = fake_book({ { "Some\194\160text with a soft\194\173hyphen here." } }, true)
    local r = Placement.find{ text = "Some  text with a softhyphen", book = book }
    T.falsy(r.ok, "the pattern has a plain space, the book a non-breaking one")
    -- Found by a shorter anchor that avoids it, verified with whitespace
    -- folded.
    book = fake_book({ { "Intro. A passage with\194\160a non-breaking space in it, long enough." } }, true)
    r = Placement.find{ text = "A passage with a non-breaking space in it", book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.text, "A passage with\194\160a non-breaking space in it")
end)

T.case("several hits without a ratio: ambiguous", function()
    local book = fake_book({ { "Repeat me." }, { filler }, { "Repeat me." } }, true)
    local r = Placement.find{ text = "Repeat me", book = book }
    T.eq(r.ok, false)
    T.eq(r.kind, "ambiguous")
end)

T.case("several hits with a ratio: the nearest", function()
    local book = fake_book({ { "Repeat me." }, { filler }, { filler }, { "Repeat me." } }, true)
    local r = Placement.find{ text = "Repeat me", book = book, offset_ratio = 0.9 }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "4.1.0")
    r = Placement.find{ text = "Repeat me", book = book, offset_ratio = 0.05 }
    T.eq(r.pos0, "1.1.0")
end)

T.case("several paragraphs: by the start of the first and the end of the last", function()
    local blocks = {
        { filler },
        { "First paragraph of the passage begins here and goes on for a while." },
        { "A middle paragraph." },
        { "The last paragraph ends right here. After it, more text." },
    }
    local book = fake_book(blocks, true)
    local text = "First paragraph of the passage begins here and goes on for a while.\n\nA middle paragraph.\nThe last paragraph ends right here."
    local r = Placement.find{ text = text, book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "2.1.0")
    T.eq(r.text, "First paragraph of the passage begins here and goes on for a while.\nA middle paragraph.\nThe last paragraph ends right here.")
    T.eq(#book.searches, 2)
end)

T.case("a long single paragraph: by its beginning and its end", function()
    local long = ("word "):rep(30) .. "the middle " .. ("more "):rep(30) .. "final words."
    local book = fake_book({ { filler }, { "Before. " .. long .. " After." } }, true)
    local r = Placement.find{ text = long, book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.text, long)
    T.eq(#book.searches, 2)
    T.truthy(#book.searches[1] <= 64 and #book.searches[2] <= 64)
end)

T.case("an end anchor that also occurs inside the passage", function()
    local text = "Start of it, then the end bit, more words in between to make it long enough to need anchors, and once more the end bit"
    local book = fake_book({ { filler }, { text .. " and on." }, { "the end bit" } }, true)
    local r = Placement.find{ text = text, book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.text, text)
end)

T.case("older KOReader: an anchor across an inline tag falls back to a shorter one", function()
    local blocks = {
        { filler },
        { "He said ", "very", " loudly that the meeting was over and everyone should go home now please." },
    }
    local book = fake_book(blocks, false)
    local text = "He said very loudly that the meeting was over and everyone should go home now please."
    local r = Placement.find{ text = text, book = book }
    T.truthy(r.ok, r.error)
    T.eq(r.text, text)
    T.truthy(#book.searches <= Placement.MAX_SEARCHES)
    T.eq(book.searches[1], text, "the whole paragraph first")
end)

T.case("not found", function()
    local book = fake_book({ { filler } }, true)
    local r = Placement.find{ text = "Nowhere in this book", book = book }
    T.eq(r.ok, false)
    T.eq(r.kind, "not_found")
    T.truthy(#book.searches <= Placement.MAX_SEARCHES)
end)

T.case("mismatch: the ends are there but the text between differs", function()
    local blocks = {
        { "The beginning of a sentence that is long enough to be anchored, then something else entirely, and the ending of it." },
    }
    local book = fake_book(blocks, true)
    local text = "The beginning of a sentence that is long enough to be anchored, then a different middle, and the ending of it."
    local r = Placement.find{ text = text, book = book }
    T.eq(r.ok, false)
    T.eq(r.kind, "mismatch")
end)

T.case("no text: invalid", function()
    local r = Placement.find{ text = "  \n ", book = fake_book({ { filler } }, true) }
    T.eq(r.kind, "invalid")
end)

T.case("anchors never cut a UTF-8 character", function()
    local p = ("é"):rep(40) .. " " .. ("ü"):rep(40)
    local book = fake_book({ { "x " .. p .. " y" } }, true)
    local r = Placement.find{ text = p, book = book }
    T.truthy(r.ok, r.error)
    for _, s in ipairs(book.searches) do
        T.falsy(s:find("[\128-\191]$") and not s:find("[\192-\255][\128-\191]$"), "cut inside a character: " .. s)
        local first = s:byte(1)
        T.truthy(first < 0x80 or first >= 0xC0, "starts inside a character")
    end
end)

T.case("the number of searches stays within the budget", function()
    local book = fake_book({ { "a" } }, false)
    local text = ("unfindable words here "):rep(20) .. "\n" .. ("other unfindable words "):rep(20)
    Placement.find{ text = text, book = book }
    T.truthy(#book.searches <= Placement.MAX_SEARCHES, #book.searches .. " searches")
end)

T.case("a single word: whole words count before the word inside longer words", function()
    local blocks = { { "Every part of the start is smart." }, { filler }, { "The art of waiting." }, { filler },
        { "A party for the artist." } }
    local book = fake_book(blocks, true)
    -- Reader's offset is a little off and nearer to "part" at the very beginning.
    local r = Placement.find{ text = "art", book = book, offset_ratio = 0.02 }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "3.1.4", "the one whole word, not the nearer part of a word")
    T.eq(r.text, "art")
    -- Without an offset the one whole word is still the answer.
    r = Placement.find{ text = "art", book = fake_book(blocks, true) }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "3.1.4")
    -- Only inside longer words: the nearest of those.
    r = Placement.find{ text = "ar", book = fake_book(blocks, true), offset_ratio = 0.99 }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0:match("^%d+"), "5")
end)

T.case("a single word that is there several times: the nearest whole word, checked first", function()
    local blocks = { { "The tide came in." }, { filler }, { "Then the tide went out." }, { filler }, { filler },
        { "No tide today, only tides of people." } }
    local book = fake_book(blocks, true)
    local r = Placement.find{ text = "tide", book = book, offset_ratio = 0.3 }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "3.1.9")
    T.eq(book.texts, 1, "the nearest is tried first and is the answer")
    r = Placement.find{ text = "tide", book = fake_book(blocks, true) }
    T.eq(r.kind, "ambiguous")
    T.truthy(r.error:find("3 times", 1, true), r.error)
end)

T.case("a rough place narrows the hits, the exact place decides among the nearest", function()
    local blocks = {}
    for i = 1, 30 do
        blocks[i] = { "Line " .. i .. " has the word tide in it, and more text after it." }
    end
    local book = fake_book(blocks, true)
    local exact = book.ratio
    local asked = 0
    -- The rough place is off by three lines, as a picture above would make it.
    function book.rough(p)
        return exact(p) + 3 / 30
    end
    function book.ratio(p)
        asked = asked + 1
        return exact(p)
    end
    local target = exact("12.1.21")
    local r = Placement.find{ text = "tide", book = book, offset_ratio = target }
    T.truthy(r.ok, r.error)
    T.eq(r.pos0, "12.1.21", "the exact place wins over the rough one")
    T.eq(asked, Placement.EXACT, "the exact place is only asked for the nearest few")
end)
