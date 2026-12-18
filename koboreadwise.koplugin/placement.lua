--[[
Finds a Reader highlight's passage in the open book and returns its two
ends, checked against the book's own text. Nothing here knows KOReader:
the caller passes `book`, a small adapter over the open document
(Kodoc.book gives it):
  book.find(pattern)  every hit of the plain text pattern, in document
                      order: { { start = pos, finish = pos }, ... }
  book.text(a, b)     the book's text between two positions
  book.before(a, b)   true when a comes before b
  book.ratio(pos)     how far into the book pos is, 0..1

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
builds patterns and comparisons. Several candidates: the one nearest to
offset_ratio (where Reader says the highlight is, 0..1) wins; without a
ratio the answer is "ambiguous" rather than a guess.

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
    local search = searcher(book)
    local checks = 0
    local any_hit = false
    local found = {}

    -- Keeps the pair (a, b) when the book's text between them is the
    -- passage. Returns "match", "short" (the text is shorter than the
    -- passage, a later end may still match) or "long".
    local function check(a, b)
        checks = checks + 1
        local text = book.text(a, b)
        local got = Placement.normalize(text)
        if got == wanted then
            found[#found + 1] = { pos0 = a, pos1 = b, text = text }
            return "match"
        end
        return #got < #wanted and "short" or "long"
    end

    if #paras == 1 and #paras[1] <= Placement.WHOLE_MAX then
        for _, h in ipairs(search(paras[1])) do
            any_hit = true
            if checks >= Placement.MAX_CHECKS then break end
            check(h.start, h.finish)
        end
    end

    if #found == 0 then
        local starts = anchor_hits(search, paras[1], head)
        local ends = anchor_hits(search, paras[#paras], tail)
        any_hit = any_hit or #starts > 0 or #ends > 0
        -- Nearest to where Reader says first, so the budget is spent on
        -- the likely ones.
        local ratio = args.offset_ratio
        if type(ratio) == "number" and #starts > 1 then
            local dist = {}
            for _, s in ipairs(starts) do
                dist[s] = math.abs((book.ratio(s.start) or 0) - ratio)
            end
            local sorted = {}
            for i, s in ipairs(starts) do sorted[i] = s end
            table.sort(sorted, function(x, y) return dist[x] < dist[y] end)
            starts = sorted
        end
        for _, s in ipairs(starts) do
            -- With a ratio the starts are in order of nearness, so the
            -- first match is the answer.
            if checks >= Placement.MAX_CHECKS or (#found > 0 and type(ratio) == "number") then break end
            for _, e in ipairs(ends) do
                -- The end hit must not begin before the start hit, nor
                -- end before it ends.
                if not book.before(e.start, s.start) and not book.before(e.finish, s.finish) then
                    if checks >= Placement.MAX_CHECKS then break end
                    local r = check(s.start, e.finish)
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
    if #found > 1 then
        local ratio = args.offset_ratio
        if type(ratio) ~= "number" then
            return fail("ambiguous", "the passage is in the book " .. #found .. " times")
        end
        local best_d
        for _, c in ipairs(found) do
            local d = math.abs((book.ratio(c.pos0) or 0) - ratio)
            if best_d == nil or d < best_d then
                best, best_d = c, d
            end
        end
    end
    return { ok = true, pos0 = best.pos0, pos1 = best.pos1, text = best.text }
end

return Placement
