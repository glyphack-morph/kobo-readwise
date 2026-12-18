--[[
Not a scenario: the helpers the epub, kodoc and placement scenarios share.
  local L = dofile(B.bench .. "/scenarios/lib_epubs.lua")(B)

L.api()            the plugin's API client pointed at the stand-in
L.build(id, path)  asks the stand-in for document `id` with its HTML,
                   fetches its pictures over HTTPS and writes the EPUB with
                   the real Epub.build and Epub.koreader_zip(); returns
                   { doc, result, path }
L.build_all(dir)   the same for the three fixture articles
L.highlights()     the stand-in's highlights through the API, by id
L.vis(s)           invisible and non ASCII characters as \u{XXXX}
L.utf8_len(s)      characters of a UTF-8 string
L.plain_texts()    each document's plain_text from the stand-in, by id
]]
return function(B)
    local L = {}
    local Api = require("koboreadwise.api")
    local Https = require("koboreadwise.https")
    local Epub = require("koboreadwise.epub")

    L.ARTICLES = { "doc_small_tools", "doc_cafe", "doc_canal" }

    local function net()
        return { socket = require("socket"), ssl = require("ssl") }
    end

    function L.api()
        local api = assert(Api.new{
            base = B.server,
            cafile = B.cafile,
            net = net(),
            token = function() return B.token end,
        })
        return api
    end

    function L.fetch(url, max_bytes)
        return Https.get{
            net = net(),
            url = url,
            allow = function() return true end,
            max_bytes = max_bytes,
            cafile = B.cafile,
        }
    end

    function L.build(id, path)
        local r = L.api():list({ id = id, withHtmlContent = true })
        B.check(r.ok and r.results[1], "the stand-in gave " .. id .. ": " .. tostring(r.error))
        local doc = r.results[1]
        local fetched = {}
        local result = Epub.build{
            html = doc.html_content,
            id = doc.id,
            title = doc.title,
            author = doc.author,
            source_url = doc.source_url,
            site_name = doc.site_name,
            language = doc.language,
            published_date = doc.published_date,
            image_url = doc.image_url,
            out_path = path,
            fetch = function(url, max)
                fetched[#fetched + 1] = url
                return L.fetch(url, max)
            end,
            zip = assert(Epub.koreader_zip()),
            fs = { rename = os.rename, remove = os.remove },
        }
        B.check(result.ok, "Epub.build " .. id .. ": " .. tostring(result.error))
        return { doc = doc, result = result, path = path, fetched = fetched }
    end

    function L.build_all(dir)
        local out = {}
        for _, id in ipairs(L.ARTICLES) do
            out[id] = L.build(id, dir .. "/" .. id .. ".epub")
        end
        return out
    end

    function L.highlights()
        local r = L.api():list({ category = "highlight" })
        B.check(r.ok, "listing highlights: " .. tostring(r.error))
        local out = {}
        for _, d in ipairs(r.results) do
            out[d.id] = Api.highlight(d)
        end
        return out
    end

    function L.plain_texts()
        local out = {}
        for _, d in ipairs(B.server_state().documents) do
            out[d.id] = d.plain_text
        end
        return out
    end

    function L.utf8_len(s)
        local _, n = s:gsub("[^\128-\191]", "")
        return n
    end

    function L.vis(s)
        if type(s) ~= "string" then return s end
        return (s:gsub("[%z\1-\127\194-\244][\128-\191]*", function(ch)
            local b = ch:byte()
            if #ch == 1 then
                if b < 32 or b == 127 then return string.format("\\u{%04X}", b) end
                return ch
            end
            local cp
            if #ch == 2 then cp = (b % 32) * 64 + ch:byte(2) % 64
            elseif #ch == 3 then cp = (b % 16) * 4096 + (ch:byte(2) % 64) * 64 + ch:byte(3) % 64
            else cp = (b % 8) * 262144 + (ch:byte(2) % 64) * 4096 + (ch:byte(3) % 64) * 64 + ch:byte(4) % 64 end
            return string.format("\\u{%04X}", cp)
        end))
    end

    return L
end
