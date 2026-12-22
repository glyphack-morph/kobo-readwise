# bench: the plugin in a real KOReader

Runs `koboreadwise.koplugin` inside the real KOReader Linux build (v2026.07.1), off screen, against a stand-in Readwise Reader server on localhost. Unit tests with fakes cannot show what crengine really does; this can. The Kobo itself is not needed.

## Set up

```bash
bench/setup.sh
```

Downloads `koreader-linux-<arm64|x86_64>-v2026.07.1.tar.xz` from the KOReader releases (gh, else curl) into `bench/koreader/`, checks its shared libraries and creates a throwaway CA plus a certificate for `localhost` in `bench/work/tls/` (`ca.pem` is the CA the plugin is pointed at). It also downloads the ereader-dashboard plugin, at a fixed commit of github.com/Glyphack/dotfiles, into `bench/work/also/`: it works at sleep too, so the sleep scenario loads it next to this one. Idempotent. `KOREADER_TARBALL=path bench/setup.sh` uses a tarball you already have. Everything stays under `bench/`; `bench/koreader/` and `bench/work/` are git-ignored.

Requirements, as found on this machine (Linux aarch64): nothing to install. The build ships its own libraries, SDL3 included (`lib/koreader/libs/libSDL3.so.0`). `run.sh` uses SDL's `offscreen` video driver, which needs no X server at all; `--x11` uses the X server on `$DISPLAY` (default `:99`) instead, which needs the X libraries SDL opens at run time (libX11, libXext, libXrandr, libXi, libXcursor, libXfixes, libxkbcommon; all present here). Screenshots come from KOReader's own frame buffer, so they work with either driver.

## Run

```bash
bench/run.sh bench/scenarios/smoke.lua    # the bench works: KOReader starts, opens a book
bench/run.sh bench/scenarios/facts.lua    # the KOReader facts below (about 12 s)
bench/run.sh bench/scenarios/tls.lua      # KOReader's luasec trusts the stand-in with ca.pem only

# The plugin itself:
bench/run.sh bench/scenarios/shell.lua         # it loads, the menu, the token file, the token check, Library
bench/run.sh bench/scenarios/epub.lua          # Epub.build: the three fixture articles open, text, pictures, TOC, cover
bench/run.sh bench/scenarios/kodoc.lua         # Kodoc: highlights, notes, position, finished, open and closed books, removing a file
bench/run.sh bench/scenarios/placement.lua     # Reader's highlights found and drawn; the stored text sent back
bench/run.sh bench/scenarios/sync.lua          # Sync end to end through the real menu, six syncs (about 20 s)
bench/run.sh bench/scenarios/sync_trouble.lua  # Reader fails, wrong token, a pause, a failure midway, Stop, the gesture action
bench/run.sh bench/scenarios/deleted.lua       # documents deleted in Reader: text Reader never took keeps the book as a normal one
bench/run.sh bench/scenarios/names.lua         # file names: title From author, Persian, no author; a file already there keeps its name
bench/run.sh bench/scenarios/sleep.lua         # the sync before sleep, next to the ereader-dashboard plugin: one Wi-Fi session, power button, cover, no Wi-Fi, a fault
bench/run.sh bench/scenarios/online.lua        # with Wi-Fi on: tags, note, highlights and Archive sent soon after the change, nothing sent twice
bench/run.sh bench/scenarios/pieces.lua        # ten highlights on a slow line go in pieces: how long KOReader stands still
bench/run.sh bench/scenarios/words.lua         # single words and a real account's shapes: the right one of a word's places, both ways
bench/run.sh bench/scenarios/links.lua         # a tapped link: Save to Readwise in KOReader's link dialog, it waits offline, Sync sends it and its page comes down
bench/run.sh bench/scenarios/update.lua        # Update against the real GitHub releases (needs the network)
bench/run.sh bench/scenarios/live_tls.lua      # the real readwise.io with a made-up token (needs the network)
bench/run.sh --plugin <unzipped release>/koboreadwise.koplugin bench/scenarios/sync.lua   # a release as published
python3 bench/selftest_mock.py            # the stand-in server alone, over HTTPS
```

`run.sh` prints the scenario's JSON result and exits with its code: 0 passed, 1 a check failed (`B.fail`, `B.check`, `B.eq`), 2 a Lua error in the scenario, 3 the scenario ran out of time, 124 KOReader was killed by the hard timeout, 4 no result was written, 5 a bench problem (not set up, bad arguments).

Each run gets its own folder `bench/work/runs/<scenario>-<time>-<pid>/`:

```
home/   HOME of the KOReader process (never your real one)
ko/     KO_HOME: KOReader's settings, sidecar-less data, plugins/ (both plugins linked here)
docs/   the books folder (KOReader's home folder)
out/    result.json, koreader.log, server.json, server.log, screenshots
```

Options: `--home DIR` reuses a run folder, so settings, books and the plugin's data survive like a KOReader restart (run several scenarios in a row with the same `--home`); `--fixture NAME` / `--no-server`; `--timeout SEC` (default 180, or the scenario's); `--screen WxH` (default 1264x1680, a Kobo Libra Colour, at 300 dpi); `--also DIR` loads another plugin folder too (repeatable; a scenario asks for one of `bench/work/also/` with `-- bench: also=NAME`); `--x11`; `--quiet`.

KOReader runs with `env -i` (its own HOME, KO_HOME, `LC_ALL=C.UTF-8`), in its own process group under `timeout`; at the end the group and the stand-in are killed, so nothing is left behind. The settings file it starts with skips the quickstart guide and first-start notices (`quickstart_shown_version`, `color_rendering`), starts in the file manager in `docs/` and sets 300 dpi.

## Writing a scenario

A scenario is a Lua file run inside KOReader once its file manager is up, in a coroutine: helpers that wait let KOReader's UI loop run meanwhile. Comment lines ask for things:

```lua
-- bench: server=basic timeout=120
local B = ...
local ui = B.open(B.docs .. "/book.epub")       -- waits until rendered and ReaderReady ran
B.eq(ui.document:getPageCount() > 1, true, "has pages")
local rw = B.plugin("koboreadwise")             -- the plugin instance of the open UI
B.control("POST", "/__set", { id = "doc_cafe", fields = { reading_progress = 0.8 } })
B.wait(function() return rw.something_done end, 30, "the sync")
B.close()                                       -- like the reader's Close: sidecar written
B.eq(B.sidecar_data(B.docs .. "/book.epub").summary.status, "complete", "finished")
B.fact("pages", 12)                             -- goes into result.facts
```

The file gets B as `...`, or may return `function(B) ... end`.

| Helper | What it does |
|---|---|
| `B.open(path, timeout)` | opens a document as a tap in the file manager would (`ReaderUI:showReader`, or `switchDocument` when a book is open), waits for the after-open callback (after ReaderReady), closes first-start pop-ups, returns the ReaderUI |
| `B.close()` | `ui:onClose()` then `ui:showFileManager(file)`, waits for the file manager |
| `B.ui()`, `B.fm()` | `ReaderUI.instance`, `FileManager.instance` |
| `B.plugin(name)` | the plugin instance of the reader (book open) or the file manager |
| `B.sleep(s)`, `B.wait(fn, timeout, what)` | let KOReader run; wait until `fn()` is true (polled every 0.1 s), fail on timeout |
| `B.later(s, fn)` | `UIManager:scheduleIn(s, fn)` |
| `B.sidecar(path)`, `B.sidecar_data(path)`, `B.sidecar_file(path)` | DocSettings of a book read fresh from disk, its data table, the sidecar file path (nil when none) |
| `B.screenshot(name)` | repaints and writes `out/<name>.png` |
| `B.window_stack()`, `B.close_dialogs()`, `B.dismiss_popups()` | what is on screen; close every dialog above the reader or file manager; close KOReader's InfoMessages |
| `B.log(...)`, `B.fact(key, value)` | lines in `result.log`; named values in `result.facts` |
| `B.fail(msg)`, `B.check(cond, msg)`, `B.eq(a, b, msg)` | fail the scenario (exit 1) |
| `B.control(method, path, body)`, `B.server_state()` | the stand-in's control endpoints (plain HTTP), JSON in and out |
| `B.read_file`, `B.write_file` | files |
| `B.server`, `B.control_url`, `B.cafile`, `B.token` | the API base URL (`https://localhost:<port>`), control URL, CA file, accepted token (`bench-token`) |
| `B.docs`, `B.out`, `B.bench`, `B.fixtures`, `B.plugin_dir` | folders |
| `B.state` | benchdriver's shared state (`main_runs`, `instances`) |

At the end the driver closes an open book the normal way (so CloseDocument runs and the sidecar is written; `BENCH_KEEP_OPEN=1` skips that), writes `out/result.json` and quits KOReader with the scenario's exit code.

The plugin under test is configured by the scenario itself (token, server URL, CA file) through whatever settings the plugin offers; the bench only provides the values.

## The stand-in server (`mock_readwise.py`)

Python 3 standard library only. `run.sh` starts it when a scenario says `-- bench: server=<fixture>`; on its own: `python3 bench/mock_readwise.py --fixture basic` prints its two URLs.

- The API over HTTPS on `https://localhost:<port>` (certificate for localhost and 127.0.0.1, signed by `work/tls/ca.pem`), and the same handler over plain HTTP on `http://127.0.0.1:<port>` for scenarios and curl.
- `Authorization: Token <t>` checked on every API call (401 `{"detail": "Invalid token."}` otherwise); `GET /api/v2/auth/` gives 204.
- `GET /api/v3/list/` with `id`, `updatedAfter`, `location`, `category`, `tag`, `limit` (1..100, default 100, else 400), `pageCursor`, `withHtmlContent` (`true`/`false`). Answers `count`, `nextPageCursor`, `results`, newest `updated_at` first, with every documented field: id, url, source_url, title, author, source, category, location, tags (object keyed by tag key: `{name, type, created}`), site_name, word_count, reading_time, listening_time, created_at, updated_at, published_date, notes, summary, image_url, parent_id, highlight_offset, highlight_location, reading_progress, first_opened_at, last_opened_at, saved_at, last_moved_at, and html_content when asked. Highlights are documents with category `highlight`, `parent_id`, the passage in `content`, the note in `notes`, `highlight_offset` (offset in the parent's plain text) and location null, so `location=new` never lists them.
- `POST /api/v3/save/` with `parent_id` + `content` (+ `notes`, `tags`, `category`, `saved_using`; any other key is a 400): finds the passage in the parent's plain text; 400 with a JSON explanation when not found; 200 with the existing highlight when the same passage is already highlighted (its note set when `notes` is sent, empty clears); else 201 `{id, url}`. Without `parent_id` it creates a document from `url` (+ html, title, ...), 200 when that URL exists. A URL saved without html gets a made up title (host and path), `source` = `saved_using` (else "Reader API"), location `new` and a one paragraph text at once.
- `PATCH /api/v3/update/<id>/`: on a document title, author, summary, language, published_date, image_url, `seen` (sets or clears first/last_opened_at), `reading_progress` (0..1, 400 otherwise, 400 on a pdf), `location` (new, later, archive, feed; sets last_moved_at), `category`, `tags` (replaces all), `notes`; on a highlight only `notes` and `tags`, any other key 400. `updated_at` changes. 404 for an unknown id. `PATCH /api/v3/bulk_update/` as documented (200 or 207).
- `DELETE /api/v3/delete/<id>/`: 204, a document's highlights go with it. `GET /api/v3/tags/`.
- Rate limits, off by default: `POST /__config {"rate_limit": true}` applies the documented per minute limits (list 20, save 50, update 50, delete 20, tags 20; override with `"limits"`), answering 429 with `Retry-After` (`"retry_after"` seconds, or the real time to wait when null). `{"force_429": n}` makes the next n API calls 429. `{"fail": [{"path": "/api/v3/list/", "method": "GET", "status": 502, "count": 1}]}` injects failures. `{"delay": s}` slows every answer.
- Control endpoints (no token): `POST /__reset` with `{"fixture": "basic"}` or a whole fixture as JSON (resets config and log too); `GET /__state` (every document with its `plain_text`, the config, the request log); `GET /__log`, `DELETE /__log`; `POST /__set` for changes the owner makes in Reader: `{"id", "fields": {...}}` (reading_progress, location, tags as names, notes, anything), `{"new_highlight": {parent_id, content, notes, occurrence, id}}`, `{"delete": id}`, `{"new_document": {...}}`.
- `/img/<name>.png`: a flat PNG, size from a `WxH` in the name (`pipes-600x300.png`), else 320x200.

Fixtures (`fixtures/*.json`, HTML in `fixtures/articles/`): `basic` has three articles in the inbox (`doc_small_tools`: inline a/em/code inside sentences, `&amp;` and `&lt;T&gt;` in code, a pre block, lists, a blockquote, a sentence that occurs twice, pictures with src, srcset and figure/picture; `doc_cafe`: curly quotes, accented words, no-break spaces, a soft hyphen, a non-breaking hyphen; `doc_canal`: a long article of about 5800 words with HTML-only syntax such as unclosed `<img>` and `<br>`, `&nbsp;`, `&hellip;`), an email in the inbox, a video in the inbox, one article in Later, one archived, one feed item. Highlights: inside a paragraph (note), across inline tags, across two paragraphs (note), on the second occurrence of the repeated sentence (note, its own `highlight_offset`), on code with entities, with curly quotes, on an accented word (note). Picture URLs are written `{BASE}/img/...` and point at the stand-in. `empty` is an empty library.

`words` is one article laid out as a real account returns one (no wrapper element, a tracking pixel, figures, block quotes with and without spaces around their paragraphs) with highlights as that account has them: single words that the text has several times, also inside longer words and in the title, each with an `offset_shift` (Reader's offset is near the place, not on it), a passage over a paragraph and a block quote, and one made with the browser extension (line breaks in threes, `located` false, an offset 400 characters off). A fixture highlight may give `occurrence`, `offset_shift`, `source` and `located`.

Seen in a real account on 2026-12-18 and imitated since: a highlight has its passage in `content` and no title, author or word count; its note is also a document of category `note` whose parent is the highlight; `highlight_offset` is not exact.

What it does not imitate: Reader's exact plain text and passage matching (here: the HTML's text with one newline between blocks and whitespace collapsed, a passage matches when it is equal after collapsing whitespace, everything else exact and case sensitive, first occurrence wins); whether creating a highlight changes the parent's `updated_at` (here it does not); the real order of list results and the real cursor format; `highlight_location` (here a made up `"0/1:<start>,0/1:<end>"`, not real DOM positions); `withRawSourceUrl`; scraping a URL, and the time Reader takes to fetch a saved page (here the text is there at once, so the page comes down in the same sync); real tag `created` times; per token separation of rate limits.

## What the real KOReader showed

From `bench/scenarios/facts.lua` on KOReader v2026.07.1 (crengine latest DOM version 20240114), result in `bench/scenarios/facts.result.json`. The book is an EPUB the scenario writes from the fixtures with KOReader's own zip writer, 28 pages at 1264x1680, 300 dpi. In the quotes, `\u{XXXX}` stands for an invisible or non ASCII character.

### a. Searching: findAllText and findText

- `document:findAllText(pattern, case_insensitive, nb_context_words, max_hits, regex, search_flags)` returns a list (nil or empty when nothing) of hits `{ start = xpointer, ["end"] = xpointer, matched_text, prev_text, next_text }` in document order. The end is exclusive: `"A small tool does one thing, and it does that thing where you already are."` (74 characters) gave `start = .../p[1]/text().0`, `end = .../p[1]/text().74`, and `getTextFromXPointers(start, end)` returns exactly the sentence. The repeated sentence gives two hits (`p[3]/text().0` and `p[7]/text().67`). Context words may come from the previous block (`prev_text` of the first sentence was the heading).
- `document:findText(pattern, origin, direction, case_insensitive, page, regex, max_hits, search_flags)`: origin -1 from the start, 0 from the current page, 1 after it; direction 0 forward, 1 back. Returns `(list of {start, end}, words_found)` for the first page that has hits only (the repeated sentence gave 1 hit, the one on page 1), or nil when nothing.
- `search_flags` (bits, from readersearch.lua): 0x01 MATCH_ACROSS_TEXT_NODES, 0x02 COLLAPSE_CONSECUTIVE_SPACES, 0x04 NORMALIZE_CANONICAL, 0x08 NORMALIZE_COMPATIBILITY, 0x10 IGNORE_FORMAT_CONTROL_CHARS, 0x20 FOLD_SPACES, 0x40 FOLD_APOSTROPHES, 0x80 FOLD_HYPHENS, 0x100 IGNORE_DIACRITICS. KOReader's search uses 0xFF by default.
- Observed (number of hits for flags 0 / 0x01 / 0xFF / 0x1FF):
  - inside one paragraph, exact: 1 / 1 / 1 / 1.
  - across inline tags (`as Doug McIlroy put it, is to write programs that work together`, over `<a>` and `<em>`): 0 / 1 / 1 / 1. The hit then starts in one text node and ends in another (`p[2]/text()[1].11` to `p[2]/em/text().33`). findText behaves the same (nil with 0, a hit with 0x01).
  - across two paragraphs: 0 with every flag set, whether the pattern has a space or a newline between the sentences. Also nothing across heading and paragraph, list items, or lines of a pre block. A passage over several blocks has to be found block by block, then joined: pos0 of the first part, pos1 of the last.
  - a double space typed where the book has one: 0 / 0 / 1 / 1.
  - case: `case_insensitive = true` is needed (0 hits with false, 1 with true).
  - straight quotes typed for curly ones (`'tourist'` for `‘tourist’`): 0 / 0 / 1 / 1. The exact curly quotes match with any flags.
  - a plain space typed for a no-break space (`Mme Benoît`, `31 years`): 0 / 0 / 1 / 1.
  - `spreadsheet` typed for `spread&#173;sheet` (soft hyphen): 1 with every flag; the soft hyphen is not in crengine's text at all.
  - `std::vector<T>` (written `&lt;T&gt;`): 1 with every flag; entities are decoded.
  - `naive` for `naïve`: only with 0x100 (0x1FF).
  - regex = true works (`Measure before (you|we) cut\.` gave both hits).

### b. The text of a span: getTextFromXPointers(pos0, pos1)

- Between two paragraphs (also heading to paragraph, list item to list item, paragraph to blockquote) it puts one newline: `"and then nobody reads the manual.\u{000A}So the defaults matter"`. KOReader stores what `util.cleanupSelectedText` makes of it, which keeps that single `\n`, trims spaces around it and collapses runs of spaces. The highlight item saved in the sidecar had `text = "and then nobody reads the manual.\nSo the defaults matter more than the options."`.
- Inside a pre block the newline and indentation are kept in the raw text (`"for f in *.txt; do\u{000A}    wc -l"`); the cleaned text drops the indentation (`"for f in *.txt; do\u{000A}wc -l"`).
- No-break spaces stay U+00A0 in both raw and cleaned text (`"Mme\u{00A0}Beno\u{00EE}t, has run the place for 31\u{00A0}years"`): Lua's `%s` does not match them. Curly quotes come out unchanged (U+2018, U+2019). A non-breaking hyphen stays U+2011. Soft hyphens are gone (`"put it in a spreadsheet"`).
- So the text KOReader stores can differ from Reader's: U+00A0 where Reader may have a space, `\n` between paragraphs, no soft hyphens.

### c. Adding a highlight from code

The item `{ page = pos0, pos0, pos1, text, note, drawer = "lighten", color, chapter, rw_id = "x" }` passed to `ui.annotation:addItem(item)` followed by `ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = 1, index_modified = index }))`:

- addItem fills in `datetime`, `pageno` (from the xpointer) and `pageref`, inserts in position order and returns the index.
- It is drawn at once (screenshot `out/facts-c-highlights.png`: yellow lighten, green lighten across the link and the em, red underscore across two paragraphs and two pages).
- On close it is in the sidecar (`docs/facts.sdr/metadata.epub.lua`) with `rw_id = "x"` and all other fields, and after reopening the three items are there with `rw_id` x, y, z. KOReader keeps the unknown field.
- Editing the note through KOReader's own path (`ui.highlight:editNote(index)`, the "Edit note" dialog, Save) changed `note` and kept `rw_id`; it is in the sidecar after close. That path fired **no** AnnotationsModified event and set **no** `datetime_updated` when a note is changed to another note (it only fires when the item changes type, highlight to note or back). A plugin cannot learn of note edits from that event; compare notes instead.

### d. Writing highlights into the sidecar of a closed book

- Existing sidecar: append the item (with `pos0`, `pos1`, `page = pos0`, `text`, `note`, `drawer`, `color`, `chapter`, `datetime`, any `pageno`, `rw_id`) to `annotations`, `makeTrue("annotations_externally_modified")`, `flush()`. On the next open it is drawn, `pageno` is recomputed (written as 999, read back as 2, the right page; also 2 in the sidecar after close) and the flag is deleted.
- A book never opened (no sidecar): writing only `annotations` and `annotations_externally_modified` (DocSettings adds `doc_path`) is enough. It opened with `cre_dom_version` 20240114 (the latest, because there is no `last_xpointer`), no dialog, highlight on the right page (4) with the right text (`out/facts-d-never-opened.png`).
- The trap: also writing `last_xpointer` without `cre_dom_version` makes KOReader treat the book as opened by an old version: `cre_dom_version` 20171225 and a dialog "This book was first opened, and has been handled since, by an older version of the rendering code. Bookmarks and highlights..." on top. With `cre_dom_version` set to the latest (`require("document/credocument"):engineInit().getLatestDomVersion()`) and `last_xpointer`, no dialog. Rule: never write `last_xpointer` without `cre_dom_version`.

### e. Position

- `ui.document:getCurrentPage()` and `ui.document:getPageCount()` (also `ui.rolling.current_page`); `ui.rolling:getLastPercent()` is `current_page / number_of_pages` in page mode (page 1 of 28 gives 0.0357, page 14 gives 0.5), the same as `ui.view.footer.percent_finished`.
- `ui:handleEvent(Event:new("GotoPercent", 50))` went to page 14 of 28; `GotoPercent` takes 0..100 (`0.5` went to page 1). `Event:new("GotoPage", 5)` goes to page 5.
- `ui.link:addCurrentLocationToStack()` exists; after it and a jump to 80 % (page 22), `ui.link:onGoBackLink()` returned true and went back to page 14. The Back key/gesture (`Event:new("Back")`, default setting `back_in_reader = "previous_location"`) uses the same stack: pushed at page 22, jumped to 20 % (page 5), Back returned to page 22.
- Sidecar after closing on page 5 of 28: `percent_finished = 0.17857142857143` (5/28, so the end of the page, not `(page - 1) / pages`), `doc_pages = 28`, `last_xpointer = "/body/DocFragment[3]/body/div/div/h1/text().0"`, `summary = { status = "reading", modified = "2026-12-18" }`.

### f. Marking finished

- `ui.status:markBook(true)` is what "Mark as finished" at the end of a book calls (`ReaderStatus:markBook(mark_read)`): sets `summary.status = "complete"` and `summary.modified` in memory and the book info cache. It is not flushed: the sidecar still said `reading` until the book was closed, then `summary = { status = "complete", modified = "2026-12-18" }`. `BookList.getBookStatus(file)` returns `"complete"`.
- `markBook()` without `true` toggles: complete becomes reading. (`markBook(false)` behaved the same in the kodoc scenario.)
- For a closed book KOReader's file manager uses `filemanagerutil.saveSummary(doc_settings_or_file, summary)` (sets `summary.status`, `modified`, flushes) plus `BookList.setBookInfoCacheProperty(file, "status", status)`.

### g. Writing a zip / EPUB from Lua

`ffi/archiver` (libarchive) has a Writer; this version has no `ffi/zipwriter`. KOReader's own Wikipedia EPUB export uses the same calls:

```lua
local Archiver = require("ffi/archiver")
local w = Archiver.Writer:new{}
assert(w:open(path, "epub"))                 -- "epub" is an alias of zip
w:setZipCompression("store")
w:addFileFromMemory("mimetype", "application/epub+zip", mtime)
w:setZipCompression("deflate")
w:addFileFromMemory("META-INF/container.xml", xml, mtime)   -- and every other entry
w:close()
```

Each call returns true or nil (then `w.err` says why). The written file starts with `PK\3\4`, the first entry is `mimetype`, compression method 0 (stored), but it carries a 9 byte extra field (`UT`, extended timestamp, added by libarchive). KOReader opens it without complaint; strict EPUB checkers object to an extra field on `mimetype`.

In the same book a chapter written with HTML-only syntax showed: `&nbsp;`, `&hellip;` decode fine and `<br>` works, but an unclosed `<img ...>` in an XHTML chapter swallows the rest of its paragraph: `Line one<br>line two&nbsp;with&hellip; an <img ...> picture &amp; an &rsquo;entity&rsquo;.` came out as `"Line one\u{000A}line two\u{00A0}with\u{2026} an "` and the words after the picture are not in the text. Void elements must be closed (`<img/>`, `<br/>`) when building the EPUB.

### h. Plugin code: once per start, or once per instance?

`main.lua` runs once per KOReader start: `PluginLoader:loadPlugins` `dofile`s it once and caches the module, and every FileManager and ReaderUI makes a fresh instance with `plugin:new{}`. In the facts run, benchdriver's `main.lua` ran 1 time while 23 instances were created (each open and close makes a new reader or file manager). The reader's and the file manager's instances are different tables, but a module required through `package.preload` is one shared copy: the same table in both (there is one Lua state). Module level state in a required module is therefore shared by all instances and lives until KOReader exits.

Also seen: KOReader v2026.07.1 logs `PluginLoader: <name> name in _meta.lua, is deprecated and will be ignored` when `_meta.lua` has a `name` field; the name comes from the plugin's `main.lua` (`koboreadwise.koplugin/_meta.lua` has one).

### i. Element ids in an EPUB

crengine renames every id in an EPUB to `_doc_fragment_<n>_ <id>` (n = the spine position counted from 0, then an underscore and a **space**), and gives each chapter `id="_doc_fragment_<n>"`. Observed: `<h2 lang="en" id="_doc_fragment_0_ sec-boring">`.

- `getNormalizedXPointer("#_doc_fragment_0_ sec-boring")` gives `/body/DocFragment[1]/body/div/div/h2[1]` and `isXPointerInDocument` is true; `"#_doc_fragment_0"` gives `/body/DocFragment[1]`.
- `"#sec-boring"`, `"#c1.xhtml#sec-boring"`, `"#_doc_fragment_0_sec-boring"` (no space) and unknown ids give false for both.
- An internal link `<a href="c1.xhtml#sec-boring">` appears in `getPageLinks()` with `section = "#_doc_fragment_0_ sec-boring"`.
- Careful: `getPageFromXPointer` of an xpointer that does not resolve returns 1, not an error.

### j. Seen while testing the plugin's modules

- Reset of a book's settings (KOReader's own button, `filemanagerutil.genResetSettingsButton`) calls `DocSettings:purge`, which deletes the whole sidecar file: highlights and every plugin setting in it go together. Until the book is opened again there is no sidecar at all.
- `ui.document.file` is the path as it was opened, not resolved through symbolic links, while KOReader keeps the history and collections by real path. A file removed through a linked path must be resolved before it is deleted (a deleted file has no real path), or both keep the entry.
- Removing a file the way the file manager does leaves a dimmed entry in the history (KOReader's default; it goes with `autoremove_deleted_items_from_history`).
- `document:getEPubCFIRangeFromXPointers` does not exist in v2026.07.1 (it is in KOReader's master); highlights are saved without `epubcfi` here.
- KOReader draws no note mark by default (`highlight_note_marker` is nil); a note shows in the bookmark list and when the highlight is tapped.
- `findAllText` on the 24 page fixture article took 3 to 12 ms on this machine. After a repaint it leaves no visible marks, with or without `clearSelection`.
- `findAllText` with one word of context (its third argument) adds to a hit `prev_text` and `next_text`, and, when the hit begins or ends inside a word, `matched_word_prefix` or `matched_word_suffix` (searching `tool`: the hit in `tools` has `matched_word_suffix = "s"`, the one in `small tool does` has neither). The plugin uses that to tell a whole word from the same letters inside a longer one.
- An element's xpointer works as the start of a range: `getTextFromXPointers("/body/DocFragment/body/div[2]", pos)` is the article's text up to `pos` (the built EPUB's body is the title block `div[1]`, a rule, and the article `div[2]`). For the small tools fixture the whole article is 1377 characters that way, where `Epub.build` counted 1381 and the stand-in's plain text has 1376, so a place counted in the book's characters can be compared with Reader's offset. `compareXPointers(element, a place inside it)` is 1 (the element is before it); `isXPointerInDocument` is false for an element that is not there.
- Why it matters (`words.lua`): choosing among a word's places by how far down the rendered page they are, as v0.2.1 did, put Reader's highlight of `tide` on the `tide` of `tides` 50 characters before it. Pictures and the title block shift the page position, and the search finds the word inside longer words.
- The fixture pictures render in color, a 1200 px picture about 600 px wide at 300 dpi.
- `Trapper:info` only sees a tap when it is called again (it gives UIManager 0.1 s each time), so a long wait has to call it every few seconds to stay stoppable. A tap on its message, then the confirm box's `ok_callback`, makes the next `Trapper:info` return false.
- A plugin instance of the reader exists as soon as the book opens, before any of its menu was built; state a plugin builds lazily in its menu is not there yet when ReaderReady fires.
- A two page article: a position from Reader of 0.25 lies in page 1, and the top of page 2 is 0.5, less than one page's width away. Deciding "moved" by distance missed that page turn; the plugin compares pages.

## Files

```
setup.sh                   KOReader + TLS files
run.sh                     run one scenario
mock_readwise.py           the stand-in Readwise Reader API
selftest_mock.py           checks the stand-in over HTTPS
benchdriver.koplugin/      runs the scenario inside KOReader (main.lua, bench.lua = helpers)
fixtures/                  libraries for the stand-in, articles in fixtures/articles/
scenarios/                 one file per run (see Run); lib_epubs.lua and lib_sync.lua are shared helpers
```
