--[[
The owner's choices, in KOReader's settings folder (koboreadwise.lua),
with one table of defaults and one check per setting:
  token            the Readwise access token (a secret: never shown in
                   full, logged or put in a report)
  folder           where the EPUBs go; default a "Readwise" folder under
                   KOReader's home folder
  skip             the set of Reader categories not downloaded
  sleep_sync       whether a sync runs when the device goes to sleep
  last_sync        no choice, but kept here: how the last whole sync went
                   (sync_ui.lua, SyncUI.remember)
  api_base, cafile only the bench sets these, to reach a stand-in server

Settings:get reads a stored value its check refuses (edited by hand, or
written by another version) as not set, and leaves it in the file.

The LuaSettings object comes in as an argument, so tests pass a fake.
Settings:take_token_file reads a token from a text file the owner put on
the device over USB, because typing a 50 character token on an e-ink
keyboard is error prone.
]]

local Api = require("koboreadwise.api")

local Settings = {}
Settings.__index = Settings

-- The categories of Reader documents to read (Reader also has highlight
-- and note, which are not documents to read).
Settings.CATEGORIES = { "article", "email", "rss", "pdf", "epub", "tweet", "video" }

-- The folder under KOReader's home folder that the EPUBs go to by default.
Settings.FOLDER_NAME = "Readwise"

-- The name of the token file the owner can drop in the home folder.
Settings.TOKEN_FILE = "readwise-token.txt"

-- Defaults; folder is worked out from the home folder (Settings.new).
Settings.DEFAULTS = {
    token = "",
    skip = { video = true },
    sleep_sync = true,
    last_sync = {},
    api_base = Api.BASE,
    cafile = nil,
}

local KNOWN_CATEGORY = {}
for _, c in ipairs(Settings.CATEGORIES) do
    KNOWN_CATEGORY[c] = true
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- One check per setting: the value to keep (trimmed, copied), or nil and
-- why it is refused.
Settings.CHECKS = {
    token = function(v)
        if type(v) ~= "string" then
            return nil, "the token is not text"
        end
        v = trim(v)
        if v == "" or #v > 200 or v:find("[^\33-\126]") then
            return nil, "that is not a Readwise access token"
        end
        return v
    end,
    folder = function(v)
        if type(v) ~= "string" or v:sub(1, 1) ~= "/" or v:find("%c") then
            return nil, "the folder must be a full path"
        end
        v = v:gsub("(.)/+$", "%1")
        return v
    end,
    skip = function(v)
        if type(v) ~= "table" then
            return nil, "not a set of categories"
        end
        local set = {}
        for category, on in pairs(v) do
            if not KNOWN_CATEGORY[category] then
                return nil, "unknown category " .. tostring(category)
            end
            if on then
                set[category] = true
            end
        end
        return set
    end,
    sleep_sync = function(v)
        if type(v) ~= "boolean" then
            return nil, "not on or off"
        end
        return v
    end,
    last_sync = function(v)
        if type(v) ~= "table" then
            return nil, "not a record of a sync"
        end
        return v
    end,
    api_base = function(v)
        local host, why = Api.parse_base(v)
        if not host then
            return nil, why
        end
        return (v:gsub("/$", ""))
    end,
    cafile = function(v)
        if type(v) ~= "string" or v:sub(1, 1) ~= "/" then
            return nil, "the certificate file must be a full path"
        end
        return v
    end,
}

local function copy(v)
    if type(v) ~= "table" then
        return v
    end
    local t = {}
    for k, x in pairs(v) do
        t[k] = copy(x)
    end
    return t
end

-- `store` is any object with readSetting, saveSetting, delSetting and
-- flush (LuaSettings); `home` is KOReader's home folder.
function Settings.new(store, home)
    local self = setmetatable({ store = store, defaults = copy(Settings.DEFAULTS) }, Settings)
    if type(home) == "string" and home ~= "" then
        self.defaults.folder = home:gsub("/+$", "") .. "/" .. Settings.FOLDER_NAME
    end
    return self
end

-- Opens the plugin's settings file inside KOReader.
function Settings.open(home)
    local DataStorage = require("datastorage")
    local LuaSettings = require("luasettings")
    return Settings.new(LuaSettings:open(DataStorage:getSettingsDir() .. "/koboreadwise.lua"), home)
end

-- The value of a setting (a copy for tables), its default while it is not
-- set or its stored value is refused by its check.
function Settings:get(key)
    local check = assert(Settings.CHECKS[key], "unknown setting")
    local v = self.store:readSetting(key)
    if v ~= nil then
        v = check(v)
    end
    if v == nil then
        v = self.defaults[key]
    end
    return copy(v)
end

-- Stores a setting; nil goes back to the default. Returns true, or nil and
-- why the value is refused (then nothing changes).
function Settings:set(key, value)
    local check = assert(Settings.CHECKS[key], "unknown setting")
    if value == nil then
        self.store:delSetting(key)
    else
        local v, why = check(value)
        if v == nil then
            return nil, why
        end
        self.store:saveSetting(key, v)
    end
    self.store:flush()
    return true
end

-- True when documents of `category` are not downloaded.
function Settings:skips(category)
    return self:get("skip")[category] == true
end

-- True when a token is set.
function Settings:has_token()
    return self:get("token") ~= ""
end

--[[
Reads a token from the text file at `path` (the first line that is not
blank, trimmed; a byte order mark is ignored), stores it and removes the
file. fs is Store.real_fs() when not given (mode, read, remove).
Returns true when a token was taken (and, when the file could not be
removed, a second value saying so), or false and why not. A file that
holds no token is left alone. The token is never in a returned text.
]]
function Settings:take_token_file(path, fs)
    fs = fs or require("koboreadwise.store").real_fs()
    if not fs.mode(path) then
        return false, "no token file"
    end
    local data = fs.read(path)
    if not data then
        return false, "the token file cannot be read"
    end
    data = data:gsub("^\239\187\191", "")
    local line
    for l in (data .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        if l:find("%S") then
            line = l
            break
        end
    end
    if not line then
        return false, "the token file is empty"
    end
    local ok = self:set("token", line)
    if not ok then
        return false, "the token file does not hold a Readwise access token"
    end
    local removed = fs.remove(path)
    if not removed then
        return true, "the token was taken, but the file could not be deleted"
    end
    return true
end

return Settings
