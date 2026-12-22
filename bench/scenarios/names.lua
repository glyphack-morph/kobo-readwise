-- File names on the real file system: "{title} From {author}" for a new
-- download, long Persian texts cut inside their own limits, the title alone
-- without an author; a file that was already there keeps its old name, with
-- its highlight, through a sync and a new title in Reader.
-- bench: server=empty timeout=120
local B = ...
local L = dofile(B.bench .. "/scenarios/lib_sync.lua")(B)
local ffiUtil = require("ffi/util")

L.setup()
local function add(id, title, author)
    local code = B.control("POST", "/__set", { new_document = { id = id, title = title, author = author,
        category = "article", location = "new", html_content = "<p>The first line of " .. id .. ".</p>" } })
    B.eq(code, 200, "added " .. id)
end
local function name(id)
    return L.record(id).file:match("([^/]*)%.epub$")
end

add("plain", "Slow Water: part 1/2", "Ann Lee")
add("nobody", "Slow Water", "")
add("persian", string.rep("آب آهسته ", 20), string.rep("نویسنده ", 20))
local r = L.sync("1-new")
B.eq(L.problems(r), "")
B.eq(r.taken.documents, 3)
B.eq(name("plain"), "Slow Water part 1 2 From Ann Lee")
B.eq(name("nobody"), "Slow Water")
local title, author = name("persian"):match("^(.*) From (.*)$")
B.check(title and #title <= 80 and #title > 70, "the title has its 80 bytes: " .. tostring(title and #title))
B.check(#author <= 40 and #author > 30, "the author its 40: " .. #author)
B.check(L.exists(L.record("persian").file), "the file system took it")
B.fact("persian", name("persian"))

-- As a file downloaded by v0.2.3: the title alone.
local record = L.record("plain")
local old = record.file:gsub(" From Ann Lee", "")
assert(os.rename(ffiUtil.realpath(record.file), old))
record.file = old
assert(L.store():save())
local ui = L.open("plain")
local mine = L.owner_highlight(ui, "The first line")
B.control("POST", "/__set", { id = "plain", fields = { title = "A new title" } })
r = L.sync("2-open")
B.eq(L.problems(r), "")
B.check(mine.rw_id, "its highlight went to Reader")
B.close()
B.eq(L.sync("3-closed").ok, true)
B.eq(L.record("plain").file, old, "the file keeps its name")
B.check(L.exists(old), "and is there")
B.eq(#B.sidecar_data(old).annotations, 1)
