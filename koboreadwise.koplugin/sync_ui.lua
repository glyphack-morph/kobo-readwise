--[[
Sync on the screen: Wi-Fi, then the sync engine (sync.lua) with a message
that follows it and can stop it, then a report. Also what happens when a
book of the library is opened: a position taken from Reader is jumped to
and highlights that waited for the book are placed. And what the owner
changes in a document while Wi-Fi is on is sent soon after
(SyncUI.send_soon). SyncUI.engine is the one way into the engine, also for
the sync before sleep (sleep.lua).

The engine blocks the screen while it talks to Readwise. It runs inside
KOReader's Trapper, which shows each progress line and, when the message
was tapped, asks whether to stop. The engine asks between requests, so a
stop takes effect after the request under way.

`plugin` as in menu.lua. plugin.shared also holds `library`, the path of
the library file (store.lua), and, in tests, `https` and `zip`.

The access token is a secret: no text made here holds it.
]]

local Device = require("device")
local PluginShare = require("pluginshare")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local ffiUtil = require("ffi/util")
local logger = require("logger")
local time = require("ui/time")
local T = ffiUtil.template
local _ = require("gettext")

local Api = require("koboreadwise.api")
local Dialogs = require("koboreadwise.dialogs")

local SyncUI = {}

-- Seconds one request to Readwise may take, and one picture.
SyncUI.DEADLINE = 60
SyncUI.PICTURE_DEADLINE = 30
-- Seconds between two looks at Cancel while Readwise asks for a pause (a
-- tap is only seen between two naps).
SyncUI.WAIT_STEP = 2

-- Sending what the owner just changed, in seconds: after a choice in the
-- menu, without a touch after a change in the book, until the next look
-- while something else is on the screen, for one request and for one piece
-- of what is sent unasked (the screen stands still meanwhile), and without
-- a try of its own after one that failed.
SyncUI.AT_ONCE = 0.5
SyncUI.UNTOUCHED = 4
SyncUI.LOOK_AGAIN = 2
SyncUI.SEND_DEADLINE = 10
SyncUI.SEND_FOR = 3
SyncUI.LEAVE_ALONE = 600

-- Seconds since the device started, also while its clock is set. Not
-- UIManager's time, which stands still while a request blocks its loop.
function SyncUI.now()
    return time.to_number(time.boottime_or_monotonic())
end

-- The Reader API for this plugin's settings, or nil and why. hooks: wait,
-- the function the API calls to sit out a "too many requests" answer, and
-- deadline, the seconds one request may take (both optional).
function SyncUI.api(plugin, hooks)
    hooks = hooks or {}
    local shared = plugin.shared
    local settings = shared.settings
    return Api.new{
        net = shared.net,
        https = shared.https,
        token = function() return settings:get("token") end,
        base = settings:get("api_base"),
        cafile = settings:get("cafile"),
        deadline = hooks.deadline or SyncUI.DEADLINE,
        wait = hooks.wait,
    }
end

-- What to say after a call to Readwise failed (a failure of api.lua).
function SyncUI.failure_text(r)
    if r.kind == "token" then
        return _("Readwise did not accept the access token. Copy it again from readwise.io/access_token.")
    elseif r.kind == "status" then
        return T(_("Readwise has trouble of its own right now (%1). Try again later."), r.error or r.kind)
    elseif r.kind == "rate_limited" then
        return _("Readwise asked to wait several times in a row. Try again in a few minutes.")
    elseif r.kind == "bad_reply" then
        return T(_("Readwise sent an answer the plugin does not understand: %1"), r.error or r.kind)
    elseif r.kind == "save" then
        return T(_("The plugin could not write its own file: %1"), r.error or r.kind)
    end
    return T(_("Readwise could not be reached: %1"), r.error or r.kind)
end

-- The library (store.lua), or nil and why it cannot be read.
function SyncUI.store(plugin)
    return require("koboreadwise.store").open{ path = plugin.shared.library }
end

--[[
The library's record of the book open in this plugin's reader, and the
store; nil when no book is open or it is not one of the library's. The
path is compared as it is, then, for a file of the same name, the way
Kodoc.is_open does (a path through a link names the same file).
]]
function SyncUI.open_record(plugin)
    local doc = plugin.ui and plugin.ui.document
    if not (doc and doc.file) then
        return nil
    end
    local store = SyncUI.store(plugin)
    if not store then
        return nil
    end
    local record = store:by_file(doc.file)
    if not record then
        local name = doc.file:match("[^/]*$")
        local Kodoc = require("koboreadwise.kodoc")
        for __, other in store:each() do
            if other.file and other.file:match("[^/]*$") == name and Kodoc.is_open(plugin.ui, other.file) then
                record = other
                break
            end
        end
    end
    if record then
        return record, store
    end
    return nil
end

--[[
What the sync engine works with (sync.lua's ctx), or nil and what to tell
the owner. hooks: progress, cancelled, wait, deadline, and only, the one
document to sync (all optional).
]]
function SyncUI.context(plugin, hooks)
    hooks = hooks or {}
    local shared = plugin.shared
    local settings = shared.settings
    local store, why = SyncUI.store(plugin)
    if not store then
        return nil, T(_("The plugin's library file could not be read, so nothing was changed: %1"), tostring(why))
    end
    local api, api_why = SyncUI.api(plugin, hooks)
    if not api then
        return nil, tostring(api_why)
    end
    local Epub = require("koboreadwise.epub")
    local Https = shared.https or require("koboreadwise.https")
    return {
        api = api,
        store = store,
        settings = settings,
        kodoc = require("koboreadwise.kodoc"),
        epub = Epub,
        zip = shared.zip or Epub.koreader_zip(),
        -- A picture, from whatever host the article names. The client
        -- takes https only and checks the certificate.
        fetch = function(url, max_bytes)
            local r = Https.get{
                net = shared.net,
                url = url,
                max_bytes = max_bytes or Epub.LIMITS.max_image_bytes,
                deadline = math.min(SyncUI.PICTURE_DEADLINE, hooks.deadline or SyncUI.PICTURE_DEADLINE),
                allow = function() return true end,
                cafile = settings:get("cafile"),
            }
            if r.ok then
                return r.body
            end
            return nil, r.error or r.kind
        end,
        fs = {
            mode = shared.fs.mode,
            remove = shared.fs.remove,
            rename = shared.fs.rename,
            make_dir = shared.make_dir,
        },
        ui = plugin.ui,
        progress = hooks.progress,
        cancelled = hooks.cancelled,
        log = function(text) logger.warn("koboreadwise: sync:", text) end,
        only = hooks.only,
    }
end

-- True while the engine runs: it lets KOReader's loop turn between
-- requests, and two runs must never work on one library. Whoever starts one
-- asks first.
local running = false

function SyncUI.is_running()
    return running
end

-- Runs the engine with `hooks` (SyncUI.context) and returns its report, or
-- nil and what to tell the owner. A fault in the plugin is logged.
function SyncUI.engine(plugin, hooks)
    assert(not running, "a sync is already running")
    local ctx, why = SyncUI.context(plugin, hooks)
    if not ctx then
        return nil, why
    end
    -- The device must not go to sleep in the middle.
    local paused = PluginShare.pause_auto_suspend
    PluginShare.pause_auto_suspend = true
    running = true
    local ok, report = xpcall(function() return require("koboreadwise.sync").run(ctx) end, debug.traceback)
    running = false
    PluginShare.pause_auto_suspend = paused
    -- Files came and went, unless it was one document: the file browser
    -- shows them.
    local chooser = plugin.ui and plugin.ui.file_chooser
    if not ctx.only and chooser and chooser.refreshPath then
        chooser:refreshPath()
    end
    if not ok then
        logger.err("koboreadwise: the sync failed:", report)
        return nil, T(_("The sync stopped on a fault in the plugin. What was done so far is saved.\n\n%1"),
            tostring(report):match("^[^\n]*"))
    end
    return report
end

--[[
Keeps how the last whole sync went, as the setting last_sync:
  tried, done   seconds (os.time) of the last one, and of the last one that
                finished
  before_sleep  true when the last one ran because the device went to sleep
  text          its report, or why there is none
]]
function SyncUI.remember(plugin, before_sleep, text, finished)
    local settings = plugin.shared.settings
    local last = settings:get("last_sync")
    last.tried, last.before_sleep, last.text = os.time(), before_sleep or nil, text
    if finished then
        last.done = last.tried
    end
    settings:set("last_sync", last)
end

-- That record as one line for the menu.
function SyncUI.last_line(settings)
    local last = settings:get("last_sync")
    if type(last.tried) ~= "number" then
        return _("Last sync: never")
    end
    return T(_("Last sync: %1"), os.date("%d %b %H:%M", last.tried))
        .. (last.before_sleep and _(", before sleep") or "")
        .. (last.done ~= last.tried and _(", not finished") or "")
end

-- The lines of the report that count what this sync did, in the order
-- shown.
local function counts(report)
    local sent, taken = report.sent or {}, report.taken or {}
    return {
        { sent.links, _("Links saved to Reader") },
        { taken.documents, _("Documents downloaded") },
        { report.removed, _("Documents that left the device") },
        { sent.highlights, _("Highlights sent to Reader") },
        { sent.notes, _("Notes sent to Reader") },
        { sent.deleted, _("Highlights deleted in Reader") },
        { sent.positions, _("Reading positions sent") },
        { sent.edits, _("Documents whose tags or note were sent") },
        { sent.moved, _("Documents archived or moved to Later") },
        { taken.highlights, _("Highlights taken from Reader") },
        { taken.notes, _("Notes taken from Reader") },
        { taken.positions, _("Reading positions taken from Reader") },
        { report.placed, _("Highlights placed in their books") },
    }
end

-- The lines that say how things stand, whatever this sync did.
local function standing(report)
    return {
        { report.links, _("Links that wait for the next Sync") },
        { report.pending, _("Highlights that wait for their book to be opened") },
        { report.unplaced, _("Highlights not found in the text") },
    }
end

-- The report of a sync as text, and whether it has a list of problems
-- (then it is long).
function SyncUI.report_text(report)
    local lines = {}
    local stopped = report.stopped
    if report.ok then
        lines[1] = _("Sync finished.")
    elseif stopped and stopped.kind == "cancelled" then
        lines[1] = _("Sync stopped. What was done so far is saved; Sync again does the rest.")
    else
        lines[1] = T(_("Sync stopped. %1\n\nWhat was done so far is saved; Sync again does the rest."),
            SyncUI.failure_text(stopped or {}))
    end
    -- One block of "label: number" lines, after an empty line.
    local function block(list)
        local any = false
        for __, c in ipairs(list) do
            if (c[1] or 0) > 0 then
                if not any then
                    lines[#lines + 1] = ""
                end
                any = true
                lines[#lines + 1] = c[2] .. ": " .. c[1]
            end
        end
        return any
    end
    local problems = report.problems or {}
    if not block(counts(report)) and report.ok and #problems == 0 then
        lines[#lines + 1] = _("Nothing had changed on either side.")
    end
    block(standing(report))
    if #problems > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = T(_("To look at (%1):"), #problems)
        for __, p in ipairs(problems) do
            lines[#lines + 1] = "• " .. (p.title and (p.title .. ": ") or "") .. tostring(p.text)
        end
    end
    return table.concat(lines, "\n"), #problems > 0
end

function SyncUI.show_report(report)
    local text, long = SyncUI.report_text(report)
    if long then
        Dialogs.show_text(_("Readwise sync"), text)
    else
        Dialogs.tell(text)
    end
end

-- The sync itself, inside Trapper (see the top).
function SyncUI.sync(plugin)
    local stopped = false
    -- fast: only the text of the message on screen changes.
    local function progress(text, fast)
        if not stopped and not Trapper:info(text, fast) then
            stopped = true
        end
    end
    -- Sits out a pause Readwise asks for, looking at Cancel every few
    -- seconds. False when the owner stopped the sync meanwhile.
    local function wait(seconds)
        local left = math.ceil(seconds)
        local total = left
        while left > 0 do
            progress(T(_("Readwise asks for a pause. Going on in %1 s…"), left), left < total)
            if stopped then
                return false
            end
            local nap = math.min(SyncUI.WAIT_STEP, left)
            ffiUtil.sleep(nap)
            left = left - nap
        end
        return true
    end
    Trapper:setPausedText(_("Stop the sync?"), _("Stop"), _("Continue"))
    progress(_("Syncing with Readwise…"))
    local report, why = SyncUI.engine(plugin, {
        progress = progress,
        cancelled = function() return stopped end,
        wait = wait,
    })
    Trapper:reset()
    SyncUI.remember(plugin, false, report and SyncUI.report_text(report) or why, report and report.ok)
    if report then
        SyncUI.show_report(report)
    else
        Dialogs.tell(why)
    end
end

-- Readwise > Sync: needs a token and Wi-Fi, then runs, unless a sync is
-- running already.
function SyncUI.run(plugin)
    local shared = plugin.shared
    if not shared.settings:has_token() then
        Dialogs.tell(_("There is no access token yet. Readwise > Settings > Access token says how to set it."))
        return
    end
    shared.wifi(_("Waiting for Wi-Fi to sync with Readwise…"), function()
        if running then
            Dialogs.tell(_("A sync is already running."))
            return
        end
        Trapper:wrap(function() SyncUI.sync(plugin) end)
    end, {
        no_wifi = _("Wi-Fi did not connect, so nothing was synced. Check Wi-Fi and try again."),
        busy = _("Wi-Fi is still connecting from an earlier request. Try again in a moment."),
    })
end

-- What the engine's parts without a network need.
local function offline_context(plugin, store)
    return { store = store, kodoc = require("koboreadwise.kodoc"), fs = plugin.shared.fs, ui = plugin.ui }
end

-- A book was opened (plugin.ui is the reader): when it is one of the
-- library's, jump to a position taken from Reader and place the
-- highlights that waited for it. No network.
function SyncUI.opened(plugin)
    local record, store = SyncUI.open_record(plugin)
    if not record then
        return
    end
    -- Only what these two need: opening a book must not depend on the
    -- network settings or the zip writer.
    local ctx = offline_context(plugin, store)
    local Sync = require("koboreadwise.sync")
    if Sync.apply_position(ctx, record.id) then
        Dialogs.notice(_("Moved to your place in Reader."))
    end
    Sync.place_pending(ctx, record.id)
end

--[[
Sending what the owner changed while Wi-Fi is on. The change is kept in
the library or the book first, as always, so nothing depends on this: what
is not sent here waits for the next Sync. Wi-Fi is never turned on for it.

The screen stands still during a request. So it waits until the reader or
the file browser is on top, not a menu, a dialog or another plugin's page,
and what was not asked for in the menu also waits until nobody touched the
screen for a few seconds: a pen that writes meanwhile must not lose a
stroke. For the same reason that goes in pieces: after SEND_FOR seconds no
further request starts, and the rest waits until the screen is untouched
again. At least one change goes in every piece, however long the requests
before it took, so it comes to an end.
]]

-- The documents to send, by id, true when the owner chose something in the
-- menu and is told how it went; the scheduled look at them; whether the
-- screen was touched since the last look; until when nothing is sent
-- unasked.
local queue, look, touched, leave_alone_until = {}, nil, false, 0

-- Notes every touch, before any plugin takes it for itself.
local watching = false
local function watch_touches()
    if not watching and Device.input and Device.input.registerEventAdjustHook then
        watching = true
        Device.input:registerEventAdjustHook(function() touched = true end)
    end
end

-- Sends one document. What was not asked for stops at stop_at; the rest
-- goes back into the queue.
local function send(plugin, id, asked, stop_at)
    local store = SyncUI.store(plugin)
    local function waiting()
        return require("koboreadwise.sync").waiting(offline_context(plugin, store), id)
    end
    local before = store and waiting()
    if not before then
        return
    end
    local close = asked and Dialogs.busy(_("Sending to Readwise…"))
    local report = SyncUI.engine(plugin, {
        only = id,
        deadline = SyncUI.SEND_DEADLINE,
        cancelled = not asked and function(written) return written and SyncUI.now() >= stop_at end or nil,
    })
    if close then
        close()
    end
    local after = waiting()
    local sent = report and report.ok and not after
    if not sent then
        local cut = report and report.stopped and report.stopped.kind == "cancelled"
        if cut and (after or 0) < before then
            queue[id] = false
        else
            leave_alone_until = SyncUI.now() + SyncUI.LEAVE_ALONE
        end
    end
    if asked then
        Dialogs.notice(sent and _("Sent to Readwise.") or _("Not sent. It waits for the next Sync."))
    end
end

local schedule

local function send_queue(plugin)
    if not plugin.shared.settings:has_token() or not plugin.shared.online() then
        queue = {}
        return
    end
    local asked = false
    for __, told in pairs(queue) do
        asked = asked or told
    end
    if running or UIManager:getTopmostVisibleWidget() ~= plugin.ui then
        schedule(plugin, SyncUI.LOOK_AGAIN)
        return
    elseif touched and not asked then
        schedule(plugin, SyncUI.UNTOUCHED)
        return
    end
    local ids = queue
    queue = {}
    local open = SyncUI.open_record(plugin)
    if open and not ids[open.id] then
        ids[open.id] = false
    end
    local stop_at = SyncUI.now() + SyncUI.SEND_FOR
    for id, told in pairs(ids) do
        if not told and SyncUI.now() >= stop_at then
            queue[id] = false
        elseif told or SyncUI.now() >= leave_alone_until then
            send(plugin, id, told, stop_at)
        end
    end
    if next(queue) ~= nil then
        schedule(plugin, SyncUI.UNTOUCHED)
    end
end

function schedule(plugin, seconds)
    if look then
        UIManager:unschedule(look)
    end
    touched = false
    look = function()
        look = nil
        -- The screens may have changed since: the newest instance has them.
        local current = plugin.shared.current()
        if current then
            current:guarded(false, function() send_queue(current) end)
        end
    end
    UIManager:scheduleIn(seconds, look)
end

-- The owner chose something for a document in the menu.
function SyncUI.send_now(plugin, id)
    queue[id] = true
    schedule(plugin, SyncUI.AT_ONCE)
end

-- The owner changed a highlight of the open book, or turned a page. The
-- second is there because KOReader tells nobody when a note is changed.
function SyncUI.send_soon(plugin, changed)
    local record = changed and SyncUI.open_record(plugin)
    if record then
        queue[record.id] = queue[record.id] or false
    end
    if record or not (changed or look) then
        watch_touches()
        schedule(plugin, SyncUI.UNTOUCHED)
    end
end

return SyncUI
