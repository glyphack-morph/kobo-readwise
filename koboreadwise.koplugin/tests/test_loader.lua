local T = require("helper")

local plugin_dir = require("koboreadwise.plugin_dir")

local function write(path, data)
    local f = assert(io.open(path, "wb"))
    f:write(data)
    f:close()
end

-- A fresh copy of loader.lua that registers only `names`, from a
-- temporary folder; the real plugin folder stays registered as it was.
local function temp_loader(names)
    local dir = os.tmpname()
    os.remove(dir)
    assert(os.execute("mkdir -p '" .. dir .. "'"))
    local Loader = dofile(plugin_dir .. "/loader.lua")
    Loader.MODULES = names
    local real_dir = package.preload["koboreadwise.plugin_dir"]
    Loader.register(dir)
    package.preload["koboreadwise.plugin_dir"] = real_dir
    return Loader, dir
end

local function forget(names)
    for _, name in ipairs(names) do
        package.preload["koboreadwise." .. name] = nil
        package.loaded["koboreadwise." .. name] = nil
    end
end

T.case("after freeze, modules not loaded yet run this version's code even once their files are replaced", function()
    local names = { "loader_test_used", "loader_test_later", "loader_test_gone", "loader_test_bad" }
    local Loader, dir = temp_loader(names)
    write(dir .. "/loader_test_used.lua", "return 'old used'")
    write(dir .. "/loader_test_later.lua", "loader_test_runs = (loader_test_runs or 0) + 1\nreturn 'old later'")
    write(dir .. "/loader_test_gone.lua", "return 'old gone'")
    write(dir .. "/loader_test_bad.lua", "return (")
    T.eq(require("koboreadwise.loader_test_used"), "old used")
    Loader.freeze()
    T.eq(rawget(_G, "loader_test_runs"), nil, "freezing runs no module")
    -- The update replaces the folder.
    write(dir .. "/loader_test_used.lua", "return 'new used'")
    write(dir .. "/loader_test_later.lua", "return 'new later'")
    os.remove(dir .. "/loader_test_gone.lua")
    write(dir .. "/loader_test_bad.lua", "return 'new bad'")
    T.eq(require("koboreadwise.loader_test_used"), "old used")
    T.eq(require("koboreadwise.loader_test_later"), "old later", "the old code")
    T.eq(rawget(_G, "loader_test_runs"), 1, "run once, when first required")
    T.eq(require("koboreadwise.loader_test_gone"), "old gone", "also when its file is gone")
    -- A file that did not compile keeps loading from the folder, so an
    -- install that repairs it brings the repaired one.
    T.eq(require("koboreadwise.loader_test_bad"), "new bad")
    _G.loader_test_runs = nil
    forget(names)
    os.execute("rm -rf '" .. dir .. "'")
end)

T.case("the loader that main.lua registered is the one require finds", function()
    local Loader = require("koboreadwise.loader")
    T.eq(type(Loader.freeze), "function")
    T.eq(require("koboreadwise.loader"), Loader)
end)
