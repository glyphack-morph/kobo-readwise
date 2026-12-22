--[[
An in-memory Readwise Reader account behind the same interface as Api
(api.lua): list, create_highlight, save_url, update, delete, with the same
result shapes and failure kinds. For the sync tests.

  local reader = FakeReader.new()
  reader:add_doc{ id = "d1", title = "A", html = "<p>Some text.</p>" }
  reader:add_highlight("d1", "Some text.", "a note")   -- returns its id
  reader:drop("d1")   -- deleted in Reader's own app, with its highlights
  reader:fail("update", 2, "status")   -- the 2nd update from now fails
  reader.calls                          -- { { method, args }, ... }

Times are ISO 8601 strings from a clock that moves one second per change
(reader:tick() moves it by hand). A created highlight must be in the
parent's text (its HTML without tags), else the answer is "rejected" as
Reader's 400; one already there is answered with existed = true.
]]

local FakeReader = {}
FakeReader.__index = FakeReader

function FakeReader.new()
    return setmetatable({ docs = {}, order = {}, clock = 0, n = 0, calls = {}, counts = {}, fails = {} }, FakeReader)
end

function FakeReader:now()
    local t = 1797500000 + self.clock -- 2026-12-18
    return os.date("!%Y-%m-%dT%H:%M:%S", t) .. ".000000+00:00"
end

function FakeReader:tick(seconds)
    self.clock = self.clock + (seconds or 1)
    return self:now()
end

local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = copy(x) end
    return out
end

-- Tags as Reader sends them: keyed by tag key, { name } values.
local function tag_object(names)
    local out = {}
    for _, name in ipairs(names or {}) do
        out[name:lower()] = { name = name, type = "manual" }
    end
    return out
end

function FakeReader:add_doc(d)
    local doc = {
        id = d.id, title = d.title or d.id, author = d.author, category = d.category or "article",
        location = d.location or "new", reading_progress = d.reading_progress or 0,
        tags = tag_object(d.tags), notes = d.notes or "", html_content = d.html or "<p>Text of " .. d.id .. ".</p>",
        source_url = d.source_url or ("https://example.com/" .. d.id), site_name = "example.com",
        created_at = d.created_at or self:tick(), last_opened_at = d.last_opened_at,
    }
    doc.updated_at = doc.created_at
    self.docs[doc.id] = doc
    self.order[#self.order + 1] = doc.id
    return doc
end

function FakeReader:add_highlight(parent_id, text, note, offset)
    self.n = self.n + 1
    local id = "h" .. self.n
    local h = { id = id, category = "highlight", parent_id = parent_id, content = text, notes = note or "",
        highlight_offset = offset, location = "new", created_at = self:tick() }
    h.updated_at = h.created_at
    self.docs[id] = h
    self.order[#self.order + 1] = id
    return id
end

function FakeReader:highlights_of(parent_id)
    local out = {}
    for _, id in ipairs(self.order) do
        local d = self.docs[id]
        if d and d.parent_id == parent_id then out[#out + 1] = d end
    end
    return out
end

-- Changes a document or highlight as Reader's own app would.
function FakeReader:edit(id, fields)
    local d = self.docs[id]
    for k, v in pairs(fields) do
        if k == "tags" then v = tag_object(v) end
        d[k] = v
    end
    d.updated_at = self:tick()
end

-- The owner deletes a document in Reader: its highlights go with it.
function FakeReader:drop(id)
    for _, h in ipairs(self:highlights_of(id)) do self.docs[h.id] = nil end
    self.docs[id] = nil
end

function FakeReader:fail(method, nth, kind, err)
    local at = (self.counts[method] or 0) + (nth or 1)
    self.fails[method] = self.fails[method] or {}
    self.fails[method][at] = { kind = kind, error = err or ("Reader failed: " .. kind) }
end

-- Counts the call; returns the failure scripted for it, if any.
function FakeReader:enter(method, args)
    self.calls[#self.calls + 1] = { method = method, args = copy(args) }
    self.counts[method] = (self.counts[method] or 0) + 1
    local f = self.fails[method] and self.fails[method][self.counts[method]]
    if f then
        return { ok = false, kind = f.kind, error = f.error, status = f.kind == "rejected" and 400 or nil }
    end
end

function FakeReader:calls_of(method)
    local out = {}
    for _, c in ipairs(self.calls) do
        if c.method == method then out[#out + 1] = c.args end
    end
    return out
end

local function after(a, b)
    return a > b -- the clock's strings sort as times
end

function FakeReader:list(params)
    local f = self:enter("list", params)
    if f then return f end
    local matches = {}
    for _, id in ipairs(self.order) do
        local d = self.docs[id]
        if d and (params.id == nil or d.id == params.id)
                and (params.location == nil or d.location == params.location)
                and (params.category == nil or d.category == params.category)
                and (params.updatedAfter == nil or after(d.updated_at, params.updatedAfter)) then
            local out = copy(d)
            if not params.withHtmlContent then out.html_content = nil end
            matches[#matches + 1] = out
        end
    end
    local start = tonumber(params.pageCursor or 0) or 0
    local limit = params.limit or 100
    local page = {}
    for i = start + 1, math.min(#matches, start + limit) do
        page[#page + 1] = matches[i]
    end
    local next_cursor = start + limit < #matches and tostring(start + limit) or nil
    return { ok = true, results = page, next = next_cursor, count = #matches }
end

local function plain(html)
    return (html or ""):gsub("<[^>]*>", " "):gsub("%s+", " ")
end

-- A link saved to Reader becomes a document in the inbox; a URL it has
-- already is answered with that document.
function FakeReader:save_url(url)
    local f = self:enter("save_url", url)
    if f then return f end
    for _, id in ipairs(self.order) do
        local d = self.docs[id]
        if d and d.source_url == url and not d.parent_id then
            return { ok = true, id = d.id, existed = true }
        end
    end
    self.n = self.n + 1
    -- reader.fetching = true: Reader has not fetched the page yet.
    local doc = self:add_doc{ id = "saved" .. self.n, title = "Saved " .. self.n, source_url = url,
        html = self.fetching and "" or nil }
    return { ok = true, id = doc.id }
end

function FakeReader:create_highlight(h)
    local f = self:enter("create_highlight", h)
    if f then return f end
    local parent = self.docs[h.parent_id]
    if not parent then
        return { ok = false, kind = "gone", status = 404, error = "Not found." }
    end
    for _, d in ipairs(self:highlights_of(h.parent_id)) do
        if d.content == h.content then
            return { ok = true, id = d.id, existed = true }
        end
    end
    local at = plain(parent.html_content):find(h.content, 1, true)
    if not at then
        return { ok = false, kind = "rejected", status = 400, error = "Could not find the highlight in the document." }
    end
    local id = self:add_highlight(h.parent_id, h.content, h.notes, at - 1)
    return { ok = true, id = id }
end

function FakeReader:update(id, fields)
    local f = self:enter("update", { id = id, fields = fields })
    if f then return f end
    if not self.docs[id] then
        return { ok = false, kind = "gone", status = 404, error = "Not found." }
    end
    self:edit(id, fields)
    return { ok = true }
end

function FakeReader:delete(id)
    local f = self:enter("delete", { id = id })
    if f then
        if f.kind == "gone" then return { ok = true, gone = true } end
        return f
    end
    if not self.docs[id] then
        return { ok = true, gone = true }
    end
    self.docs[id] = nil
    return { ok = true }
end

return FakeReader
