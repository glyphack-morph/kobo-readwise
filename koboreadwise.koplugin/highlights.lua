--[[
Compares, for one document, three views of its highlights and returns
the list of actions that brings them together. Pure: nothing here talks
to the network or to KOReader; the sync engine carries the actions out.

  known  the record's highlights (store.lua): { [Reader id] = { text,
         note, offset, state, reason } }, note being the note both sides
         last agreed on
  here   what KOReader has (Kodoc.read): { { key, rw_id, text, note },
         ... }, or nil when KOReader's side could not be read or the book
         has no sidecar yet. nil never counts as "deleted" (rule 3).
  there  what was fetched from Reader this time: { { id, text, note,
         offset }, ... }, or nil when nothing was fetched. A fetch only
         returns highlights changed since the cursor, so absence from it
         never means deleted, it means "not changed since".
  lost   true when `here` was read but the sidecar does not carry the
         linked mark (Kodoc.read's linked is false): it is not the sidecar
         the links were written into (KOReader's Reset was used), so a
         placed highlight missing from it was not deleted by the owner.

Notes are compared after trimming, nil and "" being the same. A note is
decided three ways against the agreed one: only one side changed it, that
side wins; both changed it to different texts, both are kept in one
merged note (merge_notes) written to both sides; one side cleared it while
the other edited it, the edit wins. Nothing the owner wrote is dropped.

The same Reader highlight can be linked to several KOReader highlights
(the owner highlighted the same passage twice, or a create was answered
with a highlight that was already linked): they form one group. The
group's note is its one note, or, when its members differ, their notes
joined; every member is given the decided note.

An unlinked KOReader highlight whose text (after Placement.normalize) is
the text of exactly one Reader highlight this document knows of is linked
to it instead of being created again.

Actions, in this order (sync carries them out in order):
  { op = "link", id, key, keys, text, offset, note }
      the KOReader highlights in `keys` (maybe none) get rw_id = id, and
      the record becomes { text, note, offset, state = "placed" }. A note
      action for the same id may follow and changes the note again.
  { op = "create", key, keys, text, note }
      a passage highlighted on the device, not in Reader yet; keys are
      all the device highlights of that passage (key is the first).
      After the answer, link every key to the id and store
      Highlights.after_create(...) as the record.
  { op = "send_note", id, key, keys, note }   only the device changed it
  { op = "take_note", id, key, keys, note }   only Reader changed it (or
      both to the same text: then keys is empty and only the record
      changes)
  { op = "merge_note", id, key, keys, note }  both changed it differently
      For the three note actions: write `note` to Reader (send and merge
      only), set it on each KOReader highlight in `keys` (those that do
      not have it yet; key is the group's first, nil when the highlight is
      not on the device), then store it as the record's note.
  { op = "delete_there", id }
      it was placed and linked, and the owner deleted it on the device;
      after Reader confirms (a 404 counts), remove the record. Only when
      `here` is a real list and not `lost`.
  { op = "import", id, text, note, offset }
      Reader has it, the device does not and never had it: store it as
      pending and place it when the book is open. Also when the owner
      deleted it on the device but the note was changed in Reader since:
      the newer note is kept and the highlight comes back. And for every
      placed highlight missing from a `lost` sidecar: it is placed again
      (text, note and offset from Reader when fetched, else the record).
  { op = "hold", id, reason, refetch }
      nothing can be done safely now; tell the owner. reason
      "unreadable": Reader changed the note but KOReader's side could not
      be read; refetch = true: do not advance the highlights cursor, or
      the change would never be fetched again.
  { op = "forget", id }
      the record of a highlight Reader no longer has ("gone"), which the
      owner has now deleted on the device too: remove the record.

A record whose highlight was deleted on the device stays (state placed)
until Reader confirms the deletion, and while it is there the highlight
is never imported again.
]]

local Placement = require("koboreadwise.placement")

local Highlights = {}

local function clean(note)
    if type(note) ~= "string" then
        return ""
    end
    return (note:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- A KOReader annotation that is a highlight: it has text and a drawer.
-- Plain bookmarks (no drawer) are not.
function Highlights.is_highlight(item)
    return type(item) == "table" and type(item.text) == "string" and item.text ~= ""
        and item.drawer ~= nil and item.drawer ~= false
end

-- One note keeping both texts, saying which is which. When they are the
-- same, or one is empty, there is nothing to merge.
function Highlights.merge_notes(here, there)
    local h, t = clean(here), clean(there)
    if h == t or t == "" then
        return h
    end
    if h == "" then
        return t
    end
    return "On the Kobo:\n" .. h .. "\n\nIn Reader:\n" .. t
end

-- The note of a group of device highlights: its members' one note, or
-- their different non-empty notes joined. An empty note only counts when
-- all are empty, so clearing one of two copies loses nothing.
local function group_note(group)
    local seen, parts, first_raw = {}, {}, nil
    for _, item in ipairs(group) do
        local c = clean(item.note)
        if c ~= "" and not seen[c] then
            seen[c] = true
            parts[#parts + 1] = c
            first_raw = first_raw or item.note
        end
    end
    if #parts == 0 then
        return ""
    end
    if #parts == 1 then
        return first_raw
    end
    return table.concat(parts, "\n\n")
end

-- The members of the group whose note is not `note` yet.
local function keys_to_write(group, note)
    local c, out = clean(note), {}
    for _, item in ipairs(group) do
        if clean(item.note) ~= c then
            out[#out + 1] = item.key
        end
    end
    return out
end

local function first_key(group)
    return group[1] and group[1].key or nil
end

-- The three way decision for one highlight's note. Returns the op and
-- the note, or nil when nothing changed.
local function decide_note(base, device, reader)
    local b, d, r = clean(base), clean(device), clean(reader)
    local d_changed, r_changed = d ~= b, r ~= b
    if not d_changed and not r_changed then
        return nil
    end
    if d_changed and not r_changed then
        return "send_note", device
    end
    if r_changed and not d_changed then
        return "take_note", reader
    end
    if d == r or d == "" then
        return "take_note", reader
    end
    if r == "" then
        return "send_note", device
    end
    return "merge_note", Highlights.merge_notes(device, reader)
end

local function sorted_keys(...)
    local set, out = {}, {}
    for i = 1, select("#", ...) do
        for k in pairs(select(i, ...)) do
            if not set[k] then
                set[k] = true
                out[#out + 1] = k
            end
        end
    end
    table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
    return out
end

--[[
Highlights.plan{ known, here, there, lost } -> list of
actions (see the top). known may be nil (no highlights recorded).
]]
function Highlights.plan(args)
    local known = args.known or {}
    local here = args.here
    local there = {}
    for _, h in ipairs(args.there or {}) do
        if h.id ~= nil then
            there[h.id] = h
        end
    end

    -- Device highlights by the Reader id they carry; unlinked ones apart.
    local groups, unlinked = {}, {}
    for _, item in ipairs(here or {}) do
        if item.rw_id ~= nil then
            groups[item.rw_id] = groups[item.rw_id] or {}
            table.insert(groups[item.rw_id], item)
        else
            unlinked[#unlinked + 1] = item
        end
    end

    -- Texts this document knows of in Reader, to link instead of create.
    local by_text = {}
    local function offer(id, text)
        local t = Placement.normalize(text)
        if t == "" then return end
        by_text[t] = by_text[t] or {}
        by_text[t][id] = true
    end
    for id, entry in pairs(known) do
        if entry.state ~= "gone" then
            offer(id, entry.text)
        end
    end
    for id, h in pairs(there) do
        if known[id] == nil then
            offer(id, h.text)
        end
    end

    local links, creates, notes, deletes, imports, holds, forgets = {}, {}, {}, {}, {}, {}, {}

    -- Unlinked device highlights: linked by text, or created (one create
    -- per distinct passage).
    local to_link = {}
    local create_by_text = {}
    for _, item in ipairs(unlinked) do
        local t = Placement.normalize(item.text)
        local ids = by_text[t]
        local only, count = nil, 0
        for id in pairs(ids or {}) do
            only, count = id, count + 1
        end
        if count == 1 then
            groups[only] = groups[only] or {}
            table.insert(groups[only], item)
            to_link[only] = to_link[only] or {}
            table.insert(to_link[only], item.key)
        elseif t ~= "" then
            local c = create_by_text[t]
            if not c then
                c = { op = "create", key = item.key, keys = {}, text = item.text, members = {} }
                create_by_text[t] = c
                creates[#creates + 1] = c
            end
            table.insert(c.keys, item.key)
            table.insert(c.members, item)
        end
    end
    for _, c in ipairs(creates) do
        c.note = group_note(c.members)
        c.members = nil
    end

    local function note_action(id, group, base, reader)
        local op, note = decide_note(base, group_note(group), reader)
        if op then
            notes[#notes + 1] = { op = op, id = id, key = first_key(group), keys = keys_to_write(group, note),
                note = note }
        end
    end

    local function link(id, group, text, offset, note)
        links[#links + 1] = { op = "link", id = id, key = first_key(group), keys = to_link[id] or {},
            text = text, offset = offset, note = note }
    end

    for _, id in ipairs(sorted_keys(known, groups, there)) do
        local K, G, R = known[id], groups[id] or {}, there[id]
        local on_device = #G > 0
        if K == nil then
            if on_device then
                if R then
                    -- Linked on the device but not recorded (a crash
                    -- between link and save), or matched by text: no note
                    -- was agreed, so compare from empty.
                    link(id, G, R.text, R.offset, "")
                    note_action(id, G, "", R.note)
                else
                    -- Reader's note is not known: take the device's as
                    -- agreed rather than overwrite anything.
                    link(id, G, G[1].text, nil, group_note(G))
                end
            elseif R then
                imports[#imports + 1] = { op = "import", id = id, text = R.text, note = R.note, offset = R.offset }
            end
        elseif K.state == "placed" then
            if on_device then
                if to_link[id] then
                    link(id, G, K.text, K.offset, K.note)
                end
                note_action(id, G, K.note, R and R.note or K.note)
            elseif here == nil then
                if R and clean(R.note) ~= clean(K.note) then
                    holds[#holds + 1] = { op = "hold", id = id, reason = "unreadable", refetch = true }
                end
            elseif args.lost then
                -- Not in a sidecar that never held the link: place it again.
                local from = R or K
                imports[#imports + 1] = { op = "import", id = id, text = from.text, note = from.note,
                    offset = from.offset }
            elseif R and clean(R.note) ~= clean(K.note) then
                -- Deleted on the device, note changed in Reader since:
                -- keep the newer note.
                imports[#imports + 1] = { op = "import", id = id, text = R.text, note = R.note, offset = R.offset }
            else
                deletes[#deletes + 1] = { op = "delete_there", id = id }
            end
        elseif K.state == "gone" then
            if on_device then
                if R then
                    -- Reader has it again.
                    link(id, G, K.text, R.offset or K.offset, "")
                    note_action(id, G, "", R.note)
                end
            elseif here ~= nil then
                forgets[#forgets + 1] = { op = "forget", id = id }
            end
        else -- pending, unplaced
            if on_device then
                -- Placed meanwhile (a crash before the record was saved)
                -- or highlighted by hand: Reader's note was never on the
                -- device, so compare from empty.
                link(id, G, K.text, K.offset, "")
                note_action(id, G, "", R and R.note or K.note)
            elseif R and clean(R.note) ~= clean(K.note) then
                notes[#notes + 1] = { op = "take_note", id = id, key = nil, keys = {}, note = R.note }
            end
        end
    end

    local out = {}
    for _, list in ipairs({ links, creates, notes, deletes, imports, holds, forgets }) do
        for _, a in ipairs(list) do
            out[#out + 1] = a
        end
    end
    return out
end

--[[
Whether `here` (as for plan) holds text of the owner's that Reader never
took and never will: a changed note on a highlight Reader no longer has
("gone" in the record), or, when Reader no longer has the document itself
(document_gone), any changed note and any highlight that was never sent. A
note on a linked highlight the record does not know may have changed.
]]
function Highlights.stranded(known, here, document_gone)
    for _, item in ipairs(here or {}) do
        local entry = known and known[item.rw_id or ""]
        if item.rw_id == nil then
            if document_gone then return true end
        elseif (document_gone or (entry and entry.state == "gone"))
                and clean(item.note) ~= "" and clean(item.note) ~= clean(entry and entry.note) then
            return true
        end
    end
    return false
end

--[[
The record to store after a create was answered.
  entry   the record's entry for answer.id before the create, or nil
  sent    { text, note } as sent
  answer  { id, existed = true when Reader answered with a highlight it
          already had, note = that highlight's note when the answer
          carried it (nil when it did not), offset }
An id already recorded keeps its record: the next plan sees the new
device highlight in its group. A new highlight is placed with the note
sent. An existing one Reader answered with its note is stored as pending
with Reader's note, so the next plan links it and compares the two notes
from empty (merging them when both have text) instead of overwriting
Reader's. When the answer did not carry the note, the sent note is taken
as agreed (Reader's own is then not overwritten until one side edits).
]]
function Highlights.after_create(entry, sent, answer)
    if entry ~= nil then
        return entry
    end
    if answer.existed and answer.note ~= nil then
        return { text = sent.text, note = answer.note, offset = answer.offset, state = "pending" }
    end
    return { text = sent.text, note = sent.note, offset = answer.offset, state = "placed" }
end

return Highlights
