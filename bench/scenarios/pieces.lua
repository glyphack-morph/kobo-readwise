-- Ten highlights made without Wi-Fi, then Wi-Fi on a slow line and a page
-- turn, in the real KOReader: they go to Reader by themselves in pieces, so
-- KOReader's loop, which reads the pen, never stands still for long.
-- bench: server=basic timeout=240
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local SyncUI = require("koboreadwise.sync_ui")

local SLOW = 1 -- seconds for each answer

L.setup()
L.sync("1-first")
local ui = L.open("doc_small_tools")
local items = {}
for _, word in ipairs({ "expect", "output", "program", "boring", "Measure", "wrong", "question", "container",
    "declared", "commands" }) do
    items[#items + 1] = L.owner_highlight(ui, word)
end
B.sleep(SyncUI.UNTOUCHED + 1)
B.eq(items[1].rw_id, nil, "they wait without Wi-Fi")
B.control("POST", "/__config", { delay = SLOW })
B.control("DELETE", "/__log")

-- The longest time between two turns of KOReader's loop.
local last, longest = SyncUI.now(), 0
local function beat()
    local now = SyncUI.now()
    longest, last = math.max(longest, now - last), now
    UIManager:scheduleIn(0.1, beat)
end
beat()
L.online = true
ui:handleEvent(Event:new("GotoViewRel", 1))
B.wait(function()
    for _, item in ipairs(items) do
        if not item.rw_id then return false end
    end
    return true
end, 120, "all ten in Reader")
B.sleep(SyncUI.UNTOUCHED + 1)
UIManager:unschedule(beat)
B.control("POST", "/__config", { delay = 0 })
local _, log = L.reader()
B.fact("requests", #log)
B.fact("longest_standstill", longest)
B.eq(L.count_requests(log, "/api/v3/save/"), 10, "each sent once")
B.check(longest < SyncUI.SEND_FOR + SLOW + 1, "the loop stood still for " .. longest .. " s")
