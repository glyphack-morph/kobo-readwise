--[[
The small screens the plugin shows with plain KOReader widgets: a message,
a message for a step that blocks the screen, a short notice that goes
away by itself, a long text to page through, and text typed by the owner.
(Readwise > Update has its own in update_ui.lua, which stays a copy of
kobo-draw's.)
]]

local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local Dialogs = {}

-- Shows a message until tapped.
function Dialogs.tell(text)
    UIManager:show(InfoMessage:new{ text = text })
end

-- Shows a message and paints it at once, for a step that blocks the
-- screen right after. Returns the function that takes it away.
function Dialogs.busy(text)
    local info = InfoMessage:new{ text = text }
    UIManager:show(info)
    UIManager:forceRePaint()
    return function()
        UIManager:close(info)
    end
end

-- Shows a line at the top of the screen for a few seconds.
function Dialogs.notice(text)
    UIManager:show(Notification:new{ text = text })
end

-- Shows a long text to page through, under a title.
function Dialogs.show_text(title, text)
    UIManager:show(TextViewer:new{ title = title, text = text })
end

--[[
Asks for text. opts: title, description, hint, text (what the field
starts with, default empty), multiline (a note: several lines, as tall as
the screen allows) and save(text), which returns true, or nil and why the
text is refused; then the reason shows and the dialog stays.
]]
function Dialogs.ask_text(opts)
    local dialog
    dialog = InputDialog:new{
        title = opts.title,
        description = opts.description,
        input = opts.text or "",
        input_hint = opts.hint,
        allow_newline = opts.multiline or nil,
        add_scroll_buttons = opts.multiline or nil,
        use_available_height = opts.multiline or nil,
        buttons = { {
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Save"),
                is_enter_default = not opts.multiline,
                callback = function()
                    local ok, why = opts.save(dialog:getInputText())
                    if ok then
                        UIManager:close(dialog)
                    else
                        Dialogs.tell(why)
                    end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

return Dialogs
