--[[
Not a scenario: the helpers the sync scenarios share.
  local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)

L.setup()            builds the Readwise menu once (the plugin makes its
                     shared state then), points the plugin at the stand-in
                     and returns the file browser's plugin instance. The
                     plugin is told Wi-Fi is off (this build says it is
                     always on), so changes wait for a sync; with
                     L.online = true they are sent at once
L.sync(name)         taps Readwise > Sync in the real menu of what is on
                     screen, waits for the report, screenshots it, closes
                     it; returns the report and the text shown
L.start_sync()       only the tap; L.wait_report(name) is the rest
L.expect_report()    before a sync started some other way, then
                     L.wait_report(name)
L.store()            the library
L.record(id)         the library's record of a document
L.reader()           the stand-in's documents and highlights by id, and
                     its request log
L.open(id)           opens a document of the library and waits for what
                     the plugin does on open (position, waiting highlights)
L.by_rw_id(ui)       the open book's highlights by Reader id, and how many
L.hit(ui, text, n)   the nth place the book has `text`
L.owner_highlight(ui, from, to, nth)  a highlight as the owner makes one
L.fill_dialog(text)  types into the input dialog on top and taps Save
L.menu_item(items, text), L.texts(items), L.find_entry(menu)
L.top(), L.top_text(), L.exists(path), L.problems(report), L.tag_names(doc),
L.count_requests(log, part)
]]
return function(B)
    local L = {}
    local UIManager = require("ui/uimanager")
    local Event = require("ui/event")
    local lfs = require("libs/libkoreader-lfs")
    local util = require("util")
    local SyncUI = require("koboreadwise.sync_ui")
    local Kodoc = require("koboreadwise.kodoc")

    function L.exists(path)
        return lfs.attributes(path, "mode") ~= nil
    end

    function L.texts(items)
        local out = {}
        for i, item in ipairs(items) do
            out[i] = item.text or item.text_func()
        end
        return table.concat(out, " | ")
    end

    function L.top()
        local w = UIManager._window_stack[#UIManager._window_stack]
        return w and w.widget
    end

    function L.top_text()
        local w = L.top()
        return w and type(w.text) == "string" and w.text or ""
    end

    -- The tab of a KOReader main menu that holds the Readwise entry.
    function L.find_entry(menu)
        if not menu.tab_item_table then
            menu:setUpdateItemTable()
        end
        for tab_index, tab in ipairs(menu.tab_item_table) do
            for _, item in ipairs(tab) do
                if item.text == "Readwise" then
                    return tab_index, item, tab
                end
            end
        end
    end

    function L.menu_item(items, text)
        for _, item in ipairs(items) do
            if (item.text or item.text_func()) == text then
                return item
            end
        end
        B.fail("no menu entry " .. text .. " among: " .. L.texts(items))
    end

    -- One store for every instance of the plugin; the file browser's
    -- instance has its shared state from setup on.
    local first_plugin

    function L.setup()
        local p = B.plugin("koboreadwise")
        B.check(p, "the plugin loaded")
        local _, entry = L.find_entry(B.fm().menu)
        B.check(entry, "the file browser's menu has a Readwise entry")
        entry.sub_item_table_func()
        assert(p.shared.settings:set("token", B.token))
        assert(p.shared.settings:set("api_base", B.server))
        assert(p.shared.settings:set("cafile", B.cafile))
        p.shared.online = function() return L.online == true end
        first_plugin = p
        return p
    end

    function L.store()
        return assert(SyncUI.store(first_plugin))
    end

    function L.record(id)
        return L.store():get(id)
    end

    function L.problems(report)
        local out = {}
        for _, p in ipairs(report.problems or {}) do
            out[#out + 1] = (p.title and (p.title .. ": ") or "") .. p.text
        end
        return table.concat(out, "\n")
    end

    function L.reader()
        local state = B.server_state()
        local docs = {}
        for _, d in ipairs(state.documents) do
            docs[d.id] = d
        end
        return docs, state.log
    end

    function L.tag_names(doc)
        local names = {}
        for _, tag in pairs(doc.tags or {}) do
            names[#names + 1] = tag.name
        end
        table.sort(names)
        return table.concat(names, ", ")
    end

    function L.count_requests(log, part)
        local n = 0
        for _, r in ipairs(log) do
            if tostring(r.path):find(part, 1, true) then
                n = n + 1
            end
        end
        return n
    end

    -- The report of the last sync: SyncUI shows it through show_report.
    local last_report
    local show_report = SyncUI.show_report
    SyncUI.show_report = function(report)
        last_report = report
        return show_report(report)
    end

    -- Before a sync started some other way than L.start_sync.
    function L.expect_report()
        last_report = nil
    end

    function L.start_sync()
        L.expect_report()
        local ui = B.ui() or B.fm()
        local tab_index, entry = L.find_entry(ui.menu)
        B.check(entry, "the menu has a Readwise entry")
        ui.menu:onShowMenu(tab_index)
        B.sleep(0.3)
        local touchmenu = ui.menu.menu_container[1]
        touchmenu:onMenuSelect(entry)
        B.sleep(0.2)
        touchmenu:onMenuSelect(L.menu_item(touchmenu.item_table, "Sync"))
    end

    function L.wait_report(name)
        B.wait(function() return last_report end, 120, "the sync (" .. name .. ")")
        B.sleep(0.3)
        B.screenshot("report-" .. name)
        local text = L.top_text()
        B.log("sync " .. name .. ": " .. text:gsub("\n", " / "))
        B.close_dialogs()
        B.sleep(0.2)
        return last_report, text
    end

    function L.sync(name)
        L.start_sync()
        return L.wait_report(name)
    end

    function L.by_rw_id(ui)
        local out, n = {}, 0
        for _, item in ipairs(ui.annotation.annotations) do
            if item.rw_id then
                out[item.rw_id] = item
                n = n + 1
            end
        end
        return out, n
    end

    function L.hit(ui, pattern, nth)
        local hits = ui.document:findAllText(pattern, false, 0, 10, false, Kodoc.SEARCH_FLAGS)
        ui.document:clearSelection()
        B.check(hits and hits[nth or 1], "the book has: " .. pattern)
        return hits[nth or 1]
    end

    -- A highlight made the way ReaderHighlight:saveHighlight makes one,
    -- from the start of `from` to the end of `to` (the same passage when
    -- nil); nth: on the nth place the book has `from`.
    function L.owner_highlight(ui, from, to, nth)
        local pos0, pos1 = L.hit(ui, from, nth).start, L.hit(ui, to or from, nth)["end"]
        local item = {
            page = pos0, pos0 = pos0, pos1 = pos1,
            text = util.cleanupSelectedText(ui.document:getTextFromXPointers(pos0, pos1)),
            drawer = ui.view.highlight.saved_drawer,
            color = ui.view.highlight.saved_color,
            chapter = ui.toc:getTocTitleByPage(pos0),
        }
        local index = ui.annotation:addItem(item)
        ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = 1, index_modified = index }))
        return item
    end

    function L.open(id)
        local ui = B.open(L.record(id).file)
        B.wait(function()
            local rec = L.record(id)
            if rec.remote_progress ~= nil then
                return false
            end
            for _, entry in pairs(rec.highlights or {}) do
                if entry.state == "pending" then
                    return false
                end
            end
            return true
        end, 20, "the plugin's work on opening " .. id)
        B.sleep(0.2)
        return ui
    end

    function L.fill_dialog(text)
        local dialog = L.top()
        B.check(dialog and dialog.setInputText, "an input dialog is on top")
        dialog:setInputText(text)
        dialog.buttons[1][2].callback()
        B.sleep(0.2)
    end

    return L
end
