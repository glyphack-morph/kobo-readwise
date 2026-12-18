--[[
The small screens the plugin shows with plain KOReader widgets: a message,
a message for a step that blocks the screen, and one line of text typed by
the owner. (Readwise > Update has its own in update_ui.lua, which stays a
copy of kobo-draw's.)
]]

local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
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

--[[
Asks for one line of text. opts: title, description, hint, and
save(text), which returns true, or nil and why the text is refused; then
the reason shows and the dialog stays. The field starts empty.
]]
function Dialogs.ask_text(opts)
    local dialog
    dialog = InputDialog:new{
        title = opts.title,
        description = opts.description,
        input = "",
        input_hint = opts.hint,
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
                is_enter_default = true,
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
