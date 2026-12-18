local T = require("helper")
local H = require("koboreadwise.highlights")

local function plan(known, here, there, extra)
    local args = { known = known, here = here, there = there }
    for k, v in pairs(extra or {}) do args[k] = v end
    return H.plan(args)
end

local function ops(actions)
    local out = {}
    for i, a in ipairs(actions) do out[i] = a.op .. ":" .. tostring(a.id or a.key) end
    return table.concat(out, " ")
end

local function placed(text, note)
    return { text = text, note = note, offset = 10, state = "placed" }
end

T.case("is_highlight: text and a drawer", function()
    T.truthy(H.is_highlight({ text = "a", drawer = "lighten" }))
    T.falsy(H.is_highlight({ text = "in Chapter 1" }), "a page bookmark has no drawer")
    T.falsy(H.is_highlight({ drawer = "lighten" }))
    T.falsy(H.is_highlight({ text = "", drawer = "lighten" }))
    T.falsy(H.is_highlight(nil))
end)

T.case("merge_notes keeps both and says which is which", function()
    T.eq(H.merge_notes("mine", "theirs"), "On the Kobo:\nmine\n\nIn Reader:\ntheirs")
    T.eq(H.merge_notes(" same ", "same"), "same")
    T.eq(H.merge_notes("", "theirs"), "theirs")
    T.eq(H.merge_notes("mine", nil), "mine")
    T.eq(H.merge_notes(nil, nil), "")
end)

T.case("nothing at all", function()
    T.same(plan(nil, {}, nil), {})
    T.same(plan({}, nil, nil), {})
    T.same(plan({}, {}, {}), {})
end)

T.case("a new device highlight is created", function()
    local a = plan({}, { { key = "k1", text = "Hello world", note = "n" } }, nil)
    T.same(a, { { op = "create", key = "k1", keys = { "k1" }, text = "Hello world", note = "n" } })
end)

T.case("the same passage highlighted twice on the device: one create", function()
    local a = plan({}, {
        { key = "k1", text = "Hello  world", note = "first" },
        { key = "k2", text = "Hello world", note = "second" },
        { key = "k3", text = "Other", note = nil },
    }, nil)
    T.eq(#a, 2)
    T.same(a[1], { op = "create", key = "k1", keys = { "k1", "k2" }, text = "Hello  world", note = "first\n\nsecond" })
    T.same(a[2], { op = "create", key = "k3", keys = { "k3" }, text = "Other", note = "" })
end)

T.case("in sync: nothing to do", function()
    local known = { r1 = placed("Hello", "n") }
    T.same(plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "n " } }, {}), {})
    T.same(plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "n" } },
        { { id = "r1", text = "Hello", note = "n" } }), {}, "fetched but unchanged")
end)

T.case("nil and empty notes are the same", function()
    local known = { r1 = placed("Hello", nil) }
    T.same(plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "  " } },
        { { id = "r1", text = "Hello", note = "" } }), {})
end)

T.case("only the device changed the note: send", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "new" } }, nil)
    T.same(a, { { op = "send_note", id = "r1", key = "k1", keys = {}, note = "new" } })
    a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "new" } },
        { { id = "r1", text = "Hello", note = "old" } })
    T.same(a, { { op = "send_note", id = "r1", key = "k1", keys = {}, note = "new" } })
end)

T.case("the device cleared the note: send the empty note", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = nil } }, nil)
    T.same(a, { { op = "send_note", id = "r1", key = "k1", keys = {}, note = "" } })
end)

T.case("only Reader changed the note: take", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "old" } },
        { { id = "r1", text = "Hello", note = "theirs" } })
    T.same(a, { { op = "take_note", id = "r1", key = "k1", keys = { "k1" }, note = "theirs" } })
end)

T.case("both changed differently: merge to both sides", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "mine" } },
        { { id = "r1", text = "Hello", note = "theirs" } })
    T.same(a, { { op = "merge_note", id = "r1", key = "k1", keys = { "k1" },
        note = "On the Kobo:\nmine\n\nIn Reader:\ntheirs" } })
end)

T.case("both changed to the same text: only the record", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "same" } },
        { { id = "r1", text = "Hello", note = " same" } })
    T.same(a, { { op = "take_note", id = "r1", key = "k1", keys = {}, note = " same" } })
end)

T.case("one side cleared, the other edited: the edit wins", function()
    local known = { r1 = placed("Hello", "old") }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "" } },
        { { id = "r1", text = "Hello", note = "edited" } })
    T.same(a, { { op = "take_note", id = "r1", key = "k1", keys = { "k1" }, note = "edited" } })
    a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "edited" } },
        { { id = "r1", text = "Hello", note = nil } })
    T.same(a, { { op = "send_note", id = "r1", key = "k1", keys = {}, note = "edited" } })
end)

T.case("deleted on the device: delete in Reader, never import", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil) }
    local here = { { key = "k2", rw_id = "r2", text = "Other" } }
    T.same(plan(known, here, nil), { { op = "delete_there", id = "r1" } })
    T.same(plan(known, here, { { id = "r1", text = "Hello", note = "n" } }), { { op = "delete_there", id = "r1" } },
        "fetched again before Reader confirmed: still a delete, not an import")
end)

T.case("deleted on the device but the note changed in Reader: it comes back", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil) }
    local here = { { key = "k2", rw_id = "r2", text = "Other" } }
    T.same(plan(known, here, { { id = "r1", text = "Hello", note = "newer", offset = 4 } }),
        { { op = "import", id = "r1", text = "Hello", note = "newer", offset = 4 } })
end)

T.case("unreadable device side: never a delete, never a create", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil) }
    T.same(plan(known, nil, nil), {})
    T.same(plan(known, nil, { { id = "r2", text = "Other", note = nil } }), {})
end)

T.case("unreadable device side and a note changed in Reader: hold, refetch", function()
    local known = { r1 = placed("Hello", "n") }
    T.same(plan(known, nil, { { id = "r1", text = "Hello", note = "theirs" } }),
        { { op = "hold", id = "r1", reason = "unreadable", refetch = true } })
end)

T.case("every linked highlight missing from a sidecar with the mark: all deleted", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil), r3 = { text = "P", state = "pending" } }
    T.eq(ops(plan(known, {}, nil)), "delete_there:r1 delete_there:r2")
    T.eq(ops(plan(known, {}, nil, { lost = false })), "delete_there:r1 delete_there:r2")
end)

T.case("lost sidecar (no linked mark): placed highlights are placed again, never deleted", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil), r3 = { text = "P", state = "pending" },
        r4 = { text = "Gone", state = "gone" } }
    local a = plan(known, {}, { { id = "r2", text = "Other text", note = "fresh", offset = 77 } }, { lost = true })
    T.same(a, {
        { op = "import", id = "r1", text = "Hello", note = "n", offset = 10 },
        { op = "import", id = "r2", text = "Other text", note = "fresh", offset = 77 },
        { op = "forget", id = "r4" },
    }, "from the record, or from Reader when fetched; gone is still forgotten")
end)

T.case("lost sidecar: highlights the device has are compared as usual", function()
    local known = { r1 = placed("Hello", "n"), r2 = placed("Other", nil) }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "mine" } }, nil, { lost = true })
    T.same(a, {
        { op = "send_note", id = "r1", key = "k1", keys = {}, note = "mine" },
        { op = "import", id = "r2", text = "Other", offset = 10 },
    })
    T.same(plan(known, nil, nil, { lost = true }), {}, "an unreadable side still does nothing")
end)

T.case("import what Reader has and the device does not", function()
    local a = plan({}, {}, { { id = "r9", text = "New one", note = "x", offset = 3 } })
    T.same(a, { { op = "import", id = "r9", text = "New one", note = "x", offset = 3 } })
    T.same(plan({}, nil, { { id = "r9", text = "New one" } }),
        { { op = "import", id = "r9", text = "New one" } }, "also for a book never opened")
end)

T.case("pending: not imported again; a note change in Reader updates the record only", function()
    local known = { r1 = { text = "Hello", note = "old", state = "pending" } }
    T.same(plan(known, {}, { { id = "r1", text = "Hello", note = "old" } }), {})
    T.same(plan(known, {}, { { id = "r1", text = "Hello", note = "new" } }),
        { { op = "take_note", id = "r1", keys = {}, note = "new" } })
    T.same(plan(known, nil, { { id = "r1", text = "Hello", note = "new" } }),
        { { op = "take_note", id = "r1", keys = {}, note = "new" } })
    T.same(plan(known, {}, nil), {}, "absent from the device is normal for pending")
end)

T.case("unplaced: same as pending", function()
    local known = { r1 = { text = "Hello", note = nil, state = "unplaced", reason = "not_found" } }
    T.same(plan(known, {}, { { id = "r1", text = "Hello", note = "new" } }),
        { { op = "take_note", id = "r1", keys = {}, note = "new" } })
    T.same(plan(known, {}, nil), {})
end)

T.case("pending but already on the device (crash before save): link, compare from empty", function()
    local known = { r1 = { text = "Hello", note = "theirs", offset = 2, state = "pending" } }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "mine" } }, nil)
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = {}, text = "Hello", offset = 2, note = "" },
        { op = "merge_note", id = "r1", key = "k1", keys = { "k1" }, note = "On the Kobo:\nmine\n\nIn Reader:\ntheirs" },
    })
    a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "theirs" } }, nil)
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = {}, text = "Hello", offset = 2, note = "" },
        { op = "take_note", id = "r1", key = "k1", keys = {}, note = "theirs" },
    })
end)

T.case("an unlinked device highlight of a pending passage is linked, not created", function()
    local known = { r1 = { text = "Hello  world", note = "theirs", offset = 2, state = "unplaced" } }
    local a = plan(known, { { key = "k1", text = "Hello world", note = nil } }, nil)
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = { "k1" }, text = "Hello  world", offset = 2, note = "" },
        { op = "take_note", id = "r1", key = "k1", keys = { "k1" }, note = "theirs" },
    })
end)

T.case("an unlinked device highlight of a fetched unknown passage is linked, not imported", function()
    local a = plan({}, { { key = "k1", text = "Hello", note = "mine" } },
        { { id = "r1", text = "Hello", note = nil, offset = 5 } })
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = { "k1" }, text = "Hello", offset = 5, note = "" },
        { op = "send_note", id = "r1", key = "k1", keys = {}, note = "mine" },
    })
end)

T.case("two Reader highlights with the same text: create rather than guess", function()
    local a = plan({}, { { key = "k1", text = "Hello" } },
        { { id = "r1", text = "Hello" }, { id = "r2", text = "Hello" } })
    T.eq(ops(a), "create:k1 import:r1 import:r2")
end)

T.case("a duplicate of a placed passage joins its group", function()
    local known = { r1 = placed("Hello", "n") }
    local a = plan(known, {
        { key = "k1", rw_id = "r1", text = "Hello", note = "n" },
        { key = "k2", text = "Hello", note = "other" },
    }, nil)
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = { "k2" }, text = "Hello", offset = 10, note = "n" },
        { op = "send_note", id = "r1", key = "k1", keys = { "k1", "k2" }, note = "n\n\nother" },
    })
end)

T.case("a group: deleting one copy deletes nothing", function()
    local known = { r1 = placed("Hello", "n") }
    T.same(plan(known, { { key = "k2", rw_id = "r1", text = "Hello", note = "n" } }, {}), {})
end)

T.case("a group: clearing the note of one copy loses nothing", function()
    local known = { r1 = placed("Hello", "n") }
    local a = plan(known, {
        { key = "k1", rw_id = "r1", text = "Hello", note = "n" },
        { key = "k2", rw_id = "r1", text = "Hello", note = nil },
    }, nil)
    T.same(a, {})
end)

T.case("a group: a note change in Reader reaches every copy", function()
    local known = { r1 = placed("Hello", "n") }
    local a = plan(known, {
        { key = "k1", rw_id = "r1", text = "Hello", note = "n" },
        { key = "k2", rw_id = "r1", text = "Hello", note = "n" },
    }, { { id = "r1", text = "Hello", note = "theirs" } })
    T.same(a, { { op = "take_note", id = "r1", key = "k1", keys = { "k1", "k2" }, note = "theirs" } })
end)

T.case("a group after a send is stable", function()
    local known = { r1 = placed("Hello", "n\n\nother") }
    T.same(plan(known, {
        { key = "k1", rw_id = "r1", text = "Hello", note = "n\n\nother" },
        { key = "k2", rw_id = "r1", text = "Hello", note = "n\n\nother" },
    }, {}), {})
end)

T.case("after a two copy create the group is stable", function()
    local here = {
        { key = "k1", text = "Hello", note = "first" },
        { key = "k2", text = "Hello", note = "second" },
    }
    local c = plan({}, here, nil)[1]
    local entry = H.after_create(nil, { text = c.text, note = c.note }, { id = "r1", existed = false, offset = 1 })
    T.same(entry, { text = "Hello", note = "first\n\nsecond", offset = 1, state = "placed" })
    here[1].rw_id, here[2].rw_id = "r1", "r1"
    T.same(plan({ r1 = entry }, here, nil), {})
end)

T.case("linked on the device, record lost, Reader note unknown: link, send nothing", function()
    local a = plan({}, { { key = "k1", rw_id = "r1", text = "Hello", note = "mine" } }, nil)
    T.same(a, { { op = "link", id = "r1", key = "k1", keys = {}, text = "Hello", note = "mine" } })
end)

T.case("linked on the device, record lost, fetched: link and compare from empty", function()
    local a = plan({}, { { key = "k1", rw_id = "r1", text = "Hello", note = "mine" } },
        { { id = "r1", text = "Hello", note = "mine", offset = 3 } })
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = {}, text = "Hello", offset = 3, note = "" },
        { op = "take_note", id = "r1", key = "k1", keys = {}, note = "mine" },
    })
end)

T.case("gone: left alone on the device, forgotten once deleted there", function()
    local known = { r1 = { text = "Hello", note = "n", state = "gone" } }
    T.same(plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "edited" } }, nil), {},
        "an edit on a gone highlight is not sent")
    T.same(plan(known, {}, nil), { { op = "forget", id = "r1" } })
    T.same(plan(known, nil, nil), {}, "not when the device side is unreadable")
end)

T.case("gone is not a link target for new device highlights", function()
    local known = { r1 = { text = "Hello", note = "n", state = "gone" } }
    T.eq(ops(plan(known, { { key = "k1", text = "Hello" } }, nil)), "create:k1 forget:r1")
end)

T.case("gone but Reader has it again while on the device: link, compare", function()
    local known = { r1 = { text = "Hello", note = "n", offset = 1, state = "gone" } }
    local a = plan(known, { { key = "k1", rw_id = "r1", text = "Hello", note = "n" } },
        { { id = "r1", text = "Hello", note = "n", offset = 2 } })
    T.same(a, {
        { op = "link", id = "r1", key = "k1", keys = {}, text = "Hello", offset = 2, note = "" },
        { op = "take_note", id = "r1", key = "k1", keys = {}, note = "n" },
    })
end)

T.case("after_create: a new highlight", function()
    T.same(H.after_create(nil, { text = "T", note = "n" }, { id = "r1", existed = false, offset = 7 }),
        { text = "T", note = "n", offset = 7, state = "placed" })
end)

T.case("after_create: existed with an id already known keeps the record", function()
    local entry = placed("T", "theirs")
    T.eq(H.after_create(entry, { text = "T", note = "mine" }, { id = "r1", existed = true, note = "theirs" }), entry)
    -- The next plan: the new copy joins the group; both notes kept.
    local a = plan({ r1 = entry }, {
        { key = "k1", rw_id = "r1", text = "T", note = "theirs" },
        { key = "k2", rw_id = "r1", text = "T", note = "mine" },
    }, nil)
    T.same(a, { { op = "send_note", id = "r1", key = "k1", keys = { "k1", "k2" }, note = "theirs\n\nmine" } })
end)

T.case("after_create: existed with an id already known as pending: both notes kept", function()
    local entry = { text = "T", note = "theirs", state = "pending" }
    T.eq(H.after_create(entry, { text = "T", note = "mine" }, { id = "r1", existed = true }), entry)
    local a = plan({ r1 = entry }, { { key = "k2", rw_id = "r1", text = "T", note = "mine" } }, nil)
    T.eq(ops(a), "link:r1 merge_note:r1")
    T.eq(a[2].note, "On the Kobo:\nmine\n\nIn Reader:\ntheirs")
end)

T.case("after_create: existed, unknown before, with Reader's note: pending, then merged", function()
    local entry = H.after_create(nil, { text = "T", note = "mine" }, { id = "r1", existed = true, note = "theirs", offset = 3 })
    T.same(entry, { text = "T", note = "theirs", offset = 3, state = "pending" })
    local a = plan({ r1 = entry }, { { key = "k1", rw_id = "r1", text = "T", note = "mine" } }, nil)
    T.eq(ops(a), "link:r1 merge_note:r1")
end)

T.case("after_create: existed without a note in the answer: the sent note is agreed", function()
    T.same(H.after_create(nil, { text = "T", note = "mine" }, { id = "r1", existed = true }),
        { text = "T", note = "mine", state = "placed" })
end)

T.case("actions come in a fixed order", function()
    local known = {
        a = placed("A", "x"), b = placed("B", nil), c = { text = "C", state = "gone" },
        d = placed("D", nil),
    }
    local here = {
        { key = "ka", rw_id = "a", text = "A", note = "y" },
        { key = "kd", rw_id = "d", text = "D" },
        { key = "kn", text = "New" },
    }
    local there = { { id = "z", text = "Z" }, { id = "b", text = "B" } }
    T.eq(ops(plan(known, here, there)), "create:kn send_note:a delete_there:b import:z forget:c")
end)
