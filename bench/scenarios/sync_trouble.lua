-- Sync when things go wrong, in the real KOReader against the stand-in:
-- Reader fails while the inbox is listed, the token is wrong, Reader asks
-- for a pause (the sync waits and goes on), Reader fails in the middle
-- (what was done stays, the next sync does the rest, nothing is sent
-- twice), the owner stops the sync while it waits, and Sync started by
-- the action a gesture can be bound to.
-- bench: server=basic timeout=300
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Event = require("ui/event")
local Trapper = require("ui/trapper")

local p = L.setup()

-- Every line the sync shows while it runs.
local lines = {}
local info = Trapper.info
Trapper.info = function(self, text, ...)
    lines[#lines + 1] = text
    return info(self, text, ...)
end
local function shown_line(part)
    for _, line in ipairs(lines) do
        if line:find(part, 1, true) then
            return line
        end
    end
end

local function config(values)
    local code = B.control("POST", "/__config", values)
    B.eq(code, 200, "the stand-in took the configuration")
end

-- 1. Reader fails while the inbox is listed: nothing is decided.
config{ fail = { { path = "/api/v3/list/", method = "GET", status = 502, count = 1 } } }
local r, shown = L.sync("1-list-fails")
B.eq(r.ok, false)
B.eq(r.stopped.step, "list")
B.check(shown:find("Sync stopped. Readwise has trouble of its own right now (HTTP 502", 1, true), shown)
B.check(shown:find("Sync again does the rest", 1, true), shown)
B.eq(L.record("doc_cafe"), nil, "nothing was downloaded")

-- 2. A wrong token.
assert(p.shared.settings:set("token", "not-the-token"))
r, shown = L.sync("2-wrong-token")
B.eq(r.stopped.kind, "token")
B.check(shown:find("did not accept the access token", 1, true), shown)
B.check(not shown:find("not-the-token", 1, true), "the token is not shown")
assert(p.shared.settings:set("token", B.token))

-- 3. Reader asks for a pause during the first sync: it waits and goes on.
config{ retry_after = 2, force_429 = 1 }
lines = {}
local started = os.time()
r, shown = L.sync("3-pause")
B.eq(L.problems(r), "")
B.eq(r.ok, true, "the sync finished after the pause")
B.eq(r.taken.documents, 4)
B.check(os.time() - started >= 2, "it waited")
B.check(shown_line("Readwise asks for a pause. Going on in 2 s"), "the pause was shown: " .. table.concat(lines, " / "))
B.check(shown_line("Reading the inbox"), "progress: the inbox")
B.check(shown_line("Downloading 1 of 4"), "progress: the downloads")
B.check(shown_line("picture 1 of"), "progress: the pictures")
B.fact("progress_lines", lines)

-- 4. Reader fails in the middle of a document: what was done stays, the
-- next sync does the rest and creates nothing twice.
local ui = L.open("doc_cafe")
local mine = L.owner_highlight(ui, "Sunday is for the", "not for work.")
ui:handleEvent(Event:new("GotoPage", ui.document:getPageCount()))
B.sleep(0.2)
B.close()
config{ fail = { { path = "/api/v3/update/", method = "PATCH", status = 500, count = 1 } } }
r, shown = L.sync("4-update-fails")
B.eq(r.ok, false)
B.eq(r.stopped.step, "documents")
B.eq(r.sent.highlights, 1, "the highlight was created before Reader failed")
B.check(shown:find("Highlights sent to Reader: 1", 1, true), "what was done is listed: " .. shown)
local linked = B.sidecar_data(L.record("doc_cafe").file).annotations
local rw_id
for _, item in ipairs(linked) do
    if item.text == mine.text then
        rw_id = item.rw_id
    end
end
B.check(rw_id, "and the device highlight carries its Reader id already")
r, shown = L.sync("5-the-rest")
B.eq(L.problems(r), "")
B.eq(r.ok, true)
B.eq(r.sent.highlights, 0, "not created again")
B.eq(r.sent.positions, 1, "the position that was held up went through")
local docs = L.reader()
local copies = 0
for _, d in pairs(docs) do
    if d.parent_id == "doc_cafe" and d.content == mine.text then
        copies = copies + 1
    end
end
B.eq(copies, 1, "Reader has the highlight once")

-- 5. The owner stops the sync while it waits for Reader.
config{ retry_after = 6, force_429 = 1 }
L.start_sync()
B.wait(function() return L.top_text():find("Readwise asks for a pause", 1, true) end, 30, "the pause message")
B.screenshot("pause")
L.top():onTapClose() -- a tap on the message
B.wait(function() return L.top_text() == "Stop the sync?" end, 30, "the question")
B.screenshot("stop-question")
L.top().ok_callback() -- Stop
r, shown = L.wait_report("6-stopped")
B.eq(r.ok, false)
B.eq(r.stopped.kind, "cancelled")
B.check(shown:find("Sync stopped. What was done so far is saved", 1, true), shown)
r, shown = L.sync("7-after-stop")
B.eq(r.ok, true, "the next sync runs as usual")
B.check(shown:find("Nothing had changed on either side.", 1, true), shown)

-- 6. Sync as the action a gesture or shortcut can be bound to.
local Dispatcher = require("dispatcher")
B.check(Dispatcher.registerAction, "KOReader's dispatcher is there")
L.expect_report()
B.fm():handleEvent(Event:new("ReadwiseSync"))
r, shown = L.wait_report("8-by-action")
B.check(r.ok, "the action ran a sync")
B.check(shown:find("Nothing had changed on either side.", 1, true), shown)
