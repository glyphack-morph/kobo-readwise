--[[
Readwise > Update: the dialogs around updater.lua. Runs only when the
owner taps it; nothing checks at plugin start or in the background.

The steps: make sure Wi-Fi is on (a waiting window with Cancel while
KOReader connects), show "Checking GitHub..." and ask GitHub for its
releases, then a question with the installed version and the one offered
(updater.lua's offered(): the newest release, or on a device with a test
version the newest of its line too): Update when that one is newer;
Install again when it is the same (to repair a damaged installation); and
when the installed one is newer or has no version (a development build)
it says so, and installs only when that button is tapped. Other versions
lists every version from the check, test versions too; a tap installs
that one. Then "Downloading..." with the size and how far it got, then
"Checking and installing...", and at the end KOReader's own question to
restart (Restart now or Restart later). Before the plugin folder is
replaced, every module not loaded yet is compiled (Loader.freeze), so
after Restart later the old version runs whole until the restart. Any
failure ends in one message that says what went wrong and whether the
installed plugin changed (it never does, except in the one case the
message spells out).

Every dialog is modal. The network steps block the screen, every one
with a timeout.

The same flow as kobo-draw's Draw > Update (github.com/glyphack-morph/kobo-draw),
with plain KOReader widgets.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

local Updater = require("koboreadwise.updater")

local UpdateUI = {}

-- Seconds between two updates of the download message at least, and the
-- step in percent.
UpdateUI.PROGRESS_SECONDS = 1
UpdateUI.PROGRESS_STEP = 10

-- Shows a message until tapped.
local function tell(text)
    UIManager:show(InfoMessage:new{ text = text })
end

-- Shows a message and paints it at once, since the screen waits right
-- after. Returns it, for closing.
local function show_now(text)
    local info = InfoMessage:new{ text = text }
    UIManager:show(info)
    UIManager:forceRePaint()
    return info
end

--[[
Runs fn once Wi-Fi is connected. When it is off, a dialog that says
`text` with Cancel stays while KOReader turns Wi-Fi on, and fn runs only
if that dialog is still there when Wi-Fi is up; after Cancel nothing
happens. The dialog has no tap-outside close; only Cancel cancels.
KOReader can also end its attempt without calling back: it gives up
after about 45 s with its own error, or its list of networks is closed.
Its NetworkMgr.pending_connection turns false then, so a check each
second while the dialog waits closes it too: fn runs if Wi-Fi is up
after all. (A KOReader without that flag leaves the dialog to Cancel.)
`failed` holds the texts for Wi-Fi that does not come on (no_wifi) and
for KOReader still busy connecting (busy).
]]
function UpdateUI.when_connected(text, fn, failed)
    if NetworkMgr:isConnected() then
        fn()
        return
    end
    local waiting
    local state = "waiting"
    waiting = ButtonDialog:new{
        title = text,
        title_align = "center",
        modal = true,
        dismissable = false,
        buttons = { { {
            text = _("Cancel"),
            callback = function()
                state = "cancelled"
                UIManager:close(waiting)
            end,
        } } },
    }
    UIManager:show(waiting)
    local function connected()
        if state ~= "waiting" or not UIManager:isWidgetShown(waiting) then
            return
        end
        state = "done"
        UIManager:close(waiting)
        fn()
    end
    -- Closes the dialog for Wi-Fi that did not come on. KOReader usually
    -- said why already in a message over it (one other than its own
    -- "Connecting" message `info`); a second message would only stack on
    -- top of it.
    local function not_connected(info)
        state = "done"
        local top = UIManager:getTopmostVisibleWidget()
        UIManager:close(waiting)
        if top == waiting or (info and top == info) then
            tell(failed.no_wifi)
        end
    end
    local status = NetworkMgr:turnOnWifiAndWaitForConnection(connected)
    if state ~= "waiting" then
        -- Wi-Fi was up after all and fn already ran.
        return
    end
    if status == false then
        not_connected()
    elseif status == nil then
        -- Another connection attempt is still going on; KOReader drops
        -- this one.
        state = "done"
        UIManager:close(waiting)
        tell(failed.busy)
    else
        local function check()
            if state ~= "waiting" or not UIManager:isWidgetShown(waiting) then
                return
            end
            if NetworkMgr.pending_connection ~= false then
                UIManager:scheduleIn(1, check)
            elseif NetworkMgr:isConnected() then
                connected()
            else
                not_connected(status)
            end
        end
        UIManager:scheduleIn(1, check)
    end
end

-- A size as KB or MB.
function UpdateUI.size_text(bytes)
    bytes = tonumber(bytes)
    if not bytes then
        return _("size unknown")
    end
    if bytes < 1024 * 1024 then
        return T(_("%1 KB"), math.max(1, math.ceil(bytes / 1024)))
    end
    return T(_("%1 MB"), string.format("%.1f", bytes / (1024 * 1024)))
end

-- What the update works with on the device: KOReader's file system,
-- unzip and SHA-256, the plugin folder, and LuaSocket and LuaSec from
-- `net`.
function UpdateUI.context(net)
    local lfs = require("libs/libkoreader-lfs")
    return {
        net = net,
        fs = Updater.real_fs(),
        sha256 = function() return require("ffi/sha2").sha256() end,
        list = Updater.list_zip,
        extract = Updater.extract_zip,
        plugin_dir = require("koboreadwise.plugin_dir"),
        cwd = lfs.currentdir(),
    }
end

-- A message that stays while the screen waits and can change its text:
-- show(text) replaces it and paints it at once, close() takes it away.
local function status()
    local s = {}
    function s.close()
        if s.info then
            UIManager:close(s.info)
            s.info = nil
        end
    end
    function s.show(text)
        s.close()
        s.info = show_now(text)
    end
    return s
end

-- Runs work() while `msg` shows; an error in it comes back as a failure
-- of kind bug, so the screen always comes back with a message.
local function blocking(msg, work)
    local ok, result = xpcall(work, debug.traceback)
    msg.close()
    collectgarbage()
    if not ok then
        logger.err("koboreadwise: the update failed:", result)
        return { ok = false, kind = "bug", error = tostring(result):match("^[^\n]*") }
    end
    return result
end

local NOTHING_CHANGED = _("Nothing was changed.")
local UNCHANGED = _("The installed Readwise plugin is unchanged.")

-- Texts of the failures, by kind: a text with %1 for r.error, or a
-- function of the failure that returns the text. Check failures start
-- with "Readwise could not check for an update", install failures with
-- "Readwise was not updated".
local REASONS = {
    no_tls = _("this KOReader has no TLS support (LuaSec), so the plugin cannot reach GitHub safely. Update KOReader."),
    no_ca = _("this KOReader has no list of trusted certificates (data/ca-bundle.crt in KOReader's folder), so GitHub's certificate cannot be checked and the plugin did not connect."),
    resolve = _("GitHub's address was not found (%1). Check that the Wi-Fi reaches the internet."),
    connect = _("no connection to GitHub (%1)."),
    timeout = _("GitHub did not answer in time (%1)."),
    lost = _("the connection to GitHub broke (%1)."),
    tls = _("the secure connection to GitHub failed (%1)."),
    cert = _("the server's certificate could not be verified (%1), so the plugin stopped before sending anything. A Wi-Fi that intercepts secure connections, or a wrong date on the device, can cause this."),
    hostname = _("the server's certificate is not for the name the plugin asked for (%1), so it stopped before sending anything."),
    refused = _("the download was sent elsewhere than GitHub (%1), so the plugin stopped."),
    redirects = _("GitHub sent the download on too often (%1), so the plugin stopped."),
    bad_reply = _("GitHub's answer could not be read (%1)."),
    status = function(r)
        return T(_("GitHub answered with an error (HTTP %1). Try again later."), r.status)
    end,
    too_large = function(r)
        return T(_("the download is larger than %1, so the plugin stopped."), UpdateUI.size_text(r.limit or Updater.MAX_ZIP_BYTES))
    end,
    rate_limited = function(r)
        local minutes = r.wait and math.max(1, math.ceil(r.wait / 60))
        if minutes then
            return T(_("GitHub answers at most 60 update checks an hour from one network without a GitHub account, and they are used up. Try again in about %1 minutes."), minutes)
        end
        return _("GitHub answers at most 60 update checks an hour from one network without a GitHub account, and they are used up. Try again within the hour.")
    end,
    no_release = _("there is no release on GitHub yet."),
    bad_json = _("GitHub's answer about the releases could not be read (%1)."),
    no_zip = function(r)
        return T(_("no release on GitHub can be installed: the newest, %1, has no %2."), r.tag, Updater.ZIP)
    end,
    no_checksum = function(r)
        return T(_("no release on GitHub can be installed: the newest, %1, has no checksum file (%2), so its download could not be checked."), r.tag, Updater.SUM)
    end,
    bad_url = function(r)
        return T(_("no release on GitHub can be installed: a file of the newest, %1, is not on GitHub (%2)."), r.tag, r.error)
    end,
    not_plugins = _("the plugin cannot update itself here: %1."),
    plugin_missing = function(r)
        return T(_("the plugin's folder %1 is missing. An earlier update left the installed version in %2: copy it back to %1 over USB."), r.path, r.old)
    end,
    cleanup = function(r)
        return T(_("the files of an earlier update in %1 could not be deleted (%2)."), r.path, r.error)
    end,
    work = function(r)
        return T(_("the work folder %1 could not be made (%2). Is the storage full?"), r.path, r.error)
    end,
    bad_checksum = T(_("the checksum file of the release (%1) holds no checksum."), Updater.SUM),
    write = _("the download could not be saved (%1). Is the storage full?"),
    checksum = _("the download does not match its checksum: it is damaged or incomplete. Try again."),
    unpack = _("the download could not be unpacked (%1)."),
    content = _("the download is not the Readwise plugin as expected (%1)."),
    version = function(r)
        return T(_("the download says it is %1, not the release's %2."), r.found, r.tag)
    end,
    swap_aside = _("the installed plugin could not be moved aside (%1)."),
    swap_in = _("the new plugin could not be put in place (%1), so the installed one was put back."),
    swap_lost = function(r)
        return T(_("the new plugin could not be put in place (%1) and the installed one could not be put back (%2). The plugin's folder %3 is missing now; the installed version is in %4. Copy that folder back to %3 over USB before KOReader restarts, or the plugin is gone after the restart."),
            r.error, r.back_error, r.path, r.old)
    end,
    bug = _("an error in the plugin: %1"),
}

-- Kinds after which the installed plugin is not as it was, or never was.
local NO_FOOTER = { swap_lost = true, plugin_missing = true }

-- The message for a failure of check() (stage check) or of install() of
-- the release with `tag`.
function UpdateUI.failure_text(r, tag)
    r.tag = r.tag or tag
    local reason = REASONS[r.kind]
    local text
    if type(reason) == "string" then
        text = T(reason, r.error)
    elseif reason then
        text = reason(r)
    else
        text = T(_("an unknown failure (%1)."), tostring(r.kind))
    end
    if r.stage == "check" or r.kind == "not_plugins" then
        return T(_("Readwise could not check for an update: %1"), text) .. "\n\n" .. NOTHING_CHANGED
    end
    local head = tag and T(_("Readwise was not updated to %1: %2"), tag, text) or T(_("Readwise was not updated: %1"), text)
    if NO_FOOTER[r.kind] then
        return head
    end
    return head .. "\n\n" .. UNCHANGED
end

-- The question after a check, with both version numbers: the text and
-- the label of the button that installs.
local function offer(check)
    local release = check.release
    local tag = release.tag
    local size = UpdateUI.size_text(release.zip.size)
    local test = Updater.is_test(tag)
    if check.relation == "older" then
        return (test and _("A new test version of the Readwise plugin is out.") or _("A new version of the Readwise plugin is out.")) .. "\n\n"
            .. T(_("Installed: %1\nLatest: %2 (%3)\n\nUpdate downloads it from GitHub, checks it and replaces the plugin. KOReader then needs a restart."),
            check.installed, tag, size), _("Update")
    elseif check.relation == "same" then
        return (test and _("You have the latest test version of the Readwise plugin.") or _("You have the latest version of the Readwise plugin.")) .. "\n\n"
            .. T(_("Installed: %1\nLatest: %2\n\nInstall again only to repair a damaged installation."),
            check.installed, tag), _("Install again")
    elseif check.relation == "newer" then
        return T(_("The installed Readwise plugin is newer than the latest release.\n\nInstalled: %1\nLatest: %2\n\nInstall %2 only to go back to it."),
            check.installed, tag), T(_("Install %1"), tag)
    elseif check.installed == nil then
        return T(_("This Readwise plugin is a development build without a version number, so it cannot be compared with the latest release.\n\nInstalled: development build\nLatest: %1 (%2)\n\nInstall %1 only to replace this build with it."),
            tag, size), T(_("Install %1"), tag)
    end
    return T(_("These versions cannot be compared.\n\nInstalled: %1\nLatest: %2 (%3)\n\nInstall %2 only to replace the installed one with it."),
        check.installed, tag, size), T(_("Install %1"), tag)
end

-- The same, with a line that says why when a test version is offered.
function UpdateUI.offer_text(check)
    local text, button = offer(check)
    if Updater.is_test(check.release.tag) then
        text = text .. "\n\n" .. _("Test versions are offered because a test version is installed.")
    end
    return text, button
end

-- A line of the list of versions: the tag, test version when it is one,
-- the size, and installed on the installed one.
function UpdateUI.version_text(release, installed)
    local text = release.tag
    if Updater.is_test(release.tag) then
        text = T(_("%1, test version"), text)
    end
    text = T(_("%1, %2"), text, UpdateUI.size_text(release.zip.size))
    if release.tag == installed then
        text = T(_("%1 (installed)"), text)
    end
    return text
end

-- Other versions: every version from the check, in GitHub's order (newest
-- first); a tap installs that one.
function UpdateUI.choose(ctx, check)
    local dialog
    local buttons = {}
    for __, release in ipairs(check.releases) do
        buttons[#buttons + 1] = { {
            text = UpdateUI.version_text(release, check.installed),
            callback = function()
                UIManager:close(dialog)
                UIManager:nextTick(function() UpdateUI.install(ctx, release) end)
            end,
        } }
    end
    buttons[#buttons + 1] = { { text = _("Close"), callback = function() UIManager:close(dialog) end } }
    dialog = ButtonDialog:new{
        title = T(_("Install a version of the Readwise plugin\nInstalled: %1"), check.installed or _("development build")),
        title_align = "center",
        modal = true,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- The question to restart, after an update went in.
function UpdateUI.restart_text(tag)
    return T(_("Readwise %1 is installed. Restart KOReader to use it.\n\nUntil the restart the old version keeps running, so restart before you sync again."), tag)
end

-- Downloads and installs the release, then asks to restart with
-- KOReader's own question (Restart now, Restart later).
function UpdateUI.install(ctx, release)
    local msg = status()
    local tag = release.tag
    local total = release.zip.size
    local downloading = T(_("Downloading Readwise %1 (%2) from GitHub…"), tag, UpdateUI.size_text(total))
    local shown_at, shown_percent = -math.huge, 0
    local clock = ctx.net and ctx.net.socket and ctx.net.socket.gettime or os.time
    local function report(stage, bytes, size)
        if stage == "unpack" then
            msg.show(T(_("Checking and installing Readwise %1…"), tag))
            return
        elseif not bytes then
            msg.show(downloading)
            return
        end
        size = size or total
        if not (size and size > 0) then
            return
        end
        local percent = math.floor(math.min(bytes, size) * 100 / size)
        local now = clock()
        if percent - shown_percent >= UpdateUI.PROGRESS_STEP and now - shown_at >= UpdateUI.PROGRESS_SECONDS then
            shown_at, shown_percent = now, percent
            msg.show(downloading .. "\n" .. string.format("%d%%", percent))
        end
    end
    msg.show(T(_("Getting the checksum of Readwise %1 from GitHub…"), tag))
    -- Until KOReader restarts, this version must run whole: the modules
    -- first used after the update (loader.lua) would otherwise come from
    -- the new folder.
    require("koboreadwise.loader").freeze()
    local result = blocking(msg, function() return Updater.install(ctx, release, report) end)
    if not result.ok then
        logger.warn("koboreadwise: update to", tag, "failed:", result.kind, result.stage, result.error)
        tell(UpdateUI.failure_text(result, tag))
        return
    end
    logger.info("koboreadwise: updated to", tag)
    if result.leftover then
        logger.warn("koboreadwise: the update's work folder stays until the next update:", result.leftover, result.cleanup_error)
    end
    UIManager:askForRestart(UpdateUI.restart_text(tag))
end

-- Checks GitHub's releases and asks what to do.
function UpdateUI.check(ctx)
    local msg = status()
    msg.show(_("Checking GitHub for the latest version of the Readwise plugin…"))
    local result = blocking(msg, function() return Updater.check(ctx) end)
    if not result.ok then
        result.stage = result.stage or "check"
        logger.warn("koboreadwise: update check failed:", result.kind, result.error)
        tell(UpdateUI.failure_text(result))
        return
    end
    local text, ok_text = UpdateUI.offer_text(result)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = ok_text,
        cancel_text = result.relation == "same" and _("Close") or _("Cancel"),
        ok_callback = function()
            -- After the question has closed.
            UIManager:nextTick(function() UpdateUI.install(ctx, result.release) end)
        end,
        other_buttons = { { {
            text = _("Other versions"),
            callback = function()
                UIManager:nextTick(function() UpdateUI.choose(ctx, result) end)
            end,
        } } },
    })
end

-- The whole flow: Wi-Fi, then the check. net is { socket, ssl }.
function UpdateUI.start(net)
    local ctx = UpdateUI.context(net)
    UpdateUI.when_connected(_("Waiting for Wi-Fi to check for an update…"), function()
        UpdateUI.check(ctx)
    end, {
        no_wifi = _("Wi-Fi did not connect, so the plugin could not check for an update. Check Wi-Fi and try again."),
        busy = _("Wi-Fi is still connecting from an earlier request. Try again in a moment."),
    })
end

-- The Update entry of the Readwise menu. plugin.net ({ socket, ssl }) is
-- read when it is tapped.
function UpdateUI.menu_item(plugin)
    return {
        text = _("Update"),
        callback = function()
            UpdateUI.start(plugin.net)
        end,
    }
end

return UpdateUI
