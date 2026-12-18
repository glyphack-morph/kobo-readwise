--[[
Facts about KOReader v2026.07.1 that the plugin relies on, observed in the
real program. Needs nothing from the plugin. Builds its own EPUB from the
fixtures with KOReader's own zip writer (fact g), then checks a to i.
Each section records what it saw under facts.<letter>_...; a section that
throws is recorded as facts.<section>_error and makes the run fail.

  bench/run.sh bench/scenarios/facts.lua
]]
-- bench: timeout=240
local B = ...
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local util = require("util")

local errors = {}
local function section(name, fn)
    local ok, err = pcall(fn)
    if not ok then
        local msg = type(err) == "table" and err.message or tostring(err)
        B.fact(name .. "_error", msg .. "\n" .. debug.traceback())
        table.insert(errors, name)
        B.log("section " .. name .. " FAILED: " .. msg)
    else
        B.log("section " .. name .. " done")
    end
end

-- Shows invisible and non ASCII characters as \u{XXXX}, so facts can be read.
local function vis(s)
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

-------------------------------------------------------------------------------
-- g. Writing an EPUB from Lua with ffi/archiver
-------------------------------------------------------------------------------

local pictures = {}   -- name -> PNG bytes
local function picture(name)
    if pictures[name] ~= nil then return pictures[name] end
    local ok, data = pcall(function()
        local Blitbuffer = require("ffi/blitbuffer")
        local w, h = name:match("(%d+)x(%d+)")
        w, h = math.floor((tonumber(w) or 320) / 4), math.floor((tonumber(h) or 200) / 4)
        local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        bb:fill(Blitbuffer.ColorRGB32(90, 140, 200, 255))
        local tmp = B.out .. "/pic.png"
        bb:writePNG(tmp)
        bb:free()
        local s = B.read_file(tmp)
        os.remove(tmp)
        return s
    end)
    pictures[name] = ok and data or false
    if not ok then B.log("picture generation failed: " .. tostring(data)) end
    return pictures[name]
end

-- Reader HTML (fixture) to an XHTML chapter body: pictures to local files.
local function chapter_from_fixture(file, opts)
    local html = B.read_file(B.fixtures .. "/articles/" .. file)
    html = html:gsub("{BASE}/img/([%w%-_]+%.png)", function(name)
        picture(name)
        return "images/" .. name
    end)
    if opts and opts.clean then
        -- the long article has HTML-only syntax; make it XML
        html = html:gsub("<img([^>]-)%s*/?>", "<img%1/>"):gsub("<br>", "<br/>")
        html = html:gsub("&nbsp;", "&#160;"):gsub("&hellip;", "&#8230;"):gsub("&rsquo;", "&#8217;")
    end
    if opts and opts.ids then
        for from, to in pairs(opts.ids) do html = html:gsub(from, to, 1) end
    end
    return html
end

local function xhtml(title, body)
    return '<?xml version="1.0" encoding="utf-8"?>\n<!DOCTYPE html>\n'
        .. '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="en">\n'
        .. "<head><meta charset=\"utf-8\"/><title>" .. title .. "</title></head>\n<body>\n"
        .. body .. "\n</body>\n</html>\n"
end

local function build_epub(path, book)
    local Archiver = require("ffi/archiver")
    local w = Archiver.Writer:new{}
    assert(w:open(path, "epub"), "Writer:open failed: " .. tostring(w.err))
    local mtime = os.time()
    -- mimetype first and stored (not compressed), then everything deflated
    assert(w:setZipCompression("store"))
    assert(w:addFileFromMemory("mimetype", "application/epub+zip", mtime))
    assert(w:setZipCompression("deflate"))
    assert(w:addFileFromMemory("META-INF/container.xml", [[<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
]], mtime))
    local manifest, spine, navpoints, navlis = {}, {}, {}, {}
    for i, ch in ipairs(book.chapters) do
        local file = ch.id .. ".xhtml"
        assert(w:addFileFromMemory("OEBPS/" .. file, ch.raw or xhtml(ch.title, ch.body), mtime))
        table.insert(manifest, string.format('<item id="%s" href="%s" media-type="application/xhtml+xml"/>', ch.id, file))
        table.insert(spine, string.format('<itemref idref="%s"/>', ch.id))
        table.insert(navpoints, string.format('<navPoint id="np%d" playOrder="%d"><navLabel><text>%s</text></navLabel><content src="%s"/></navPoint>', i, i, ch.title, file))
        table.insert(navlis, string.format('<li><a href="%s">%s</a></li>', file, ch.title))
    end
    for name, data in pairs(pictures) do
        if data then
            assert(w:addFileFromMemory("OEBPS/images/" .. name, data, mtime))
            table.insert(manifest, string.format('<item id="img-%s" href="images/%s" media-type="image/png"/>', name:gsub("%W", "-"), name))
        end
    end
    assert(w:addFileFromMemory("OEBPS/nav.xhtml", xhtml("Contents",
        '<nav epub:type="toc" id="toc"><ol>' .. table.concat(navlis) .. "</ol></nav>"), mtime))
    assert(w:addFileFromMemory("OEBPS/toc.ncx", [[<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head><meta name="dtb:uid" content="]]
        .. book.id .. [["/></head><docTitle><text>]] .. book.title .. [[</text></docTitle><navMap>]]
        .. table.concat(navpoints) .. "</navMap></ncx>\n", mtime))
    assert(w:addFileFromMemory("OEBPS/content.opf", [[<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">]] .. book.id .. [[</dc:identifier>
    <dc:title>]] .. book.title .. [[</dc:title>
    <dc:creator>Bench</dc:creator>
    <dc:language>en</dc:language>
    <meta property="dcterms:modified">2026-12-18T00:00:00Z</meta>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    ]] .. table.concat(manifest, "\n    ") .. [[

  </manifest>
  <spine toc="ncx">]] .. table.concat(spine) .. [[</spine>
</package>
]], mtime))
    w:close()
end

local BOOK = B.docs .. "/facts.epub"
local function the_book(id, title)
    return {
        id = id, title = title,
        chapters = {
            { id = "c1", title = "The Craft of Small Tools", body = chapter_from_fixture("small-tools.html",
                { ids = { ["<h2>Start with"] = '<h2 id="sec-boring">Start with',
                          ["<p>So the defaults"] = '<p id="p-defaults">So the defaults' } }) },
            { id = "c2", title = "Notes from a Café in Lyon", body = chapter_from_fixture("cafe-lyon.html")
                .. '\n<p>See <a href="c1.xhtml#sec-boring">Back to the boring part</a>.</p>' },
            { id = "c3", title = "A Walk Along the Old Canal", body = chapter_from_fixture("old-canal.html", { clean = true }) },
            -- HTML-only syntax kept as is: unclosed void tags and HTML named entities
            { id = "c4", title = "Raw HTML", raw = '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Raw HTML</title></head><body>'
                .. '<h2 id="raw">Raw HTML</h2><p>Line one<br>line two&nbsp;with&hellip; an <img src="images/pipes-600x300.png" alt="x"> picture &amp; an &rsquo;entity&rsquo;.</p>'
                .. '<p>Closing paragraph of the raw chapter.</p></body></html>' },
        },
    }
end

section("g_zip", function()
    build_epub(BOOK, the_book("urn:bench:facts:1", "Bench Facts"))
    local data = B.read_file(BOOK)
    local function u16(o) return data:byte(o + 1) + data:byte(o + 2) * 256 end
    B.fact("g_zip_writer", "require('ffi/archiver').Writer: w = Writer:new{}; w:open(path, 'epub'); "
        .. "w:setZipCompression('store'); w:addFileFromMemory('mimetype', 'application/epub+zip', mtime); "
        .. "w:setZipCompression('deflate'); w:addFileFromMemory(name, content, mtime) ...; w:close()")
    B.fact("g_first_entry", {
        signature_ok = data:sub(1, 4) == "PK\3\4",
        compression_method = u16(8),          -- 0 = stored
        name = data:sub(31, 30 + u16(26)),
        extra_field_length = u16(28),
        bytes_30_to_58 = data:sub(31, 58),
        file_size = #data,
    })
    B.check(u16(8) == 0 and data:sub(31, 38) == "mimetype", "mimetype first and stored")
end)

-------------------------------------------------------------------------------
-- Open the book. a, b, i while it is open.
-------------------------------------------------------------------------------

local ui
section("open", function()
    ui = B.open(BOOK)
    local d = ui.document
    B.fact("open", {
        pages = d:getPageCount(),
        provider = d.provider,
        cre_dom_version = ui.doc_settings:readSetting("cre_dom_version"),
        latest_dom_version = d:getLatestDomVersion(),
        dom_version_with_normalized_xpointers = d:getDomVersionWithNormalizedXPointers(),
        toc = (function()
            local t = {}
            for _, e in ipairs(ui.toc.toc or {}) do table.insert(t, { title = e.title, page = e.page, xpointer = e.xpointer }) end
            return t
        end)(),
        koreader_version = require("version"):getCurrentRevision(),
    })
    B.screenshot("facts-open")
end)

local hits = {}
section("a_find", function()
    local d = ui.document
    local function all(pattern, ci, flags, regex)
        local r = d:findAllText(pattern, ci or false, 2, 50, regex or false, flags or 0)
        local out = { n = r and #r or 0 }
        if r and r[1] then
            out.first = { start = r[1].start, ["end"] = r[1]["end"], matched_text = vis(r[1].matched_text) }
            if #r > 1 then out.second = { start = r[2].start, ["end"] = r[2]["end"] } end
        end
        return out, r
    end
    local cases = {
        { "in_paragraph", "A small tool does one thing, and it does that thing where you already are." },
        { "across_inline_tags", "as Doug McIlroy put it, is to write programs that work together" },
        { "across_paragraphs_space", "and then nobody reads the manual. So the defaults matter" },
        { "across_paragraphs_newline", "and then nobody reads the manual.\nSo the defaults matter" },
        { "double_space", "A small  tool does one thing" },
        { "case_differs", "a SMALL TOOL does one thing" },
        { "curly_quotes_typed_straight", "said 'tourist' in every language" },
        { "curly_quotes_exact", "said ‘tourist’ in every language" },
        { "nbsp_typed_as_space", "Mme Benoît, has run the place for 31 years" },
        { "soft_hyphen_word_typed_without", "put it in a spreadsheet" },
        { "code_entities", "std::vector<T>" },
        { "repeated_sentence", "Measure before you cut." },
        { "accented_typed_plain", "The naive question" },
    }
    local flagsets = { { "flags_0", 0 }, { "flags_0x01_across_nodes", 0x01 }, { "flags_0xFF_ui_default", 0xFF },
                       { "flags_0x1FF", 0x1FF } }
    local table_out = {}
    for _, c in ipairs(cases) do
        local row = {}
        for _, f in ipairs(flagsets) do
            local out, r = all(c[2], false, f[2])
            row[f[1]] = out
            if f[2] == 0xFF and r and r[1] then hits[c[1]] = r end
        end
        row.case_insensitive_flags_0xFF = all(c[2], true, 0xFF).n
        table_out[c[1]] = row
    end
    B.fact("a_findAllText_matrix", table_out)
    -- one full hit, every field
    local r = d:findAllText("Doug McIlroy put it, is to write programs", false, 3, 5, false, 0xFF)
    B.fact("a_findAllText_hit_example", r and r[1])
    B.fact("a_findAllText_regex", all("Measure before (you|we) cut\\.", false, 0x01, true))
    local r1, n1 = d:findText("Measure before you cut.", -1, 0, false, 1, false, 50, 0xFF)
    B.fact("a_findText_from_start", { result = r1, words_found = n1 })
    local r2, n2 = d:findText("is to write programs", -1, 0, false, 1, false, 50, 0)
    local r3, n3 = d:findText("is to write programs", -1, 0, false, 1, false, 50, 0x01)
    B.fact("a_findText_across_tags", { flags_0 = { result = r2, n = n2 }, flags_1 = { result = r3, n = n3 } })
    -- is the end xpointer exclusive? text between start and end of a hit
    local h = hits.in_paragraph and hits.in_paragraph[1]
    if h then
        B.fact("a_text_of_hit_in_paragraph", vis(d:getTextFromXPointers(h.start, h["end"])))
    end
end)

section("b_text", function()
    local d = ui.document
    local out = {}
    local function txt(name, pattern, flags)
        local r = d:findAllText(pattern, false, 0, 5, false, flags or 0xFF)
        if not (r and r[1]) then out[name] = "pattern not found: " .. pattern return end
        local raw = d:getTextFromXPointers(r[1].start, r[1]["end"])
        out[name] = { raw = vis(raw), cleaned_as_saved_by_KOReader = vis(util.cleanupSelectedText(raw)),
                      start = r[1].start, ["end"] = r[1]["end"] }
    end
    -- Spans over element boundaries: start of one hit to the end of another.
    local function span(name, first, last)
        local r1 = d:findAllText(first, false, 0, 5, false, 0xFF)
        local r2 = d:findAllText(last, false, 0, 5, false, 0xFF)
        if not (r1 and r1[1] and r2 and r2[1]) then out[name] = "pattern not found" return end
        local raw = d:getTextFromXPointers(r1[1].start, r2[1]["end"])
        out[name] = { raw = vis(raw), cleaned_as_saved_by_KOReader = vis(util.cleanupSelectedText(raw)),
                      start = r1[1].start, ["end"] = r2[1]["end"] }
    end
    span("two_paragraphs", "and then nobody reads the manual.", "So the defaults matter")
    span("heading_then_paragraph", "Start with the boring part", "Measure before you cut. Most")
    span("list_items", "Make it work.", "Make it right.")
    span("pre_block_lines", "for f in", "wc -l")
    span("paragraph_into_blockquote", "Output that is pretty", "Perfection is achieved")
    -- the chapter written with HTML-only syntax (<br>, unclosed <img>, &nbsp; &hellip; &rsquo;)
    span("raw_html_chapter", "Line one", "Closing paragraph of the raw chapter.")
    txt("nbsp", "Mme Benoît, has run the place for 31 years")
    txt("soft_hyphen", "put it in a spreadsheet")
    txt("curly_quotes", "said 'tourist' in every language")
    txt("non_breaking_hyphen", "the Wi-Fi password")
    txt("entities_in_code", "std::vector<T>")
    -- the same span through getTextFromPositions-like helper for the selection path
    B.fact("b_getTextFromXPointers", out)
end)

section("i_ids", function()
    local d = ui.document
    local out = {}
    local function try(id)
        local ok_n, n = pcall(d.getNormalizedXPointer, d, id)
        local ok_i, i = pcall(d.isXPointerInDocument, d, id)
        local ok_p, p = pcall(d.getPageFromXPointer, d, id)
        out[id] = { getNormalizedXPointer = ok_n and n or ("error: " .. tostring(n)),
                    isXPointerInDocument = ok_i and i or ("error: " .. tostring(i)),
                    getPageFromXPointer = ok_p and p or ("error: " .. tostring(p)) }
    end
    for _, id in ipairs({ "#sec-boring", "#p-defaults", "#raw", "#c1.xhtml#sec-boring", "#missing-id",
                          "#_doc_fragment_0_sec-boring", "#_doc_fragment_0_ sec-boring", "#_doc_fragment_3_raw",
                          "#_doc_fragment_0", "#_doc_fragment_1" }) do
        try(id)
    end
    -- An internal link (c2 links to c1.xhtml#sec-boring): what KOReader sees as its target.
    local rl = d:findAllText("Back to the boring part", false, 0, 1, false, 0xFF)
    if rl and rl[1] then
        local pn = d:getPageFromXPointer(rl[1].start)
        ui:handleEvent(Event:new("GotoPage", pn))
        B.sleep(0.3)
        local internal = {}
        for _, l in ipairs(d:getPageLinks() or {}) do
            if not l.uri or l.uri == "" then table.insert(internal, l) end
        end
        out.internal_links_on_page = internal
        for _, l in ipairs(internal) do if l.section then try(l.section) end end
        ui:handleEvent(Event:new("GotoPage", 1))
        B.sleep(0.2)
    end
    -- How the id is stored in crengine's DOM: the HTML of the heading's node.
    local r = d:findAllText("Start with the boring part", false, 0, 1, false, 0xFF)
    if r and r[1] then
        local ok, html = pcall(d.getHTMLFromXPointer, d, r[1].start, 0x1001, true)
        out.heading_html = ok and html or ("error: " .. tostring(html))
        out.heading_xpointer = r[1].start
    end
    local ok, html = pcall(d.getHTMLFromXPointer, d, "/body/DocFragment[1]", 0x1001)
    out.docfragment_1_html_start = ok and type(html) == "string" and html:sub(1, 300) or tostring(html)
    -- Links: what a link to an id inside the book looks like to KOReader
    local okl, links = pcall(function() return d:getPageLinks() end)
    out.page_links_sample_external = okl and links and links[1] or nil
    B.fact("i_element_ids", out)
end)

-------------------------------------------------------------------------------
-- c. Adding a highlight from code
-------------------------------------------------------------------------------

local hl_pos0, hl_pos1, hl_text
section("c_add_highlight", function()
    local d = ui.document
    local r = hits.in_paragraph or d:findAllText("A small tool does one thing, and it does that thing where you already are.", false, 0, 5, false, 0xFF)
    B.check(r and r[1], "found the passage")
    hl_pos0, hl_pos1 = r[1].start, r[1]["end"]
    hl_text = util.cleanupSelectedText(d:getTextFromXPointers(hl_pos0, hl_pos1))
    local item = {
        page = hl_pos0, pos0 = hl_pos0, pos1 = hl_pos1,
        text = hl_text, note = "Core idea", drawer = "lighten", color = "yellow",
        chapter = ui.toc:getTocTitleByPage(hl_pos0),
        rw_id = "x",
    }
    local index = ui.annotation:addItem(item)
    ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = 1, index_modified = index }))
    UIManager:setDirty(ui.dialog, "ui")
    B.sleep(0.3)
    -- across inline tags, too
    local r2 = hits.across_inline_tags
    if r2 and r2[1] then
        local item2 = { page = r2[1].start, pos0 = r2[1].start, pos1 = r2[1]["end"],
            text = util.cleanupSelectedText(d:getTextFromXPointers(r2[1].start, r2[1]["end"])),
            drawer = "lighten", color = "green", chapter = ui.toc:getTocTitleByPage(r2[1].start), rw_id = "y" }
        local i2 = ui.annotation:addItem(item2)
        ui:handleEvent(Event:new("AnnotationsModified", { item2, nb_highlights_added = 1, index_modified = i2 }))
    end
    -- and spanning two paragraphs
    -- (no single search hit spans two paragraphs, see a: built from two hits)
    local ra = d:findAllText("and then nobody reads the manual.", false, 0, 1, false, 0xFF)
    local rb = d:findAllText("So the defaults matter more than the options.", false, 0, 1, false, 0xFF)
    if ra and ra[1] and rb and rb[1] then
        local p0, p1 = ra[1].start, rb[1]["end"]
        local item3 = { page = p0, pos0 = p0, pos1 = p1,
            text = util.cleanupSelectedText(d:getTextFromXPointers(p0, p1)),
            note = "two paragraphs", drawer = "underscore", color = "red", chapter = ui.toc:getTocTitleByPage(p0), rw_id = "z" }
        local i3 = ui.annotation:addItem(item3)
        ui:handleEvent(Event:new("AnnotationsModified", { item3, nb_highlights_added = 1, index_modified = i3 }))
    end
    UIManager:setDirty(ui.dialog, "ui")
    B.sleep(0.3)
    local a = ui.annotation.annotations
    B.fact("c_after_addItem", { count = #a, first = a[1], last = a[#a] })
    B.screenshot("facts-c-highlights")
    local z = a[#a]
    local z_end_page = z and z.rw_id == "z" and d:getPageFromXPointer(z.pos1)
    B.fact("c_two_paragraph_highlight_pages", { start_page = z and z.pageno, end_page = z_end_page })
    if z_end_page and z_end_page ~= 1 then
        ui:handleEvent(Event:new("GotoPage", z_end_page))
        B.sleep(0.3)
        B.screenshot("facts-c-two-paragraphs")
        ui:handleEvent(Event:new("GotoPage", 1))
        B.sleep(0.2)
    end
end)

section("c_close_and_reopen", function()
    B.close()
    local data = B.sidecar_data(BOOK)
    local saved = {}
    for _, it in ipairs(data.annotations or {}) do
        table.insert(saved, { rw_id = it.rw_id, text = vis(it.text), note = it.note, pageno = it.pageno,
                              pos0 = it.pos0, pos1 = it.pos1, chapter = it.chapter, datetime = it.datetime,
                              datetime_updated = it.datetime_updated, drawer = it.drawer, color = it.color })
    end
    B.fact("c_sidecar_after_close", { file = B.sidecar_file(BOOK), annotations = saved })
    ui = B.open(BOOK)
    local back = {}
    for _, it in ipairs(ui.annotation.annotations) do table.insert(back, it.rw_id or "<none>") end
    B.fact("c_rw_ids_after_reopen", back)
end)

section("c_edit_note_through_koreader", function()
    local a = ui.annotation.annotations
    local index
    for i, it in ipairs(a) do if it.rw_id == "x" then index = i end end
    B.check(index, "highlight x is there")
    local before = { note = a[index].note, datetime_updated = a[index].datetime_updated }
    local modified_events = 0
    local orig = ui.annotation.onAnnotationsModified
    ui.annotation.onAnnotationsModified = function(self, items)
        modified_events = modified_events + 1
        return orig(self, items)
    end
    -- The path of "Edit note" in the highlight dialog: an InputDialog whose Save writes annotation.note.
    ui.highlight:editNote(index)
    B.sleep(0.3)
    local top = UIManager._window_stack[#UIManager._window_stack].widget
    B.check(top and top._input_widget, "the note editor is open")
    top._input_widget:setText("Core idea, edited on the device")
    local save
    for _, row in ipairs(top.button_table.buttons_layout) do
        for _, btn in ipairs(row) do if btn.text == "Save" then save = btn end end
    end
    B.check(save, "found the Save button")
    save.callback()
    B.sleep(0.3)
    ui.annotation.onAnnotationsModified = orig
    local after = { note = a[index].note, datetime_updated = a[index].datetime_updated, rw_id = a[index].rw_id }
    -- empty note through the same path removes the note (type changes to highlight)
    B.fact("c_edit_note", { before = before, after = after, AnnotationsModified_events_fired = modified_events })
    B.close()
    local data = B.sidecar_data(BOOK)
    for _, it in ipairs(data.annotations or {}) do
        if it.rw_id == "x" then
            B.fact("c_sidecar_after_note_edit", { rw_id = it.rw_id, note = it.note, datetime_updated = it.datetime_updated })
        end
    end
end)

-------------------------------------------------------------------------------
-- d. Highlights written into the sidecar of a closed book
-------------------------------------------------------------------------------

local function find_xps(pattern)
    -- xpointers are taken from the open book (same structure in every copy)
    local r = ui.document:findAllText(pattern, false, 0, 5, false, 0xFF)
    return r and r[1] and r[1].start, r and r[1] and r[1]["end"]
end

local d_xp = {}
section("d_prepare", function()
    ui = B.open(BOOK)
    d_xp.p0, d_xp.p1 = find_xps("The best small tools are the ones you forget you are using.")
    d_xp.c0, d_xp.c1 = find_xps("When I left, she wrote something in the notebook.")
    d_xp.expected_page_p = ui.document:getPageFromXPointer(d_xp.p0)
    d_xp.expected_page_c = ui.document:getPageFromXPointer(d_xp.c0)
    d_xp.text_p = util.cleanupSelectedText(ui.document:getTextFromXPointers(d_xp.p0, d_xp.p1))
    d_xp.text_c = util.cleanupSelectedText(ui.document:getTextFromXPointers(d_xp.c0, d_xp.c1))
    B.close()
    B.fact("d_xpointers", d_xp)
end)

local function ext_item(p0, p1, text, rw_id)
    return { page = p0, pos0 = p0, pos1 = p1, text = text, note = "written while closed",
             drawer = "lighten", color = "yellow", chapter = "written by the bench",
             datetime = os.date("%Y-%m-%d %H:%M:%S"), pageno = 999, rw_id = rw_id }
end

local function report_open(path, label, expected_page, rw_id)
    local r = {}
    ui = B.open(path)
    r.cre_dom_version = ui.doc_settings:readSetting("cre_dom_version")
    r.annotations = #ui.annotation.annotations
    for _, it in ipairs(ui.annotation.annotations) do
        if it.rw_id == rw_id then
            r.pageno = it.pageno
            r.expected_page = expected_page
            r.text_at_xpointers = vis(util.cleanupSelectedText(ui.document:getTextFromXPointers(it.pos0, it.pos1) or ""))
            r.chapter_kept = it.chapter
        end
    end
    r.window_stack = B.window_stack()
    r.externally_modified_flag_after_open = ui.doc_settings:readSetting("annotations_externally_modified")
    if r.pageno then
        ui:handleEvent(Event:new("GotoPage", r.pageno))
        B.sleep(0.3)
    end
    B.screenshot("facts-d-" .. label)
    B.close_dialogs()
    B.close()
    local data = B.sidecar_data(path)
    for _, it in ipairs(data.annotations or {}) do
        if it.rw_id == rw_id then r.pageno_in_sidecar_after_close = it.pageno end
    end
    return r
end

section("d_closed_book_with_sidecar", function()
    local ds = B.sidecar(BOOK)
    local ann = ds:readSetting("annotations") or {}
    table.insert(ann, ext_item(d_xp.p0, d_xp.p1, d_xp.text_p, "closed-1"))
    ds:saveSetting("annotations", ann)
    ds:makeTrue("annotations_externally_modified")
    ds:flush()
    B.fact("d_existing_sidecar", report_open(BOOK, "existing", d_xp.expected_page_p, "closed-1"))
end)

section("d_never_opened_book", function()
    -- A different file (other identifier), same chapters, never opened.
    local fresh = B.docs .. "/never-opened.epub"
    build_epub(fresh, the_book("urn:bench:facts:2", "Never Opened"))
    B.check(not B.sidecar_file(fresh), "no sidecar yet")
    local ds = B.sidecar(fresh)
    ds:saveSetting("annotations", { ext_item(d_xp.c0, d_xp.c1, d_xp.text_c, "fresh-1") })
    ds:makeTrue("annotations_externally_modified")
    ds:flush()
    local keys = {}
    for k in pairs(B.sidecar_data(fresh)) do table.insert(keys, k) end
    table.sort(keys)
    local r = report_open(fresh, "never-opened", d_xp.expected_page_c, "fresh-1")
    r.keys_written = keys
    B.fact("d_never_opened_annotations_only", r)

    -- The trap: a sidecar with last_xpointer but no cre_dom_version.
    local fresh2 = B.docs .. "/never-opened-2.epub"
    build_epub(fresh2, the_book("urn:bench:facts:3", "Never Opened Two"))
    local ds2 = B.sidecar(fresh2)
    ds2:saveSetting("annotations", { ext_item(d_xp.c0, d_xp.c1, d_xp.text_c, "fresh-2") })
    ds2:makeTrue("annotations_externally_modified")
    ds2:saveSetting("last_xpointer", d_xp.c0)
    ds2:flush()
    B.fact("d_never_opened_with_last_xpointer_no_dom_version", report_open(fresh2, "never-opened-2", d_xp.expected_page_c, "fresh-2"))

    -- Same, with cre_dom_version set to the latest.
    local fresh3 = B.docs .. "/never-opened-3.epub"
    build_epub(fresh3, the_book("urn:bench:facts:4", "Never Opened Three"))
    local ds3 = B.sidecar(fresh3)
    ds3:saveSetting("annotations", { ext_item(d_xp.c0, d_xp.c1, d_xp.text_c, "fresh-3") })
    ds3:makeTrue("annotations_externally_modified")
    ds3:saveSetting("last_xpointer", d_xp.c0)
    ds3:saveSetting("cre_dom_version", require("document/credocument"):engineInit().getLatestDomVersion())
    ds3:flush()
    B.fact("d_never_opened_with_last_xpointer_and_dom_version", report_open(fresh3, "never-opened-3", d_xp.expected_page_c, "fresh-3"))
end)

-------------------------------------------------------------------------------
-- e. Position
-------------------------------------------------------------------------------

section("e_position", function()
    ui = B.open(BOOK)
    local d = ui.document
    local out = {}
    local function here()
        return { page = d:getCurrentPage(), pages = d:getPageCount(),
                 rolling_current_page = ui.rolling.current_page,
                 last_percent = ui.rolling:getLastPercent(),
                 footer_percent_finished = ui.view.footer.percent_finished,
                 xpointer = d:getXPointer() }
    end
    out.at_open = here()
    ui:handleEvent(Event:new("GotoPercent", 50))
    B.sleep(0.3)
    out.after_GotoPercent_50 = here()
    out.link_has_addCurrentLocationToStack = type(ui.link.addCurrentLocationToStack) == "function"
    ui.link:addCurrentLocationToStack()
    out.location_stack_size = ui.link.location_stack and #ui.link.location_stack
    ui:handleEvent(Event:new("GotoPercent", 80))
    B.sleep(0.3)
    out.after_GotoPercent_80 = here()
    local back_ok = ui.link:onGoBackLink()
    B.sleep(0.3)
    out.onGoBackLink_returned = back_ok
    out.after_onGoBackLink = here()
    -- "Back" key / gesture goes through ReaderBack; what does the Back event do with the stack?
    ui:handleEvent(Event:new("GotoPercent", 80))
    B.sleep(0.2)
    ui.link:addCurrentLocationToStack()
    ui:handleEvent(Event:new("GotoPercent", 20))
    B.sleep(0.2)
    out.before_Back_event_after_stack_push_at_80_then_GotoPercent_20 = here()
    ui:handleEvent(Event:new("Back"))
    B.sleep(0.3)
    out.after_Back_event = here()
    ui:handleEvent(Event:new("GotoPercent", 0.5))
    B.sleep(0.3)
    out.after_GotoPercent_0_5 = here()
    ui:handleEvent(Event:new("GotoPage", 5))
    B.sleep(0.3)
    out.after_GotoPage_5 = here()
    B.screenshot("facts-e-page5")
    B.close()
    local s = B.sidecar_data(BOOK)
    out.sidecar = { percent_finished = s.percent_finished, doc_pages = s.doc_pages, last_xpointer = s.last_xpointer,
                    last_page = s.last_page, summary = s.summary, stats_pages = s.stats and s.stats.pages }
    B.fact("e_position", out)
end)

-------------------------------------------------------------------------------
-- f. Marking finished
-------------------------------------------------------------------------------

section("f_finished", function()
    ui = B.open(BOOK)
    local out = { before = util.tableDeepCopy(ui.doc_settings:readSetting("summary") or {}) }
    ui.status:markBook(true)   -- what "Mark as finished" at the end of the book calls
    out.after_markBook_in_memory = util.tableDeepCopy(ui.doc_settings:readSetting("summary"))
    out.sidecar_before_close = (B.sidecar_data(BOOK).summary or {}).status
    B.close()
    out.sidecar_after_close = B.sidecar_data(BOOK).summary
    out.booklist_status = require("ui/widget/booklist").getBookStatus(BOOK)
    -- markBook() without true toggles complete back to reading
    ui = B.open(BOOK)
    ui.status:markBook()
    out.toggle_without_true = ui.doc_settings:readSetting("summary").status
    ui.status:markBook(true)
    B.close()
    out.final_sidecar_status = B.sidecar_data(BOOK).summary.status
    B.fact("f_finished", out)
end)

-------------------------------------------------------------------------------
-- h. Plugin code: once per KOReader start or once per instance?
-------------------------------------------------------------------------------

section("h_plugin_instances", function()
    package.preload["benchfacts.shared"] = package.preload["benchfacts.shared"] or function() return { made = os.clock() } end
    local first = require("benchfacts.shared")
    ui = B.open(BOOK)
    local in_reader = require("benchfacts.shared")
    local reader_instance = B.plugin("benchdriver")
    B.close()
    local fm_instance = B.plugin("benchdriver")
    B.fact("h_plugin_instances", {
        benchdriver_main_lua_runs = B.state.main_runs,
        benchdriver_instances_created = B.state.instances,
        reader_and_fm_instances_differ = reader_instance ~= fm_instance,
        same_required_module_in_fm_and_reader = first == in_reader,
        note = "main.lua is dofile'd once by PluginLoader:loadPlugins (cached in enabled_plugins); "
            .. "each FileManager/ReaderUI calls plugin:new{} for a fresh instance",
    })
end)

if #errors > 0 then
    B.fail("sections failed: " .. table.concat(errors, ", "))
end
