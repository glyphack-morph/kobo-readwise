--[[
Registers every module of this plugin under the "koboreadwise." prefix in
package.preload, so plugin modules never collide with KOReader modules or
with other plugins that use the same short file names. A module is read
from its file the first time it is required.

An update replaces the plugin folder while this version keeps running
until KOReader restarts ("Restart later"), so a module first required
after it would come from the new version, next to old modules already
loaded. Loader.freeze, called just before the update, compiles every
module not loaded yet into package.preload, so until the restart every
module is this version's. Compiling runs no module code and costs a
fraction of a second, once per update; nothing changes at plugin start.

The same layout as kobo-draw's loader (github.com/glyphack-morph/kobo-draw).
]]

local Loader = {}

Loader.MODULES = {
    "api",
    "dialogs",
    "epub",
    "highlights",
    "https",
    "json",
    "jsoncodec",
    "kodoc",
    "menu",
    "placement",
    "position",
    "settings",
    "sleep",
    "store",
    "sync",
    "sync_ui",
    "tls",
    "update_ui",
    "updater",
    "verified_tls",
}

-- The file of each module this copy registered, by key.
local paths = {}

function Loader.register(dir)
    -- The plugin folder, for modules that read files shipped with it.
    package.preload["koboreadwise.plugin_dir"] = function() return dir end
    -- This loader, for Loader.freeze.
    if not package.preload["koboreadwise.loader"] then
        package.preload["koboreadwise.loader"] = function() return Loader end
    end
    for _, name in ipairs(Loader.MODULES) do
        local key = "koboreadwise." .. name
        if not package.preload[key] then
            local path = dir .. "/" .. name .. ".lua"
            paths[key] = path
            package.preload[key] = function()
                return dofile(path)
            end
        end
    end
end

-- Compiles every registered module that is not loaded yet into
-- package.preload, so a later require runs the code of the files as they
-- are now (see the top). A file that does not compile keeps being read
-- when required. Returns how many modules were compiled.
function Loader.freeze()
    local count = 0
    for key, path in pairs(paths) do
        if package.loaded[key] == nil then
            local chunk = loadfile(path)
            if chunk then
                package.preload[key] = chunk
                count = count + 1
            end
        end
    end
    return count
end

return Loader
