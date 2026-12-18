# kobo-readwise

A KOReader plugin that keeps your Readwise Reader inbox on the e-reader and syncs both ways: reading position, highlights with their notes, document tags, the document note, and "finished" (archived in Reader). You read offline; one Sync does everything when you are online.

Status: being built. The first versions hold the Readwise menu, the access token and Update, so the plugin is installed over USB once and every later version arrives over Wi-Fi. Sync comes in the versions after that. The "What it does" list below describes the finished plugin.

License: AGPL-3.0, like KOReader and kobo-draw. The updater, the HTTPS client and the test runner come from [kobo-draw](https://github.com/glyphack-morph/kobo-draw).

## What it does

- Downloads the documents in your Reader Inbox as EPUB files, with their pictures. Later, Shortlist, Archive and Feed are not downloaded. Videos are skipped (Settings > Types).
- Reading position goes both ways, to about a page: read on the Kobo, continue in Reader on the computer, and back.
- A highlight made in KOReader, with its note, becomes a highlight on the same document in Reader. Note edits and deletions follow.
- Highlights that already exist in Reader are placed in the book as normal KOReader highlights with their notes. One that cannot be found in the text is listed under "Highlights not placed", never dropped.
- Document tags and the document note can be edited on the device, offline too.
- Marking a document finished archives it in Reader at the next sync and removes it from the device. So does Archive in the Readwise menu, for a document you do not want to finish. A document you move out of the Inbox in Reader leaves the device at the next sync.
- Everything is in one folder, opened with Readwise > Library.
- Updates over Wi-Fi from GitHub releases: Readwise > Update.

## Install

Once, over USB:

1. Download `koboreadwise.koplugin.zip` from the [latest release](https://github.com/glyphack-morph/kobo-readwise/releases/latest) and unzip it. It holds one folder, `koboreadwise.koplugin`.
2. Connect the Kobo to the computer and copy that folder into `.adds/koreader/plugins/` on the Kobo's drive (`.adds` is a hidden folder; on a Mac, Cmd+Shift+. shows it in Finder).
3. Put your access token on the Kobo as well: copy it from [readwise.io/access_token](https://readwise.io/access_token) and save it in a plain text file named `readwise-token.txt` at the top of the Kobo's drive. On a Mac, with the token copied: `pbpaste > /Volumes/KOBOeReader/readwise-token.txt` in Terminal (TextEdit saves rich text, which is not accepted).
4. Eject the Kobo and start KOReader. The tools tab of the top menu (the wrench) now has Readwise. Opening it reads the token file and deletes it.

After that, every new version: Readwise > Update, over Wi-Fi. It downloads the release from GitHub, checks it and asks to restart KOReader. Update is kept apart from the rest of the plugin, so a version with a fault elsewhere can still be replaced by the next one.

Settings > Check the access token asks Readwise whether the token works.

## Design

One rule decides each thing, in one place.

### The rules of sync

1. Send first, then fetch, then remove. Removing a file from the device is the last step and only happens for a document whose highlights, notes, position and edits were all confirmed by Reader in this same sync.
2. Nothing is removed after a failed or cancelled listing. A document is only "gone from the inbox" when the whole inbox list was read.
3. A side may delete only what it has seen synced. A highlight is deleted in Reader only when it carried a Reader id on the device and the owner removed it there. A missing or unreadable sidecar never counts as "deleted".
4. A built EPUB is never rebuilt: KOReader's highlight positions depend on its structure.
5. Text is never changed on the way in. The text KOReader shows must be the text Reader has, or Reader cannot place a highlight.
6. Every network step can fail and be repeated. Creating a highlight is safe to repeat (Reader answers with the existing one).
7. The document that is open is never removed.

### Which documents

Reader location `new` (the Inbox), every category except the ones switched off in Settings (default off: `video`). Categories Reader has: article, email, rss, pdf, epub, tweet, video (and highlight, note, which are not documents to read).

### One record per document

`store.lua` keeps one JSON file, `<KOReader data dir>/koboreadwise/library.json`, written whole to a temporary file, synced and renamed. Everything the plugin knows about a document is in its record:

```
id               Reader document id
file             path of the EPUB on the device; nil when it is not on the device
title, author, category, source_url, site_name, word_count, saved_at
tags             list of tag names, as last seen in Reader
note             the document note, as last seen in Reader
progress         reading position (0..1) both sides last agreed on; nil before the first sync of it
remote_progress  a position fetched from Reader that the device has not jumped to yet; nil when none
edits            made on the device, not sent yet: { tags = {names} or nil, note = "text" or nil,
                 location = "archive" or "later" or nil }
highlights       { [Reader highlight id] = { text, note, offset, state, reason } }
                   note:  the note both sides last agreed on
                   state: "placed"   linked to a KOReader highlight (its rw_id field)
                          "pending"  fetched, to be placed when the book is next open
                          "unplaced" could not be found in the text (reason says why)
                          "gone"     Reader no longer has it; left alone on the device
removed          true when the owner deleted the file on the device: not downloaded again
```

The link between a KOReader highlight and a Reader highlight is the field `rw_id` on the KOReader annotation item itself (KOReader keeps unknown fields). The record's `highlights` holds the last agreed note, for the three way comparison.

The store also keeps `cursors.highlights_after`, the time up to which Reader's highlights were fetched.

### Modules (prefix `koboreadwise.`, see loader.lua)

Every module takes what it needs from outside as arguments, so tests pass fakes. Results are tables `{ ok = true, ... }` or `{ ok = false, kind = "...", error = "..." }`, as in kobo-draw's https client.

| Module | What it is | Touches |
|---|---|---|
| `https` | HTTPS client with the certificate and host name always checked. `Https.request{ net, method, url, headers, body, allow, max_bytes, deadline, sink, cafile }` returns `{ ok = true, status, headers, body }` for a 2xx answer and `{ ok = false, kind, status, headers, body, error }` otherwise (kind `status` for a non 2xx answer, with its body). `Https.get` is the same with GET. | sockets |
| `tls`, `verified_tls`, `json`, `jsoncodec` | from kobo-draw, unchanged | |
| `updater`, `update_ui` | self-update from GitHub releases, from kobo-draw | plugin folder |
| `settings` | the owner's choices: token, folder, skipped categories, remove finished. One table of defaults and validation. | KOReader settings |
| `api` | the Readwise endpoints, nothing else: list (one page), create_highlight, update, delete, tags, check_token. Waits out a 429 through the `wait(seconds)` function it is given. | `https` |
| `store` | the records above | one file |
| `epub` | `Epub.build{...}`: Reader's HTML and its pictures into one EPUB file, text untouched | files |
| `kodoc` | the only module that reads or changes KOReader's side of a book: highlights, position, finished, for the open book (live) or a closed one (sidecar) | KOReader |
| `position` | pure: page to fraction and back, and which side wins | |
| `highlights` | pure: compares KOReader's highlights, the record and Reader's highlights and returns the list of actions | |
| `placement` | finds a passage in the open book and returns its start and end, checked against the book's text | open document |
| `sync` | the one sync engine: runs the steps in order and returns a report | all of the above |
| `menu`, `dialogs` | the Readwise menu, tag picker, note editor, sync report | KOReader widgets |
| `main` | plugin entry: registers the menu and actions, applies a fetched position and places pending highlights when a book opens | |

### The sync steps (`sync.lua`)

1. For every document on the device, send: new highlights, changed notes, deleted highlights, position, tag and note edits. Then, when it is marked finished or the owner chose Archive or Move to Later for it, and everything above was confirmed, move it there in Reader.
2. Read the whole inbox list (metadata only). On failure stop here.
3. Download documents that are in the inbox, allowed by type, not on the device and not `removed`.
4. Refresh tags, note and position of documents on the device from the list.
5. Fetch Reader's highlights changed since the cursor, keep those of documents on the device; place them at once in the open book, mark the rest pending.
6. Remove from the device the documents that left the inbox (archived, moved or deleted in Reader, or archived in step 1), under rule 1.

The store is saved after each document, so a crash loses at most one step.

### The menu

Tools > Readwise:

- Library: opens the Readwise folder in KOReader's file browser. All documents are EPUB files in that one folder; the plugin's own data is elsewhere (`<KOReader data dir>/koboreadwise/`).
- Sync: everything, in the order above.
- For the open document: Tags, Note, Archive, Move to Later. Archive and Move to Later are remembered offline and carried out at the next sync, after which the document leaves the device.
- Highlights not placed.
- Settings (token, folder, types, remove finished) and Update.

The token from the computer: a text file named `readwise-token.txt` holding only the token, put at the top level of the device's storage over USB (on a Kobo that is `/mnt/onboard`, KOReader's `Device.home_dir`) or in the Readwise folder. The plugin looks for it when the Readwise menu opens and when Sync starts, keeps the token in its settings and removes the file, so the token does not stay in a visible file. Settings > Token also takes it typed on the device.

Highlighting needs no button of its own: a normal KOReader highlight in a book of the Readwise folder is sent to Reader, because the record knows which Reader document the file is.

The owner does not delete files by hand. A document leaves the device when it leaves the Inbox: archived or moved in Reader, finished on the device, or Archive or Move to Later chosen on the device. A file deleted by hand anyway stays in Reader's Inbox and is not downloaded again (`removed`).

### Position

Reader keeps one number per document, `reading_progress` from 0 to 1. The device sends the fraction at the top of the current page, `(page - 1) / pages`, and 1 only for a finished document. A fetched fraction opens the page that holds it. Compared with the last agreed value: only one side moved, that side wins, also backwards; both moved, the more recent one wins, and when the times cannot be compared, the further one. Before jumping, the current place goes on KOReader's location stack, so Back returns to it.

### Reader API facts this relies on

From https://readwise.io/reader_api as read on 2026-12-18. Not yet tried against a real account from this plugin.

- `GET /api/v3/list/` with `location`, `category`, `updatedAfter`, `id`, `withHtmlContent`, `limit`, `pageCursor`. 20 requests a minute.
- Highlights are documents with `category = highlight` and `parent_id`; `notes` is the highlight's note, `highlight_offset` the character offset in the parent's plain text.
- `POST /api/v3/save/` with `parent_id`, `content`, `notes` creates a highlight; 400 when the passage is not found; 200 with the existing highlight when it is already there. 50 a minute.
- `PATCH /api/v3/update/<id>/` takes `reading_progress` (not for PDFs), `location` (`archive`), `tags` (replaces all), `notes`. On a highlight only `notes` and `tags`. 50 a minute.
- `DELETE /api/v3/delete/<id>/`. `GET /api/v3/tags/`. A 429 answer carries `Retry-After`.

## Develop

```bash
luajit koboreadwise.koplugin/tests/run.lua          # unit tests, KOReader and the network are fakes
luajit koboreadwise.koplugin/tests/run.lua --smoke  # also the slower smoke_*.lua
```

`bench/` runs the plugin in a real KOReader (Linux build, off screen) against a stand-in Readwise server. See bench/README.md.

Release: push `main` and a tag `v*`. The workflow tests, zips the plugin stamped with the tag, and publishes it with its checksum. A tag with a dash (`v0.2.0-test.1`) is a test version, published as a pre-release.
