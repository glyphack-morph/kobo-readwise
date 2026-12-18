-- Readwise > Update in the real KOReader against the real GitHub. A copy
-- of the plugin in a stand-in KOReader folder (<out>/device/plugins),
-- stamped as an older version, is replaced by the release GitHub offers,
-- through the screens the owner sees. Needs the network. The plugin under
-- test itself is never touched: the copy is what gets replaced.
-- bench: timeout=240
local B = ...
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local Updater = require("koboreadwise.updater")
local UpdateUI = require("koboreadwise.update_ui")

local device = B.out .. "/device"
local installed = device .. "/plugins/koboreadwise.koplugin"

local function sh(command)
    local status = os.execute(command)
    B.check(status == 0 or status == true, "ran: " .. command)
end

local function top()
    local entry = UIManager._window_stack[#UIManager._window_stack]
    return entry and entry.widget
end

local function stamp(tag)
    B.write_file(installed .. "/version.lua", 'return "' .. tag .. '"\n')
end

sh("rm -rf '" .. device .. "' && mkdir -p '" .. device .. "/plugins'")
sh("cp -RL '" .. B.plugin_dir .. "' '" .. installed .. "' && rm -rf '" .. installed .. "/tests'")
B.write_file(installed .. "/old-marker.txt", "only the old copy has this file")

local ctx = UpdateUI.context({ socket = require("socket"), ssl = require("ssl") })
ctx.plugin_dir = installed
ctx.cwd = nil

-- An older release is installed. While GitHub holds test versions only,
-- none is offered to it; an older test version of the same line is.
stamp("v0.0.1")
local check = Updater.check(ctx)
if not check.ok and check.kind == "no_release" then
    B.log("GitHub has test versions only: nothing is offered to a release (" .. tostring(check.error) .. ")")
    B.fact("release_offered_to_v0_0_1", "none")
    stamp("v0.0.1-test.0")
    check = Updater.check(ctx)
end
B.check(check.ok, "the check failed: " .. tostring(check.kind) .. " " .. tostring(check.error))
B.eq(check.relation, "older", "an update is there")
local tag = check.release.tag
B.fact("installed_before", check.installed)
B.fact("offered", tag)
B.fact("zip_bytes", check.release.zip.size)

-- The flow on screen: the question, then the download, then the restart question.
UpdateUI.check(ctx)
local question = top()
B.check(question and question.ok_callback, "the update question is on screen")
B.fact("question", question.text)
B.check(question.text:find(tag, 1, true), "it names the version offered")
B.screenshot("update-question")
UIManager:close(question)
question.ok_callback()

local restart
B.wait(function()
    local w = top()
    if w and type(w.text) == "string" and w ~= question
        and (w.text:find("is installed. Restart KOReader", 1, true) or w.text:find("Readwise could not", 1, true)
            or w.text:find("not updated", 1, true) or w.text:find("failed", 1, true)) then
        restart = w
        return true
    end
end, 180, "the update to finish")
B.fact("after_install", restart.text)
B.screenshot("update-done")
B.check(restart.text:find("Readwise " .. tag .. " is installed. Restart KOReader", 1, true), "the restart question: " .. restart.text)
B.close_dialogs()

-- What is in the plugins folder now.
B.eq(Updater.read_stamp(B.read_file(installed .. "/version.lua")), tag, "the new copy is stamped with the release")
B.eq(lfs.attributes(installed .. "/main.lua", "mode"), "file", "it has main.lua")
B.eq(lfs.attributes(installed .. "/update_ui.lua", "mode"), "file", "and the updater")
B.eq(lfs.attributes(installed .. "/old-marker.txt", "mode"), nil, "the old copy is gone")
B.eq(lfs.attributes(installed .. "/tests", "mode"), nil, "a release has no tests")
B.eq(lfs.attributes(device .. "/koboreadwise-update", "mode"), nil, "the work folder was cleaned up")
local names = {}
for name in lfs.dir(device .. "/plugins") do
    if name ~= "." and name ~= ".." then
        names[#names + 1] = name
    end
end
B.eq(table.concat(names, " "), "koboreadwise.koplugin", "nothing else is left in the plugins folder")

-- Asking again: nothing newer.
local again = Updater.check(ctx)
B.check(again.ok, "the second check")
B.eq(again.relation, "same", "the installed version is the one offered")
