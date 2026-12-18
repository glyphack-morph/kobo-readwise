--[[
Finds a Reader highlight's passage in the open book and returns its two
ends, checked against the book's own text. Nothing here knows KOReader:
the caller passes `book`, a small adapter over the open document
(Kodoc.book gives it):
  book.find(pattern)  every hit of the plain text pattern, in document
                      order: { { start = pos, finish = pos, prefix,
                      suffix }, ... }; prefix is true when the hit begins
                      inside a word, suffix when it ends inside one
  book.text(a, b)     the book's text between two positions
  book.before(a, b)   true when a comes before b
  book.ratio(pos)     how far into the text pos is, 0..1, on the scale of
                      offset_ratio. It may be slow (Kodoc reads the text
                      up to pos).
  book.rough(pos)     optional: the same, cheap and less exact. With it,
                      ratio is only asked for the Placement.EXACT hits
                      that rough puts nearest.

KOReader's search never matches across two paragraphs (block elements),
and on older versions not even across an inline tag such as <em>. So the
passage is split into its paragraphs (Reader separates them with line
breaks). A short single paragraph is searched whole; anything else is
searched by its anchors: the beginning of the first paragraph and the
end of the last one, the end paired with the start hit before it. When
an anchor has no hit at all (it may cross a tag the search cannot cross)
a shorter one is tried. Every search walks the whole book, which is slow
on the device, so there are as few as possible: one for a short passage,
two for most others, and at most Placement.MAX_SEARCHES.

A candidate counts only when the book's text between its ends, after
normalize(), equals the passage after normalize(): only whitespace may
differ (runs of white space, non-breaking spaces, soft hyphens, zero
width characters). The stored text is never changed; normalize() only
builds patterns and comparisons.

Several candidates (a single word is often in a text many times, and the
search also finds it inside longer words): whole words count before parts
of words, since Reader's apps select whole words; among those the one
nearest to offset_ratio (where Reader says the highlight is, 0..1) wins.
Reader's offset is near the place, not exactly on it (seen in a real
account: 4 to 12 characters off in texts of 30,000, and far off for a
highlight made with the browser extension). Without a ratio the answer is
"ambiguous" rather than a guess.

Placement.find{ text, offset_ratio, book } returns
  { ok = true, pos0, pos1, text = the book's text between them }
  { ok = false, kind = "not_found" | "ambiguous" | "mismatch" | "invalid",
    error }
"not_found": no search hit at all; "mismatch": hits, but the book's text
between them is not the passage; "invalid": no text to look for.
]]

local Placement = {}

-- Anchor lengths tried in turn, in characters (bytes of UTF-8, cut at a
-- word boundary when there is one).
Placement.ANCHORS = { 64, 24, 10 }
-- A single paragraph up to this many bytes is searched whole first.
Placement.WHOLE_MAX = 160
-- Most searches one find() makes.
Placement.MAX_SEARCHES = 7
-- Most text comparisons one find() makes; each reads the book's text
-- between two candidate ends.
Placement.MAX_CHECKS = 200
-- Most hits whose exact place (book.ratio) is asked for when the book
-- also gives a rough one.
Placement.EXACT = 8

local NBSP = "\194\160"
local SOFT_HYPHEN = "\194\173"
-- Zero width space, non-joiner, joiner, word joiner, byte order mark.
local INVISIBLE = { "\226\128\139", "\226\128\140", "\226\128\141", "\226\129\160", "\239\187\191" }

-- The text as it is compared and searched: non-breaking spaces become
-- spaces, soft hyphens and zero width characters go, runs of white space
-- become one space, and the ends are trimmed.
function Placement.normalize(s)
    if type(s) ~= "string" then
        return ""
    end
    s = s:gsub(NBSP, " "):gsub(SOFT_HYPHEN, "")
    for _, c in ipairs(INVISIBLE) do
        s = s:gsub(c, "")
    end
    s = s:gsub("%s+", " ")
    return (s:gsub("^ ", ""):gsub(" $", ""))
end

-- The normalized paragraphs of a passage, empty ones left out.
local function paragraphs(text)
    local out = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local p = Placement.normalize(line)
        if p ~= "" then
            out[#out + 1] = p
        end
    end
    return out
end

-- Never cut inside a UTF-8 sequence: continuation bytes are 0x80..0xBF.
local function is_continuation(s, i)
    local b = s:byte(i)
    return b ~= nil and b >= 0x80 and b < 0xC0
end

-- The first `size` bytes of p, cut back to the last space when that
-- keeps at least half of them.
local function head(p, size)
    if #p <= size then
        return p
    end
    local cut = size
    while cut > 1 and is_continuation(p, cut + 1) do
        cut = cut - 1
    end
    local s = p:sub(1, cut)
    local space = s:match("^.*() ")
    if space and space - 1 >= size / 2 then
        s = s:sub(1, space - 1)
    end
    return s
end

-- The last `size` bytes of p, cut forward to the next space when that
-- keeps at least half of them.
local function tail(p, size)
    if #p <= size then
        return p
    end
    local from = #p - size + 1
    while from < #p and is_continuation(p, from) do
        from = from + 1
    end
    local s = p:sub(from)
    local space = s:find(" ", 1, true)
    if space and #s - space >= size / 2 then
        s = s:sub(space + 1)
    end
    return s
end

-- Runs book.find with a budget and without repeating a pattern.
local function searcher(book)
    local done, count = {}, 0
    return function(pattern)
        if done[pattern] then
            return done[pattern]
        end
        if count >= Placement.MAX_SEARCHES then
            return {}
        end
        count = count + 1
        local hits = book.find(pattern) or {}
        done[pattern] = hits
        return hits
    end
end

-- The hits of the first anchor in the ladder that has any.
local function anchor_hits(search, p, cut)
    for _, size in ipairs(Placement.ANCHORS) do
        local hits = search(cut(p, size))
        if #hits > 0 then
            return hits
        end
    end
    return {}
end

-- Puts the hits nearest to `ratio` first.
local function nearest_first(book, hits, ratio)
    if #hits < 2 then
        return
    end
    local dist, at = {}, {}
    for i, h in ipairs(hits) do
        at[h] = i
        dist[h] = math.abs(((book.rough or book.ratio)(h.start) or 0) - ratio)
    end
    local function nearer(x, y)
        if dist[x] ~= dist[y] then
            return dist[x] < dist[y]
        end
        return at[x] < at[y]
    end
    table.sort(hits, nearer)
    if book.rough then
        local few = {}
        for i = 1, math.min(#hits, Placement.EXACT) do
            few[i] = hits[i]
            dist[few[i]] = math.abs((book.ratio(few[i].start) or 0) - ratio)
        end
        table.sort(few, nearer)
        for i, h in ipairs(few) do
            hits[i] = h
        end
    end
end

-- The hits in the order they are tried: whole words before the ones that
-- `partial` says are part of a word, and with a ratio the nearest first.
local function ordered(book, hits, ratio, partial)
    local whole, parts = {}, {}
    for _, h in ipairs(hits) do
        local list = partial(h) and parts or whole
        list[#list + 1] = h
    end
    if ratio then
        nearest_first(book, whole, ratio)
        nearest_first(book, parts, ratio)
    end
    for _, h in ipairs(parts) do
        whole[#whole + 1] = h
    end
    return whole
end

local function fail(kind, msg)
    return { ok = false, kind = kind, error = msg }
end

function Placement.find(args)
    local book = args.book
    local wanted = Placement.normalize(args.text)
    if wanted == "" then
        return fail("invalid", "no text to look for")
    end
    local paras = paragraphs(args.text)
    local ratio = type(args.offset_ratio) == "number" and args.offset_ratio or nil
    local search = searcher(book)
    local checks = 0
    local any_hit = false
    local found = {}

    -- Keeps the pair (a, b) when the book's text between them is the
    -- passage. Returns "match", "short" (the text is shorter than the
    -- passage, a later end may still match) or "long".
    local function check(a, b, partial)
        checks = checks + 1
        local text = book.text(a, b)
        local got = Placement.normalize(text)
        if got == wanted then
            found[#found + 1] = { pos0 = a, pos1 = b, text = text, partial = partial }
            return "match"
        end
        return #got < #wanted and "short" or "long"
    end
    -- With a ratio the candidates are tried in order of preference, so
    -- the first that is the passage is the answer.
    local function done()
        return checks >= Placement.MAX_CHECKS or (ratio ~= nil and #found > 0)
    end

    if #paras == 1 and #paras[1] <= Placement.WHOLE_MAX then
        local hits = ordered(book, search(paras[1]), ratio, function(h) return h.prefix or h.suffix end)
        for _, h in ipairs(hits) do
            any_hit = true
            if done() then break end
            check(h.start, h.finish, h.prefix or h.suffix)
        end
    end

    if #found == 0 then
        local starts = ordered(book, anchor_hits(search, paras[1], head), ratio, function(h) return h.prefix end)
        local ends = anchor_hits(search, paras[#paras], tail)
        any_hit = any_hit or #starts > 0 or #ends > 0
        for _, s in ipairs(starts) do
            if done() then break end
            for _, e in ipairs(ends) do
                -- The end hit must not begin before the start hit, nor
                -- end before it ends.
                if not book.before(e.start, s.start) and not book.before(e.finish, s.finish) then
                    if checks >= Placement.MAX_CHECKS then break end
                    local r = check(s.start, e.finish, s.prefix or e.suffix)
                    if r ~= "short" then break end
                end
            end
        end
    end

    if #found == 0 then
        if any_hit then
            return fail("mismatch", "the book's text at the passage differs from Reader's")
        end
        return fail("not_found", "the passage is not in the book")
    end
    local best = found[1]
    if not ratio then
        local whole = {}
        for _, c in ipairs(found) do
            if not c.partial then
                whole[#whole + 1] = c
            end
        end
        local pool = #whole > 0 and whole or found
        if #pool > 1 then
            return fail("ambiguous", "the passage is in the book " .. #pool .. " times")
        end
        best = pool[1]
    end
    return { ok = true, pos0 = best.pos0, pos1 = best.pos1, text = best.text }
end

return Placement
