--[[
Runs every tests/test_*.lua under plain luajit and exits non zero on any
failure. Usage, from the plugin folder or anywhere:
  luajit tests/run.lua [--smoke] [pattern]
With --smoke it also runs the slower tests/smoke_*.lua (about half a
minute), each in a luajit process of its own.
]]

local script = debug.getinfo(1, "S").source:sub(2)
if script:sub(1, 1) ~= "/" then
    local pwd = io.popen("pwd"):read("*l")
    script = pwd .. "/" .. script
end
local tests_dir = script:match("^(.*)/[^/]+$")
local plugin_dir = tests_dir:match("^(.*)/[^/]+$")

package.path = tests_dir .. "/?.lua;" .. package.path
dofile(plugin_dir .. "/loader.lua").register(plugin_dir)

local T = require("helper")
local smoke = false
local pattern
for _, a in ipairs(arg or {}) do
    if a == "--smoke" then
        smoke = true
    else
        pattern = a
    end
end

local files = {}
local p = io.popen('ls "' .. tests_dir .. '"')
for name in p:lines() do
    if name:match("^test_.*%.lua$") and (not pattern or name:find(pattern, 1, true)) then
        files[#files + 1] = name
    end
end
p:close()
table.sort(files)

for _, name in ipairs(files) do
    T.file(name)
    local ok, err = pcall(dofile, tests_dir .. "/" .. name)
    if not ok then
        T.load_error(name, err)
    end
end

-- A smoke script loads KOReader stand-ins into package.loaded and turns
-- the JIT off, so it runs apart; its summary line is added to the count.
local function run_smoke(name)
    T.file(name)
    local proc = io.popen('cd "' .. plugin_dir .. '" && luajit "' .. tests_dir .. "/" .. name .. '" 2>&1')
    local out = proc:read("*a")
    proc:close()
    local passed, failed = out:match("\n(%d+) passed, (%d+) failed\n")
    if not passed then
        T.load_error(name, out)
        return
    end
    T.passed = T.passed + tonumber(passed)
    T.failed = T.failed + tonumber(failed)
    if tonumber(failed) > 0 then
        T.failures[#T.failures + 1] = out
    end
    io.write(string.format("  %s passed, %s failed\n", passed, failed))
end

if smoke then
    local ls = io.popen('ls "' .. tests_dir .. '"')
    for name in ls:lines() do
        if name:match("^smoke_.*%.lua$") and name ~= "smoke_env.lua"
            and (not pattern or name:find(pattern, 1, true)) then
            run_smoke(name)
        end
    end
    ls:close()
end

os.exit(T.report() and 0 or 1)
