local T = require("helper")
local Api = require("koboreadwise.api")
local codec = require("koboreadwise.jsoncodec")

local TOKEN = "SecretToken0123456789abcdefghijklmnopqrstuvwxyzAB"

-- A fake HTTPS client: records every request and plays the scripted
-- answers in order. An answer is { status, body, headers } (2xx is ok) or
-- { kind, error } for a transport failure.
local function fake_https(answers)
    local https = { calls = {} }
    function https.request(req)
        https.calls[#https.calls + 1] = req
        -- The client writes these itself and refuses them in headers.
        for name in pairs(req.headers or {}) do
            assert(not ({ host = true, accept = true, ["content-length"] = true, ["user-agent"] = true })[name:lower()],
                "header " .. name .. " is the client's")
        end
        local a = table.remove(answers, 1)
        assert(a, "no answer scripted for " .. req.method .. " " .. req.url)
        if a.kind then
            return { ok = false, kind = a.kind, error = a.error }
        end
        local r = { status = a.status, headers = a.headers or {}, body = a.body or "" }
        if a.status >= 200 and a.status < 300 then
            r.ok = true
        else
            r.ok = false
            r.kind = "status"
        end
        return r
    end
    return https
end

local function new_api(answers, opts)
    opts = opts or {}
    local https = fake_https(answers)
    local api = assert(Api.new({
        https = https,
        net = "NET",
        token = opts.token or function() return TOKEN end,
        base = opts.base,
        cafile = "/ca.pem",
        wait = opts.wait,
        deadline = 30,
        codec = opts.codec,
    }))
    return api, https
end

local function no_token_in(result)
    for k, v in pairs(result) do
        if type(v) == "string" then
            T.falsy(v:find(TOKEN, 1, true), "the token is in the result field " .. k)
        end
    end
end

T.case("check_token: GET /api/v2/auth/ with the token header, 204 is ok", function()
    local api, https = new_api({ { status = 204 } })
    local r = api:check_token()
    T.same(r, { ok = true })
    local c = https.calls[1]
    T.eq(c.method, "GET")
    T.eq(c.url, "https://readwise.io/api/v2/auth/")
    T.eq(c.headers["Authorization"], "Token " .. TOKEN)
    T.eq(c.accept, "application/json")
    T.eq(c.net, "NET")
    T.eq(c.cafile, "/ca.pem")
    T.eq(c.deadline, 30)
    T.eq(c.body, nil)
    T.truthy(c.max_bytes > 0)
end)

T.case("401 and 403 are kind token, on any call, without the token in the text", function()
    for _, status in ipairs({ 401, 403 }) do
        local api = new_api({ { status = status, body = "bad token " .. TOKEN } })
        local r = api:list({ location = "new" })
        T.eq(r.ok, false)
        T.eq(r.kind, "token")
        T.eq(r.status, status)
        no_token_in(r)
        api = new_api({ { status = status } })
        T.eq(api:update("d1", { seen = true }).kind, "token")
    end
end)

T.case("no token set: kind token and nothing is sent", function()
    for _, tok in ipairs({ "", false }) do
        local api, https = new_api({}, { token = function() return tok or nil end })
        local r = api:check_token()
        T.eq(r.kind, "token")
        T.eq(#https.calls, 0)
    end
end)

T.case("allow: only the host and port of base", function()
    local api = new_api({})
    T.truthy(api:allow({ host = "readwise.io", port = 443, path = "/" }))
    T.falsy(api:allow({ host = "readwise.io", port = 8443, path = "/" }))
    T.falsy(api:allow({ host = "evil.test", port = 443, path = "/" }))
    T.falsy(api:allow({ host = "readwise.io.evil.test", port = 443, path = "/" }))
    local bench, https = new_api({ { status = 204 } }, { base = "https://localhost:8765" })
    T.truthy(bench:allow({ host = "localhost", port = 8765, path = "/" }))
    T.falsy(bench:allow({ host = "localhost", port = 443, path = "/" }))
    T.falsy(bench:allow({ host = "readwise.io", port = 443, path = "/" }))
    bench:check_token()
    T.eq(https.calls[1].url, "https://localhost:8765/api/v2/auth/")
    -- The request hands the same rule to the client.
    T.truthy(https.calls[1].allow({ host = "localhost", port = 8765, path = "/x" }))
    T.falsy(https.calls[1].allow({ host = "readwise.io", port = 443, path = "/x" }))
end)

T.case("Api.new refuses a base that is not https", function()
    for _, base in ipairs({ "http://readwise.io", "readwise.io", "https://user@readwise.io", "https://readwise.io/api", "https://x:99999" }) do
        local api, err = Api.new({ https = fake_https({}), base = base, token = function() return TOKEN end })
        T.eq(api, nil, base)
        T.truthy(err, base)
    end
end)

T.case("list: one page, query values encoded, nulls gone, next cursor", function()
    local body = codec.encode({
        count = 3,
        nextPageCursor = "cur 2",
        results = { { id = "a", title = "A & B", notes = "", tags = codec.object({}) } },
    })
    local api, https = new_api({ { status = 200, body = body } })
    local r = api:list({ location = "new", category = "article", updatedAfter = "2026-12-01T00:00:00+00:00",
        withHtmlContent = false, limit = 100, pageCursor = "abc/def" })
    T.eq(r.ok, true)
    T.eq(r.count, 3)
    T.eq(r.next, "cur 2")
    T.eq(#r.results, 1)
    T.eq(r.results[1].title, "A & B")
    T.eq(https.calls[1].method, "GET")
    T.eq(https.calls[1].url, "https://readwise.io/api/v3/list/?location=new&category=article"
        .. "&updatedAfter=2026-12-01T00%3A00%3A00%2B00%3A00&withHtmlContent=false&limit=100&pageCursor=abc%2Fdef")
end)

T.case("list: last page has no next; id and repeated tag params", function()
    local api, https = new_api({
        { status = 200, body = '{"count":1,"nextPageCursor":null,"results":[]}' },
        { status = 200, body = '{"count":0,"nextPageCursor":"","results":[]}' },
    })
    local r = api:list({ id = "x1" })
    T.eq(r.ok, true)
    T.eq(r.next, nil)
    T.eq(https.calls[1].url, "https://readwise.io/api/v3/list/?id=x1")
    r = api:list({ tag = { "a b", "c" } })
    T.eq(r.next, nil)
    T.eq(https.calls[2].url, "https://readwise.io/api/v3/list/?tag=a%20b&tag=c")
end)

T.case("list: paging with the cursor reads every page", function()
    local api, https = new_api({
        { status = 200, body = '{"count":3,"nextPageCursor":"p2","results":[{"id":"1"},{"id":"2"}]}' },
        { status = 200, body = '{"count":3,"nextPageCursor":null,"results":[{"id":"3"}]}' },
    })
    local ids, cursor = {}, nil
    repeat
        local r = api:list({ location = "new", pageCursor = cursor })
        T.eq(r.ok, true)
        for _, d in ipairs(r.results) do ids[#ids + 1] = d.id end
        cursor = r.next
    until not cursor
    T.same(ids, { "1", "2", "3" })
    T.eq(https.calls[2].url, "https://readwise.io/api/v3/list/?location=new&pageCursor=p2")
end)

T.case("JSON nulls come out as nil at any depth (codec with a null marker)", function()
    local NULL = codec.null
    local fake_codec = {
        null = NULL,
        encode = codec.encode,
        array = codec.array,
        object = codec.object,
        decode = function()
            return {
                count = 1,
                nextPageCursor = NULL,
                results = { { id = "a", parent_id = NULL, notes = NULL, deep = { x = NULL, y = { z = NULL, w = 1 } } } },
            }
        end,
    }
    local api = new_api({ { status = 200, body = "{}" } }, { codec = fake_codec })
    local r = api:list({})
    T.eq(r.ok, true)
    T.eq(r.next, nil)
    local d = r.results[1]
    T.eq(d.parent_id, nil)
    T.eq(d.notes, nil)
    T.eq(d.deep.x, nil)
    T.eq(d.deep.y.z, nil)
    T.eq(d.deep.y.w, 1)
    T.eq(d.notes or "default", "default")
end)

T.case("list: a 2xx that is not the list is bad_reply", function()
    local api = new_api({ { status = 200, body = "<html>" }, { status = 200, body = '{"x":1}' } })
    T.eq(api:list({}).kind, "bad_reply")
    T.eq(api:list({}).kind, "bad_reply")
end)

T.case("create_highlight: POST /api/v3/save/, 201 is created, 200 existed", function()
    local api, https = new_api({
        { status = 201, body = '{"id":"h1","url":"https://read.readwise.io/x"}' },
        { status = 200, body = '{"id":"h1","url":"https://read.readwise.io/x"}' },
    })
    local r = api:create_highlight({ parent_id = "d1", content = "A & <b> passage", notes = "my note", tags = { "t" } })
    T.same(r, { ok = true, id = "h1" })
    local c = https.calls[1]
    T.eq(c.method, "POST")
    T.eq(c.url, "https://readwise.io/api/v3/save/")
    T.eq(c.headers["Content-Type"], "application/json")
    local sent = codec.decode(c.body)
    T.same(sent, { parent_id = "d1", content = "A & <b> passage", notes = "my note", tags = { "t" } })
    r = api:create_highlight({ parent_id = "d1", content = "A & <b> passage" })
    T.same(r, { ok = true, id = "h1", existed = true })
end)

T.case("create_highlight: a blank note is left out, not sent as \"\"", function()
    for _, note in ipairs({ "", "   \n ", false }) do
        local api, https = new_api({ { status = 201, body = '{"id":"h"}' } })
        api:create_highlight({ parent_id = "d", content = "p", notes = note or nil })
        local body = https.calls[1].body
        T.falsy(body:find('"notes"', 1, true), body)
    end
end)

T.case("create_highlight: 400 is rejected with Reader's text, 404 is gone", function()
    local long = '{"content": ["Not found in the document."], "pad": "' .. string.rep("x", 1000) .. '"}'
    local api = new_api({ { status = 400, body = long }, { status = 404, body = "nope" } })
    local r = api:create_highlight({ parent_id = "d", content = "p" })
    T.eq(r.ok, false)
    T.eq(r.kind, "rejected")
    T.eq(r.status, 400)
    T.truthy(r.error:find("Not found in the document", 1, true))
    T.truthy(#r.error <= Api.ERROR_CHARS + 3, "the error is shortened")
    r = api:create_highlight({ parent_id = "d", content = "p" })
    T.eq(r.kind, "gone")
end)

T.case("create_highlight: a 2xx without an id is bad_reply", function()
    local api = new_api({ { status = 201, body = '{"url":"x"}' } })
    T.eq(api:create_highlight({ parent_id = "d", content = "p" }).kind, "bad_reply")
end)

T.case("save_url: POST /api/v3/save/ with the URL and where it was saved from; 201 new, 200 already there", function()
    local api, https = new_api({
        { status = 201, body = '{"id":"d9","url":"https://read.readwise.io/read/d9"}' },
        { status = 200, body = '{"id":"d9","url":"https://read.readwise.io/read/d9"}' },
        { status = 400, body = '{"url":["Enter a valid URL."]}' },
        { status = 201, body = '{"url":"x"}' },
    })
    T.same(api:save_url("https://example.org/a?b=1&c=2"), { ok = true, id = "d9" })
    local c = https.calls[1]
    T.eq(c.method, "POST")
    T.eq(c.url, "https://readwise.io/api/v3/save/")
    T.same(codec.decode(c.body), { url = "https://example.org/a?b=1&c=2", saved_using = "KOReader" })
    T.same(api:save_url("https://example.org/a?b=1&c=2"), { ok = true, id = "d9", existed = true })
    local r = api:save_url("nonsense")
    T.eq(r.kind, "rejected")
    T.truthy(r.error:find("Enter a valid URL", 1, true))
    T.eq(api:save_url("https://example.org/x").kind, "bad_reply")
end)

T.case("Api.passage sends the text as it is (see the evidence in api.lua)", function()
    T.eq(Api.passage("Q&A <b> \"x\""), "Q&A <b> \"x\"")
end)

T.case("update: PATCH with the fields, id escaped, empty tags sent as []", function()
    local api, https = new_api({ { status = 200, body = '{"id":"d 1"}' }, { status = 200, body = "{}" } })
    local r = api:update("d 1", { reading_progress = 0.25, location = "archive", notes = "n", seen = true })
    T.same(r, { ok = true })
    T.eq(https.calls[1].method, "PATCH")
    T.eq(https.calls[1].url, "https://readwise.io/api/v3/update/d%201/")
    T.same(codec.decode(https.calls[1].body), { reading_progress = 0.25, location = "archive", notes = "n", seen = true })
    api:update("d2", { tags = {} })
    T.eq(https.calls[2].body, '{"tags":[]}')
end)

T.case("update: 404 is gone, 400 and any other 4xx is rejected, 500 is status", function()
    local api = new_api({ { status = 404 }, { status = 400, body = "bad key" }, { status = 422, body = "no" },
        { status = 500, body = "oops" } })
    T.eq(api:update("x", { notes = "" }).kind, "gone")
    local r = api:update("x", { notes = "" })
    T.eq(r.kind, "rejected")
    T.eq(r.error, "bad key")
    r = api:update("x", { notes = "" })
    T.eq(r.kind, "rejected")
    T.eq(r.status, 422)
    r = api:update("x", { notes = "" })
    T.eq(r.kind, "status")
    T.eq(r.status, 500)
end)

T.case("delete: 204 is ok, 404 is ok with gone, 500 fails", function()
    local api, https = new_api({ { status = 204 }, { status = 404 }, { status = 500 } })
    T.same(api:delete("h1"), { ok = true })
    T.eq(https.calls[1].method, "DELETE")
    T.eq(https.calls[1].url, "https://readwise.io/api/v3/delete/h1/")
    T.same(api:delete("h1"), { ok = true, gone = true })
    T.eq(api:delete("h1").ok, false)
end)

T.case("tags: every page, { key, name }", function()
    local api, https = new_api({
        { status = 200, body = '{"count":3,"nextPageCursor":"n2","results":[{"key":"a","name":"A"},{"key":"b","name":null}]}' },
        { status = 200, body = '{"count":3,"nextPageCursor":null,"results":[{"key":"c","name":"C"}]}' },
    })
    local r = api:tags()
    T.same(r, { ok = true, tags = { { key = "a", name = "A" }, { key = "b", name = "b" }, { key = "c", name = "C" } } })
    T.eq(https.calls[1].url, "https://readwise.io/api/v3/tags/")
    T.eq(https.calls[2].url, "https://readwise.io/api/v3/tags/?pageCursor=n2")
end)

T.case("tags: a failed page fails the whole list; a repeating cursor is bad_reply", function()
    local api = new_api({
        { status = 200, body = '{"nextPageCursor":"n2","results":[{"key":"a","name":"A"}]}' },
        { kind = "timeout", error = "timed out" },
    })
    local r = api:tags()
    T.eq(r.ok, false)
    T.eq(r.kind, "timeout")
    api = new_api({
        { status = 200, body = '{"nextPageCursor":"n2","results":[]}' },
        { status = 200, body = '{"nextPageCursor":"n2","results":[]}' },
    })
    T.eq(api:tags().kind, "bad_reply")
end)

T.case("429: waits Retry-After and tries again", function()
    local waited = {}
    local api, https = new_api({
        { status = 429, headers = { ["retry-after"] = "7" } },
        { status = 204 },
    }, { wait = function(s) waited[#waited + 1] = s return true end })
    T.same(api:check_token(), { ok = true })
    T.same(waited, { 7 })
    T.eq(#https.calls, 2)
end)

T.case("429: default 60 s, never more than 300", function()
    T.eq(Api.retry_after({}), 60)
    T.eq(Api.retry_after(nil), 60)
    T.eq(Api.retry_after({ ["retry-after"] = "Wed, 21 Oct 2026 07:28:00 GMT" }), 60)
    T.eq(Api.retry_after({ ["retry-after"] = "-5" }), 60)
    T.eq(Api.retry_after({ ["retry-after"] = "86400" }), 300)
    T.eq(Api.retry_after({ ["retry-after"] = "0" }), 0)
end)

T.case("429: at most 3 tries again, then rate_limited", function()
    local waits = 0
    local api, https = new_api({
        { status = 429 }, { status = 429 }, { status = 429 }, { status = 429 },
    }, { wait = function() waits = waits + 1 return true end })
    local r = api:create_highlight({ parent_id = "d", content = "p" })
    T.eq(r.ok, false)
    T.eq(r.kind, "rate_limited")
    T.eq(waits, 3)
    T.eq(#https.calls, 4)
end)

T.case("429: wait returning false is cancelled, nothing more is sent", function()
    local api, https = new_api({ { status = 429 }, { status = 204 } }, { wait = function() return false end })
    local r = api:check_token()
    T.eq(r.kind, "cancelled")
    T.eq(#https.calls, 1)
end)

T.case("transport failures keep their kind, with the token cut out of the text", function()
    for _, kind in ipairs({ "resolve", "connect", "timeout", "tls", "cert", "hostname", "lost", "bad_reply", "too_large" }) do
        local api = new_api({ { kind = kind, error = "failed sending Token " .. TOKEN .. " oops" } })
        local r = api:list({})
        T.eq(r.ok, false)
        T.eq(r.kind, kind)
        T.truthy(r.error:find("[token]", 1, true))
        no_token_in(r)
    end
end)

T.case("the token is never in an error text, whatever Reader echoes", function()
    local echo = "you sent " .. TOKEN .. " and " .. TOKEN
    local answers = {}
    for _, status in ipairs({ 400, 404, 500, 401, 429 }) do
        answers[#answers + 1] = { status = status, body = echo }
    end
    local api = new_api(answers)
    for _ = 1, #answers do
        local r = api:create_highlight({ parent_id = "d", content = "p" })
        T.eq(r.ok, false)
        no_token_in(r)
    end
end)

T.case("Api.highlight: a highlight document as { id, parent_id, text, note, offset, updated_at }", function()
    local h = Api.highlight({ id = "h1", parent_id = "d1", category = "highlight", content = "The passage",
        notes = "n", highlight_offset = 120, updated_at = "2026-12-18T10:00:00+00:00", title = "other" })
    T.same(h, { id = "h1", parent_id = "d1", text = "The passage", note = "n", offset = 120,
        updated_at = "2026-12-18T10:00:00+00:00" })
    h = Api.highlight({ id = "h2", parent_id = "d1", content = "Only the passage" })
    T.eq(h.text, "Only the passage")
    T.eq(h.note, "")
    T.eq(h.offset, nil)
    -- The passage is in content and nowhere else.
    T.eq(Api.highlight({ id = "h3", parent_id = "d1", content = "", title = "A title" }).text, nil)
    T.eq(Api.highlight({ id = "h4" }).text, nil)
end)
