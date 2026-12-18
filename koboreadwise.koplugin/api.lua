--[[
The Readwise Reader endpoints this plugin uses, and nothing else: check
the token, list documents one page at a time, create a highlight, update
a document or highlight, delete one, and list the tags. Every call is one
HTTPS request through the injected client (koboreadwise.https), so tests
pass a fake that records the requests and plays scripted answers.

Results are { ok = true, ... } or { ok = false, kind, error, status }.
The kinds this module adds to the transport kinds of the client:
  token         no token set, or Reader answered 401 or 403
  rejected      Reader refused this request: 400, or any other 4xx that is
                not listed here (error says what Reader said, shortened).
                It concerns the one thing asked, not the connection.
  gone          Reader answered 404: the document or highlight is not there
  status        any other answer that is not 2xx (Reader's own trouble, 5xx)
  rate_limited  still 429 after MAX_RETRIES waits
  cancelled     the wait() function said stop while waiting out a 429
  bad_reply     a 2xx answer that is not the JSON expected
  bad_request   the body given cannot be written as JSON (a bug)

Requests go only to the host and port of `base` (https://readwise.io, port
443; the bench passes a stand-in server on localhost with its own port).
The access token is a secret: it goes into the Authorization header and
nowhere else, and is cut out of every error text this module returns.

JSON nulls in Reader's answers come out as nil at any depth, so callers can
write `doc.notes or ""`.
]]

local Api = {}
Api.__index = Api

Api.BASE = "https://readwise.io"
-- How many times a 429 answer is waited out before giving up.
Api.MAX_RETRIES = 3
-- Seconds to wait after a 429 without a usable Retry-After, and the most
-- any Retry-After is trusted with.
Api.DEFAULT_WAIT = 60
Api.MAX_WAIT = 300
-- Largest answer read. A list page with withHtmlContent can be large; the
-- caller asks for those one document at a time.
Api.MAX_BYTES = 16 * 1024 * 1024
-- Characters of Reader's error text kept in an error.
Api.ERROR_CHARS = 300
-- Tag list pages read at most, against a cursor that never ends.
Api.MAX_TAG_PAGES = 100

-- The query parameters list() passes on, in the order they go in the URL.
Api.LIST_PARAMS = { "id", "location", "category", "tag", "updatedAfter", "withHtmlContent", "limit", "pageCursor" }

local function failure(kind, fields)
    fields = fields or {}
    fields.ok = false
    fields.kind = kind
    return fields
end

-- Percent-encodes everything but the unreserved characters of RFC 3986.
function Api.escape(value)
    return (tostring(value):gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- The query string for `params` (keys in the order of `order`), "" when
-- empty. A list value repeats the key (Reader takes up to five tag
-- parameters); booleans are true and false.
local function query(params, order)
    local parts = {}
    for _, key in ipairs(order) do
        local value = params[key]
        local values = type(value) == "table" and value or { value }
        for _, v in ipairs(values) do
            if v ~= nil then
                parts[#parts + 1] = key .. "=" .. Api.escape(v)
            end
        end
    end
    if #parts == 0 then
        return ""
    end
    return "?" .. table.concat(parts, "&")
end

-- `value` with every JSON null (codec.null) removed at any depth. Tables
-- are changed in place and returned.
function Api.strip_nulls(value, null)
    if value == null then
        return nil
    end
    if type(value) == "table" then
        for k, v in pairs(value) do
            if v == null then
                value[k] = nil
            elseif type(v) == "table" then
                Api.strip_nulls(v, null)
            end
        end
    end
    return value
end

--[[
What create_highlight sends as `content` for a passage. The one place that
decides whether Reader takes it as plain text or as HTML.

Decision: plain text, as it is. Evidence (2026-12-18):
- Reader's API page says content is "the passage to highlight, as it reads
  in the parent document's content", and its example is plain text.
- Endle's readwisereader plugin (the upstream one; its README says PRs are
  merged after a maintainer tested them) sends the KOReader text as is,
  and its test sends "A 'quote' & punctuation." unescaped.
- cnnlisboa's fork escapes & < > to entities, with a comment that Reader
  matches against the HTML, but states no test against a real account,
  and its own matcher says Reader "may wrap" what it sends.
A real account (2026-12-18) lists passages as plain text, with & and
typographic quotes as they are, which fits. Creating was not tried against
one. If the owner's account shows that a
passage with & or < is rejected (400) while others are placed, change this
to: return (text:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
]]
function Api.passage(text)
    return text
end

-- A highlight document from list() (category highlight) as
-- { id, parent_id, text, note, offset, updated_at }. As a real account
-- returns it (2026-12-18): the passage is in `content`, plain text, its
-- paragraphs separated by one or more line breaks; `notes` is the note
-- (Reader also lists it as a document of category note whose parent is the
-- highlight); `highlight_offset` is near the passage's place in the
-- parent's text, not exactly on it; title, author and summary are empty.
-- note is "" when there is none; text is nil when there is no passage.
function Api.highlight(doc)
    return {
        id = doc.id,
        parent_id = doc.parent_id,
        text = type(doc.content) == "string" and doc.content ~= "" and doc.content or nil,
        note = type(doc.notes) == "string" and doc.notes or "",
        offset = tonumber(doc.highlight_offset),
        updated_at = doc.updated_at,
    }
end

-- Seconds to wait after a 429: Retry-After when it is a number of
-- seconds, else DEFAULT_WAIT, never more than MAX_WAIT.
function Api.retry_after(headers)
    local seconds = tonumber(headers and headers["retry-after"])
    if not seconds or seconds ~= seconds or seconds < 0 then
        return Api.DEFAULT_WAIT
    end
    return math.min(seconds, Api.MAX_WAIT)
end

-- Splits `base` (https://host or https://host:port) into host and port.
-- nil and why for anything else. settings.lua checks api_base with it.
function Api.parse_base(base)
    if type(base) ~= "string" then
        return nil, "no base URL"
    end
    local host, port = base:match("^[hH][tT][tT][pP][sS]://([%w%.%-]+):?(%d*)/?$")
    if not host then
        return nil, "the base URL is not https://host[:port]"
    end
    port = port == "" and 443 or tonumber(port)
    if port < 1 or port > 65535 then
        return nil, "bad port in the base URL"
    end
    return host:lower(), port
end

--[[
opts:
  https     the HTTPS client (koboreadwise.https when not given)
  net       { socket, ssl } for the client
  token     function returning the access token
  base      "https://readwise.io" unless the bench points elsewhere
  cafile    certificate file for the client
  wait      function(seconds): true to try again after a 429, false to stop
  deadline  passed to every request
  codec     JSON codec (koboreadwise.jsoncodec when not given)
Returns the api, or nil and why when base is not an https URL.
]]
function Api.new(opts)
    local base = opts.base or Api.BASE
    local host, port = Api.parse_base(base)
    if not host then
        return nil, port
    end
    return setmetatable({
        https = opts.https or require("koboreadwise.https"),
        net = opts.net,
        token = opts.token,
        base = base:gsub("/$", ""),
        host = host,
        port = port,
        cafile = opts.cafile,
        wait = opts.wait,
        deadline = opts.deadline,
        codec = opts.codec or require("koboreadwise.jsoncodec"),
    }, Api)
end

-- True for the host and port of base only. The client asks it for every
-- URL, redirects included.
function Api:allow(target)
    return target.host == self.host and target.port == self.port
end

-- `text` shortened to ERROR_CHARS on one line, with the token cut out.
function Api:clean(text, token)
    text = tostring(text or ""):gsub("%s+", " ")
    if token and token ~= "" then
        local at = text:find(token, 1, true)
        while at do
            text = text:sub(1, at - 1) .. "[token]" .. text:sub(at + #token)
            at = text:find(token, 1, true)
        end
    end
    if #text > Api.ERROR_CHARS then
        text = text:sub(1, Api.ERROR_CHARS) .. "..."
    end
    return text
end

--[[
One request to Reader: method, path with its query, and a body table sent
as JSON. Waits out 429 answers (see the top). Returns the client's result
for a 2xx answer, else a failure of this module's kinds.
]]
function Api:request(method, path, body)
    local token = self.token and self.token()
    if type(token) ~= "string" or token == "" then
        return failure("token", { error = "no Readwise access token is set" })
    end
    local headers = { ["Authorization"] = "Token " .. token }
    local data
    if body ~= nil then
        local ok, encoded = pcall(self.codec.encode, body)
        if not ok then
            return failure("bad_request", { error = self:clean(encoded, token) })
        end
        data = encoded
        headers["Content-Type"] = "application/json"
    end
    local retries = 0
    while true do
        local r = self.https.request({
            net = self.net,
            method = method,
            url = self.base .. path,
            headers = headers,
            accept = "application/json",
            body = data,
            allow = function(target) return self:allow(target) end,
            max_bytes = Api.MAX_BYTES,
            deadline = self.deadline,
            cafile = self.cafile,
        })
        if r.ok then
            return r
        end
        local status = r.status
        if r.kind ~= "status" then
            return failure(r.kind, { error = self:clean(r.error or r.kind, token) })
        elseif status == 401 or status == 403 then
            return failure("token", { status = status, error = "Reader did not accept the access token" })
        elseif status == 429 then
            if retries >= Api.MAX_RETRIES or not self.wait then
                return failure("rate_limited", { status = status, error = "Reader is busy (too many requests)" })
            end
            if not self.wait(Api.retry_after(r.headers)) then
                return failure("cancelled", { status = status, error = "cancelled while waiting for Reader" })
            end
            retries = retries + 1
        else
            local kind = (status == 404 and "gone") or (status >= 400 and status < 500 and "rejected") or "status"
            local said = self:clean(r.body, token)
            if kind == "status" then
                -- Reader's own trouble: the number says more than the body.
                said = "HTTP " .. tostring(status) .. (said ~= "" and (" " .. said) or "")
            end
            return failure(kind, { status = status, error = said })
        end
    end
end

-- The decoded JSON object of a 2xx answer, with nulls removed, or a
-- bad_reply failure.
function Api:decode(r)
    local doc, err = self.codec.decode(r.body or "")
    if type(doc) ~= "table" then
        return nil, failure("bad_reply", { status = r.status, error = "Reader's answer is not JSON: " .. tostring(err) })
    end
    return Api.strip_nulls(doc, self.codec.null)
end

-- GET /api/v2/auth/ answers 204 for a good token.
function Api:check_token()
    local r = self:request("GET", "/api/v2/auth/")
    if not r.ok then
        return r
    end
    return { ok = true }
end

--[[
One page of the document list. params: location, category, updatedAfter,
id, withHtmlContent, limit, pageCursor, tag. Returns { ok = true, results,
next (the cursor of the next page, nil on the last), count }.
]]
function Api:list(params)
    local r = self:request("GET", "/api/v3/list/" .. query(params or {}, Api.LIST_PARAMS))
    if not r.ok then
        return r
    end
    local doc, bad = self:decode(r)
    if not doc then
        return bad
    end
    if type(doc.results) ~= "table" then
        return failure("bad_reply", { status = r.status, error = "Reader's list has no results" })
    end
    local next_cursor = doc.nextPageCursor
    if next_cursor == "" then
        next_cursor = nil
    end
    return { ok = true, results = doc.results, next = next_cursor, count = tonumber(doc.count) }
end

--[[
Creates a highlight on the document parent_id. content is the passage
(see Api.passage); notes is left out when blank: Reader rejects a blank
note with 400 on create (found by Endle's plugin), and Reader trims notes,
so whitespace counts as blank. On a passage already highlighted Reader
answers 200 with that highlight. Returns { ok = true, id, existed }.
]]
function Api:create_highlight(h)
    local body = { parent_id = h.parent_id, content = Api.passage(h.content) }
    if type(h.notes) == "string" and h.notes:find("%S") then
        body.notes = h.notes
    end
    if h.tags then
        body.tags = self.codec.array(h.tags)
    end
    local r = self:request("POST", "/api/v3/save/", body)
    if not r.ok then
        return r
    end
    local doc, bad = self:decode(r)
    if not doc then
        return bad
    end
    if type(doc.id) ~= "string" or doc.id == "" then
        return failure("bad_reply", { status = r.status, error = "Reader created the highlight without an id" })
    end
    return { ok = true, id = doc.id, existed = r.status == 200 or nil }
end

-- What Reader shows as the source of a link saved from here.
Api.SAVED_USING = "KOReader"

--[[
Saves a link (a URL) to Reader, which fetches the page and makes a
document of it. No location is sent, so it goes where Reader puts a new
document by default: the Inbox, which is what this plugin syncs. Reader
answers 201, or 200 when it has that URL already.
Returns { ok = true, id, existed }.
]]
function Api:save_url(url)
    local r = self:request("POST", "/api/v3/save/", { url = url, saved_using = Api.SAVED_USING })
    if not r.ok then
        return r
    end
    local doc, bad = self:decode(r)
    if not doc then
        return bad
    end
    if type(doc.id) ~= "string" or doc.id == "" then
        return failure("bad_reply", { status = r.status, error = "Reader saved the link without an id" })
    end
    return { ok = true, id = doc.id, existed = r.status == 200 or nil }
end

-- Changes the fields of a document or highlight (reading_progress,
-- location, tags, notes, seen). tags replaces all tags, so an empty list
-- is sent as [] to clear them.
function Api:update(id, fields)
    local body = {}
    for k, v in pairs(fields) do
        body[k] = v
    end
    if body.tags then
        body.tags = self.codec.array(body.tags)
    end
    local r = self:request("PATCH", "/api/v3/update/" .. Api.escape(id) .. "/", self.codec.object(body))
    if not r.ok then
        return r
    end
    return { ok = true }
end

-- Deletes a document or highlight. One that is already gone counts as
-- deleted, with gone = true.
function Api:delete(id)
    local r = self:request("DELETE", "/api/v3/delete/" .. Api.escape(id) .. "/")
    if not r.ok then
        if r.kind == "gone" then
            return { ok = true, gone = true }
        end
        return r
    end
    return { ok = true }
end

-- Every tag of the account, all pages: { ok = true, tags = { { key, name } } }.
function Api:tags()
    local tags, cursor = {}, nil
    for _ = 1, Api.MAX_TAG_PAGES do
        local r = self:request("GET", "/api/v3/tags/" .. query({ pageCursor = cursor }, { "pageCursor" }))
        if not r.ok then
            return r
        end
        local doc, bad = self:decode(r)
        if not doc then
            return bad
        end
        if type(doc.results) ~= "table" then
            return failure("bad_reply", { status = r.status, error = "Reader's tag list has no results" })
        end
        for _, t in ipairs(doc.results) do
            if type(t) == "table" and type(t.key) == "string" then
                tags[#tags + 1] = { key = t.key, name = type(t.name) == "string" and t.name or t.key }
            end
        end
        if doc.nextPageCursor == nil or doc.nextPageCursor == "" then
            return { ok = true, tags = tags }
        end
        if doc.nextPageCursor == cursor then
            return failure("bad_reply", { error = "Reader's tag list repeats a page" })
        end
        cursor = doc.nextPageCursor
    end
    return failure("bad_reply", { error = "Reader's tag list does not end" })
end

return Api
