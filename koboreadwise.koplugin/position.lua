--[[
Reading position, pure: no KOReader, no clock, no files.

Reader keeps one number per document, reading_progress from 0 to 1. The
device sends the fraction at the top of the page it shows, (page - 1) /
pages, and 1 only for a finished document, so a page never claims to be
the end. A fraction fetched from Reader opens the page that holds it.

Which side wins is decided against the last value both sides agreed on
(the record's progress): a side "moved" when it is at least one page away
from it. Only one moved: that one wins, also backwards (the owner went
back to reread). Both moved: the more recent one wins when both times are
known, otherwise the further one. Sending a value and fetching it back
gives the same page and "none", so a position never bounces.

A page count can differ between the device and Reader's idea of the
document, and Reader may round what it stores, so page() allows a hair
of a page (Position.TOLERANCE) before it counts as the next page down.
]]

local Position = {}

-- Part of a page a fraction may fall short of a page's top and still
-- open that page (rounding in Reader or in floating point).
Position.TOLERANCE = 0.01

-- How far one side must move, as a fraction, when the page count is not
-- known: about a page of a 100 page document.
Position.UNKNOWN_STEP = 0.01

local function valid_pages(pages)
    return type(pages) == "number" and pages >= 1
end

-- The fraction to send for `page` of `pages`; 1 when finished.
function Position.fraction(page, pages, finished)
    if finished then
        return 1
    end
    if not valid_pages(pages) or type(page) ~= "number" then
        return 0
    end
    pages = math.floor(pages)
    page = math.max(1, math.min(math.floor(page), pages))
    return (page - 1) / pages
end

-- The page, 1 to pages, that holds `fraction`.
function Position.page(fraction, pages)
    if not valid_pages(pages) then
        return 1
    end
    pages = math.floor(pages)
    if type(fraction) ~= "number" or fraction ~= fraction then
        return 1
    end
    local page = math.floor(fraction * pages + Position.TOLERANCE) + 1
    return math.max(1, math.min(page, pages))
end

-- One page as a fraction (what counts as moving).
local function step(pages)
    if valid_pages(pages) then
        return 1 / math.floor(pages)
    end
    return Position.UNKNOWN_STEP
end

local function moved(value, base, one_page)
    if value == nil then
        return false
    end
    -- The tolerance keeps a value sent and fetched back (or rounded by
    -- Reader) from counting as a move.
    local threshold = one_page * (1 - Position.TOLERANCE)
    if base == nil then
        return value >= threshold
    end
    return math.abs(value - base) >= threshold
end

--[[
Position.decide{ base, here, there, pages, here_time, there_time }
  base        the last agreed fraction, nil before the first sync of it
  here        the device's fraction, nil when it could not be read
  there       Reader's fraction, nil when Reader has none (counts as 0)
  pages       the device's page count, for what one page is
  here_time, there_time  when each side last moved (any comparable
              numbers, for example seconds), nil when unknown
Returns "send", "take" or "none", and the value both sides hold after
that step (here for send, there for take; for none the base, or there
when both moved to the same page), for the caller to keep as the new
agreed value. nil when nothing is agreed yet.
]]
function Position.decide(args)
    local base, here = args.base, args.here
    local there = args.there or 0
    local one_page = step(args.pages)
    local here_moved = moved(here, base, one_page)
    local there_moved = moved(there, base, one_page)
    if here_moved and not there_moved then
        return "send", here
    end
    if there_moved and not here_moved then
        return "take", there
    end
    if not here_moved then
        return "none", base
    end
    -- Both moved.
    if math.abs(here - there) < one_page * (1 - Position.TOLERANCE) then
        return "none", there
    end
    local ht, tt = args.here_time, args.there_time
    if type(ht) == "number" and type(tt) == "number" and ht ~= tt then
        if ht > tt then
            return "send", here
        end
        return "take", there
    end
    if here > there then
        return "send", here
    end
    return "take", there
end

return Position
