--[[
An in-memory file system with the operations of Updater.real_fs, for the
update's tests, and a stand-in zip format with its unpacker (the real one
is KOReader's libarchive, which plain LuaJIT does not have).

  local fs = FakeFs.new()
  fs:add_file("/a/b.lua", "return 1")      -- folders on the way are made
  fs:fail("rename", 2, "Device busy")      -- the 2nd rename fails
  fs:listing("/a")                         -- "/a/b.lua=return 1" lines
  local zip = FakeFs.zip({ { path = "x/", mode = "directory" },
                           { path = "x/main.lua", data = "..." } })
  local list, extract = FakeFs.unzip(fs)   -- as ctx.list, ctx.extract
]]

local codec = require("koboreadwise.jsoncodec")

local FakeFs = {}
FakeFs.__index = FakeFs

local function parent_of(path)
    return path:match("^(.*)/[^/]+$")
end

function FakeFs.new()
    local self = setmetatable({ nodes = { ["/"] = { mode = "directory" } }, calls = {}, failures = {} }, FakeFs)
    -- The operations, as functions without self, like Updater.real_fs.
    local fs = self
    self.mode = function(path) return fs:op_mode(path) end
    self.mkdir = function(path) return fs:op_mkdir(path) end
    self.rename = function(from, to) return fs:op_rename(from, to) end
    self.remove_tree = function(path) return fs:op_remove_tree(path) end
    self.write_open = function(path) return fs:op_write_open(path) end
    self.read = function(path, max) return fs:op_read(path, max) end
    self.sync = function() fs.synced = (fs.synced or 0) + 1 end
    self.sync_dir = function() end
    return self
end

-- Makes the nth call of op (counted from now) fail with err.
function FakeFs:fail(op, n, err)
    local list = self.failures[op] or {}
    list[(self.calls[op] or 0) + n] = err
    self.failures[op] = list
end

local function norm(path)
    path = path:gsub("/+$", "")
    return path == "" and "/" or path
end

function FakeFs:count(op)
    self.calls[op] = (self.calls[op] or 0) + 1
    local list = self.failures[op]
    return list and list[self.calls[op]]
end

function FakeFs:add_dir(path)
    path = norm(path)
    if self.nodes[path] then
        return
    end
    local parent = parent_of(path)
    if parent and parent ~= "" then
        self:add_dir(parent)
    end
    self.nodes[path] = { mode = "directory" }
end

function FakeFs:add_file(path, data)
    local parent = parent_of(path)
    if parent and parent ~= "" then
        self:add_dir(parent)
    end
    self.nodes[path] = { mode = "file", data = data or "" }
end

function FakeFs:op_mode(path)
    local node = self.nodes[norm(path)]
    return node and node.mode
end

function FakeFs:op_mkdir(path)
    local err = self:count("mkdir")
    if err then
        return nil, err
    end
    path = norm(path)
    if self.nodes[path] then
        return nil, "File exists"
    end
    local parent = parent_of(path)
    local pnode = self.nodes[(parent == "" or not parent) and "/" or parent]
    if not pnode or pnode.mode ~= "directory" then
        return nil, "No such file or directory"
    end
    self.nodes[path] = { mode = "directory" }
    return true
end

-- Every path at or under `path`.
function FakeFs:under(path)
    local out = {}
    for p in pairs(self.nodes) do
        if p == path or p:sub(1, #path + 1) == path .. "/" then
            out[#out + 1] = p
        end
    end
    return out
end

function FakeFs:op_rename(from, to)
    local err = self:count("rename")
    if err then
        return nil, err
    end
    from, to = norm(from), norm(to)
    if not self.nodes[from] then
        return nil, "No such file or directory"
    end
    if self.nodes[to] then
        return nil, "Directory not empty"
    end
    local tparent = parent_of(to)
    local pnode = self.nodes[tparent ~= "" and tparent or "/"]
    if not pnode or pnode.mode ~= "directory" then
        return nil, "No such file or directory"
    end
    for _, p in ipairs(self:under(from)) do
        self.nodes[to .. p:sub(#from + 1)] = self.nodes[p]
        self.nodes[p] = nil
    end
    return true
end

function FakeFs:op_remove_tree(path)
    local err = self:count("remove_tree")
    if err then
        return nil, err
    end
    for _, p in ipairs(self:under(norm(path))) do
        self.nodes[p] = nil
    end
    return true
end

function FakeFs:op_write_open(path)
    local err = self:count("write_open")
    if err then
        return nil, err
    end
    local parent = parent_of(path)
    local pnode = self.nodes[parent]
    if not pnode or pnode.mode ~= "directory" then
        return nil, path .. ": No such file or directory"
    end
    local fs = self
    local node = { mode = "file", data = "" }
    self.nodes[path] = node
    local parts = {}
    local handle = {}
    function handle.write(_, data)
        local werr = fs:count("write")
        if werr then
            return nil, werr
        end
        parts[#parts + 1] = data
        return handle
    end
    function handle.close()
        node.data = table.concat(parts)
        local cerr = fs:count("close")
        if cerr then
            return nil, cerr
        end
        return true
    end
    return handle
end

function FakeFs:op_read(path, max)
    local node = self.nodes[norm(path)]
    if not node or node.mode ~= "file" then
        return nil
    end
    if max and #node.data == 0 then
        return nil
    end
    return max and node.data:sub(1, max) or node.data
end

-- The tree under `path` as sorted lines: path=data for files, path/ for
-- folders, with `path` cut off the front.
function FakeFs:listing(path)
    path = norm(path)
    local lines = {}
    for _, p in ipairs(self:under(path)) do
        local node = self.nodes[p]
        local rel = p:sub(#path + 2)
        if rel ~= "" then
            lines[#lines + 1] = node.mode == "directory" and (rel .. "/") or (rel .. "=" .. node.data)
        end
    end
    table.sort(lines)
    return table.concat(lines, "\n")
end

-- A stand-in zip: entries { path, mode ("file" when nil), data }.
function FakeFs.zip(entries)
    local list = {}
    for i, e in ipairs(entries) do
        list[i] = { path = e.path, mode = e.mode or "file", data = e.data or "", size = e.size or #(e.data or "") }
    end
    return "FAKEZIP1\n" .. codec.encode(list)
end

-- ctx.list and ctx.extract for stand-in zips in this file system.
-- fs.extracts counts the zips extracted.
function FakeFs.unzip(fs)
    local function list(zip)
        local data = fs.read(zip)
        if not data or data:sub(1, 9) ~= "FAKEZIP1\n" then
            return nil, "Unrecognized archive format"
        end
        return codec.decode(data:sub(10))
    end
    local function extract(zip, dest)
        fs.extracts = (fs.extracts or 0) + 1
        for _, e in ipairs(assert(list(zip))) do
            local path = dest .. "/" .. e.path:gsub("/$", "")
            if e.mode == "directory" then
                fs:add_dir(path)
            else
                fs:add_file(path, e.data)
            end
        end
        return true
    end
    return list, extract
end

return FakeFs
