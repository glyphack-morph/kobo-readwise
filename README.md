# kobo-readwise

A KOReader plugin that keeps your Readwise Reader inbox on the e-reader and syncs both ways: reading position, highlights with their notes, document tags, the document note, and "finished" (archived in Reader). You read offline; one Sync does everything when you are online, by hand or once a day when the Kobo goes to sleep.

Status: since v0.2.0 the plugin has everything below (saving a link since v0.2.3; the sync before sleep and sending at once since v0.3.0). It was tested in a real KOReader (the Linux build, off screen) against a stand-in Readwise server, see [bench/](bench/README.md). What Reader returns was compared with a real account on 2026-12-18 (`tools/readwise_probe.py`, read-only), and the stand-in answers in those shapes. The plugin has not yet written to a real account or run on a Kobo; if something is off there, the fix arrives with Readwise > Update.

License: AGPL-3.0, like KOReader and kobo-draw. The updater, the HTTPS client and the test runner come from [kobo-draw](https://github.com/glyphack-morph/kobo-draw).

## What it does

- Downloads the documents in your Reader Inbox as EPUB files, with their pictures. Later, Shortlist, Archive and Feed are not downloaded. Videos are skipped (Settings > Types).
- Reading position goes both ways, to about a page: read on the Kobo, continue in Reader on the computer, and back.
- A highlight made in KOReader, with its note, becomes a highlight on the same document in Reader. Note edits and deletions follow.
- Highlights that already exist in Reader are placed in the book as normal KOReader highlights with their notes. One that cannot be found in the text is listed under "Highlights not placed", never dropped.
- Document tags and the document note can be edited on the device, offline too.
- A link in a book can be saved to Reader: tap it and choose Save to Readwise. It works offline and is sent at the next sync.
- Marking a document finished archives it in Reader at the next sync and removes it from the device. So does Archive in the Readwise menu, for a document you do not want to finish. A document you move out of the Inbox in Reader leaves the device at the next sync.
- When Wi-Fi is already on, highlights, notes, tags, Archive and Move to Later go to Reader by themselves, soon after you made them. Nothing turns Wi-Fi on for that.
- Once a day a sync runs by itself when the Kobo goes to sleep (Settings > Sync when the device goes to sleep).
- Everything is in one folder, opened with Readwise > Library.
- Updates over Wi-Fi from GitHub releases: Readwise > Update.

## Install

On the computer, with the Kobo connected over USB:

```bash
curl -fsSL https://github.com/glyphack-morph/kobo-readwise/releases/latest/download/install.sh | bash
```

It finds the Kobo (`/Volumes/KOBOeReader` on a Mac), downloads the latest release, checks it against its SHA-256 and puts `koboreadwise.koplugin` into `.adds/koreader/plugins/` on it. The first time it asks for your access token from [readwise.io/access_token](https://readwise.io/access_token): paste it (it is not shown), or press Enter to do that later. The token goes into `readwise-token.txt` at the top of the Kobo's drive, which the plugin reads once and deletes. Then eject the Kobo and start KOReader. Without a Kobo connected, or without KOReader on it, the installer says so and changes nothing.

Run it again any time to put the latest release on the Kobo. For another version, a test version too, take the installer from that version's own release and name its tag:

```bash
curl -fsSL https://github.com/glyphack-morph/kobo-readwise/releases/download/v0.2.1-test.1/install.sh | KOBOREADWISE_VERSION=v0.2.1-test.1 bash
```

`KOBOREADWISE_KOBO=/path/to/its/drive` says where the Kobo is when the installer does not find it.

USB is needed only once. After that, every new version: Readwise > Update, over Wi-Fi. It downloads the release from GitHub, checks it and asks to restart KOReader. Update is kept apart from the rest of the plugin, so a version with a fault elsewhere can still be replaced by the next one.

By hand, the installer's steps are:

1. Download `koboreadwise.koplugin.zip` from the [latest release](https://github.com/glyphack-morph/kobo-readwise/releases/latest) and unzip it. It holds one folder, `koboreadwise.koplugin`.
2. Copy that folder into `.adds/koreader/plugins/` on the Kobo's drive (`.adds` is a hidden folder; on a Mac, Cmd+Shift+. shows it in Finder).
3. Save your access token in a plain text file named `readwise-token.txt` at the top of the Kobo's drive. On a Mac, with the token copied: `pbpaste > /Volumes/KOBOeReader/readwise-token.txt` in Terminal (TextEdit saves rich text, which is not accepted). Or type it on the Kobo: Readwise > Settings > Access token.

Settings > Check the access token asks Readwise whether the token works.

## Using it

Everything is under the tools tab (the wrench) > Readwise, the first entry there (the second when kobo-draw's Draw is installed too).

- **Sync** does everything, in both directions, and ends with a short report. The first one downloads your Inbox; a large Inbox takes a while because Reader allows 20 list requests a minute (the screen counts down when Reader asks for a pause). Tap the progress message to stop; what was done is kept and the next Sync does the rest. Sync can also be bound to a gesture (KOReader's gesture manager > General > Readwise: sync).
- **Before sleep** a sync also runs by itself, once a day: you press the power button or close the cover, the screen says "Syncing with Readwise before sleep…", and then the Kobo sleeps. Press the power button once to skip the rest and sleep; a request under way ends first (15 seconds at most), and with ereader-dashboard installed its weather request still runs when Wi-Fi is connected. Closing the cover after the button is not a second press. Open the cover again and the Kobo stays awake. It turns Wi-Fi on when needed and waits at most 20 seconds for it, takes at most about two minutes in all, and does nothing under 15 % battery unless the Kobo is charging. Without Wi-Fi the Kobo just sleeps, and the next try is at the first sleep two hours later or more. Settings > **Last sync** shows when the last one was; tap it for its report. The switch is above it, on at first.
- **Library** opens the Readwise folder. Open a document like any book. A file is named "{title} From {author}", or only the title when Reader has no author. Files that were on the Kobo before v0.3.0 keep their old name.
- **Highlights**: highlight and add notes the normal KOReader way. At the next Sync they are in Reader, or sooner with Wi-Fi on (below). Highlights and notes made in Reader appear in the book the next time it is opened after a Sync. Deleting a highlight on the Kobo deletes it in Reader. (Reader's API does not say when a highlight was deleted in Reader, so that one stays on the Kobo until you delete it there too.)
- **Reading position**: where you stopped goes to Reader at Sync. When you read further in Reader, the book opens at that place after the next Sync, with "Moved to your place in Reader."; KOReader's Back returns to where it was.
- **With a document open** the menu also has **Tags** (tick the ones you want, or New tag), **Note** (the document note), **Archive at the next sync** and **Move to Later at the next sync**. They work offline and are sent at the next Sync.
- **With Wi-Fi on already**, those four are sent as soon as the menu is closed ("Sent to Readwise."; Archive and Move to Later then read "in Reader now"), and new, changed and deleted highlights and their notes a few seconds after you last touched the screen, without a message. The screen stands still meanwhile, usually for 3 to 4 seconds at most; many changes go in several such pieces, each once the screen is untouched again. What cannot be sent waits for the next Sync, as without Wi-Fi. The file of an archived document leaves at the next Sync.
- **Links**: tap a link in a book. KOReader's link dialog has **Save to Readwise** (in any book, not only the Readwise ones). The link waits on the Kobo, so this works without Wi-Fi, and the next Sync saves it to your Reader Inbox like any other saved page; once Reader has fetched the page, it comes down to the Kobo with the rest of the Inbox (in that same Sync or the one after). While links wait, the menu shows "Links to save at the next Sync" with their number; tap it to see them.
- **Finished**: mark the book as finished in KOReader (the end of book dialog, or Book status). At the next Sync it is archived in Reader and leaves the Kobo. A document you archive, move or delete in Reader leaves the Kobo at the next Sync as well. The document that is open during a Sync stays until the Sync after it was closed.
- **Deleted in Reader while you had something new on the Kobo**: when a note or highlight you made has not reached Reader and the document is deleted there, the book stays on the Kobo as a normal book, with everything in it. The report says so once. It is not synced any more; its document note stays under Readwise > Note, and it is gone when you delete the file.
- **Highlights not placed** lists what needs a look: a highlight from Reader whose text could not be found in the book, or one made on the Kobo that Reader refused. While Reader refuses a highlight in a document, that file is kept on the Kobo so the highlight is not lost.
- **Settings > Types to download** switches kinds of documents off (videos are off).

Nothing made on the Kobo is thrown away by a Sync: a file only leaves after Reader confirmed everything in it, a note changed on both sides keeps both texts, and a failed or stopped Sync changes nothing it did not finish.

## Design

One rule decides each thing, in one place.

### The rules of sync

1. Read both sides, then send, then take, then remove. For each document the device's highlights, the record and what Reader changed are compared once (`highlights.lua`), so a note changed on both sides is merged and never overwritten. Removing a file from the device is the last step and only happens for a document whose highlights, notes and edits were all confirmed by Reader in this same sync. (A reading position Reader refuses is only noted: it is nothing the owner wrote.)
2. Nothing is removed after a failed or cancelled listing. A document is only "gone from the inbox" when the whole inbox list was read. The list is doubted when it has fewer documents than Reader's own count, or none while two or more documents would have to leave. Then each document that would leave is asked for by its id: one that Reader places elsewhere leaves at once, so an Inbox emptied on purpose empties the device in the same sync; one that Reader does not know leaves only when that is still so a day later. The rest stays, and the report says how many. (What the count means was never checked on a real account. If it means something else, this only costs a request for each document that leaves.)
3. A side may delete only what it has seen synced. A highlight is deleted in Reader only when it carried a Reader id on the device and the owner removed it there. A missing or unreadable sidecar never counts as "deleted". Neither does a sidecar that never held a link: the plugin marks each sidecar it writes a link into (`koboreadwise_linked`), and when a record says highlights were placed but the sidecar has no mark (KOReader's "Reset" was used on the book), the highlights are placed again instead of deleted in Reader.
4. A built EPUB is never rebuilt: KOReader's highlight positions depend on its structure.
5. Text is never changed on the way in. The text KOReader shows must be the text Reader has, or Reader cannot place a highlight.
6. Every network step can fail and be repeated. Creating a highlight is safe to repeat (Reader answers with the existing one).
7. The document that is open is never removed. It leaves at the first sync after it was closed.
8. A failure that concerns one thing (Reader refuses one highlight or one field with a 4xx answer, one document has no text, a fault in the plugin's own code for one document) is noted and the sync goes on. A failure of the connection, the token or Reader as a whole (5xx) stops the sync where it is; what was done is saved, the rest happens at the next Sync.
9. Text the owner wrote is never removed with a file unless Reader has it. When Reader no longer has a document, or a highlight whose note was changed on the device, and that text was never taken, the book becomes a normal book of the owner's as soon as the document has left the Inbox: said once in the report, never synced or removed again (`detached`), unless the document is in the Inbox again: then it is synced again, compared from nothing so that the text of both sides is kept. A 404 for one highlight or edit is no proof that the document is gone when the same sync saw it in Reader; that change waits for the next sync. With nothing of the owner's waiting the file leaves like any other.

### Which documents

Reader location `new` (the Inbox), every category except the ones switched off in Settings (default off: `video`). Categories Reader has: article, email, rss, pdf, epub, tweet, video (and highlight, note, which are not documents to read).

### One record per document

`store.lua` keeps one JSON file, `<KOReader data dir>/koboreadwise/library.json`, written whole to a temporary file, synced and renamed. Everything the plugin knows about a document is in its record:

```
id               Reader document id
file             path of the EPUB on the device; nil when it is not on the device
title, author, category, source_url, site_name, word_count, created_at, saved_at
text_length      characters of the document's text (Epub.build), to turn a highlight's
                 offset into "how far into the text"
tags             list of tag names, as last seen in Reader
note             the document note, as last seen in Reader
progress         reading position (0..1) both sides last agreed on; nil before the first sync of it
remote_progress  a position taken from Reader that the device has not jumped to yet; nil when none
edits            made on the device, not sent yet: { tags = {names} or nil, note = "text" or nil,
                 location = "archive" or "later" or nil }
highlights       { [Reader highlight id] = { text, note, offset, state, reason } }
                   note:  the note both sides last agreed on
                   state: "placed"   linked to a KOReader highlight (its rw_id field)
                          "pending"  fetched, to be placed when the book is next open
                          "unplaced" could not be found in the text (reason says why)
                          "gone"     Reader no longer has it; left alone on the device
rejected         { [KOReader highlight key] = { text, reason } }: highlights made on the device
                 that Reader refused (it could not find the passage), with the passage and
                 Reader's reason. Not sent again; while one is there the file is not removed.
                 Deleting the highlight on the device clears it.
highlights_fetched  true once Reader's existing highlights of this document were asked for
skipped          why the document has no file ("no_content": Reader has no text for it);
                 tried again once Reader changed the document (its updated_at, kept here)
missing_since    seconds (os.time) since when Reader does not know the document, while its
                 answers about the Inbox are doubtful (rule 2)
removed          true when the owner deleted the file on the device: not downloaded again
detached         true when the document left the Inbox while the device held text of the owner's
                 that Reader never took: a normal book now, never synced or removed (rule 9)
                 while the document is not in the Inbox.
                 The record keeps its note and goes when the owner deletes the file
```

The link between a KOReader highlight and a Reader highlight is the field `rw_id` on the KOReader annotation item itself (KOReader keeps unknown fields). The record's `highlights` holds the last agreed note, for the three way comparison.

The store also keeps `cursors.highlights_after`, the newest `updated_at` among the highlights fetched from Reader so far (Reader's clock, never the device's), and `links`, the URLs the owner chose Save to Readwise for that the next sync sends, oldest first.

### Sleep

`sleep.lua` wraps `UIManager.event_handlers.Suspend` once and calls what it replaced, so it stacks with other plugins that do the same: with ereader-dashboard the order is this sync, the dashboard, KOReader's sleep, in one Wi-Fi session that KOReader's handler ends. Wi-Fi that is still connecting is handed on too: KOReader takes no second attempt then, so the next plugin does not wait for it again and one press skips everything.

- The device goes to sleep. The replaced handler is called exactly once per sleep, whatever fails in between; a sync that does not come back is left behind. The one exception is a cover opened again during the sync: then the device stays awake.
- `Sleep.due` alone decides whether a sync runs: a token, the switch on, 20 hours since the last sync that finished, 2 hours since the last try (kept before it starts), 15 % battery or charging, not asleep already.
- It is the same sync as from the menu, through `SyncUI.engine`, with 15 seconds for a request, two minutes in all, and no waiting out of a 429.
- KOReader's loop gets a turn before each request, to see the power button. The top of `sleep.lua` says which two things of the button need care. A button held down is waited for, 30 seconds at most, since a release read after the device sleeps wakes it.

### Sending at once

With Wi-Fi on, a change is sent by the same engine, for that one document: `Sync.run` with `ctx.only`. The change is kept in the record or the book first and stays there until Reader took it, so this only makes the next sync shorter; there is no list of actions besides the records, and `Sync.waiting` tells from them whether there is something to send.

- `ctx.only` runs step 3 for the document, after step 2 when highlights wait, so a note changed on both sides is merged here too. It sends no links, lists no inbox, downloads and removes no file, moves no reading position and no cursor.
- `sync_ui.lua` decides when (`send_now`, `send_soon`): never turning Wi-Fi on, never while a menu, a dialog or another plugin's page is on top, and unasked only after four seconds without a touch, so a pen that writes is not held up. After a send that failed nothing is sent unasked for ten minutes.
- What is sent unasked goes in pieces. KOReader stands still from the first request of a piece to its last: Reader's changed highlights (one request for each 100 changed since the last sync), the document, then one request for each change, and after 3 seconds no further one starts. At least one change goes in every piece, so everything gets there. A piece usually costs 3 seconds and the request under way, measured as 3.2 seconds on the bench with 1 second for each answer. Each request may take 10 seconds, so a very slow line can make the smallest piece, three requests, cost up to 30. A menu choice is not cut: it runs to the end under its message, with everything that waits in that document.
- KOReader has an event for a new or deleted highlight, but none for a note that changed. So a page turn also leads to a look at the open book.

### Modules (prefix `koboreadwise.`, see loader.lua)

Every module takes what it needs from outside as arguments, so tests pass fakes. Results are tables `{ ok = true, ... }` or `{ ok = false, kind = "...", error = "..." }`, as in kobo-draw's https client.

| Module | What it is | Touches |
|---|---|---|
| `https` | HTTPS client with the certificate and host name always checked. `Https.request{ net, method, url, headers, body, allow, max_bytes, deadline, sink, cafile }` returns `{ ok = true, status, headers, body }` for a 2xx answer and `{ ok = false, kind, status, headers, body, error }` otherwise (kind `status` for a non 2xx answer, with its body). `Https.get` is the same with GET. | sockets |
| `tls`, `verified_tls`, `json`, `jsoncodec` | from kobo-draw, unchanged | |
| `updater`, `update_ui` | self-update from GitHub releases, from kobo-draw | plugin folder |
| `settings` | the owner's choices: token, folder, skipped categories, sync at sleep; and how the last sync went. One table of defaults and validation. | KOReader settings |
| `api` | the Readwise endpoints, nothing else: list (one page), create_highlight, save_url, update, delete, tags, check_token. Waits out a 429 through the `wait(seconds)` function it is given. | `https` |
| `store` | the records above | one file |
| `epub` | `Epub.build{...}`: Reader's HTML and its pictures into one EPUB file, text untouched | files |
| `kodoc` | the only module that reads or changes KOReader's side of a book: highlights, position, finished, for the open book (live) or a closed one (sidecar) | KOReader |
| `position` | pure: page to fraction and back, and which side wins | |
| `highlights` | pure: compares KOReader's highlights, the record and Reader's highlights and returns the list of actions | |
| `placement` | finds a passage in the open book and returns its start and end, checked against the book's text | open document |
| `sync` | the one sync engine: runs the steps in order and returns a report | all of the above |
| `sync_ui` | Sync on screen: progress, stopping, the pause Reader asks for, the report; what happens when a book opens; the sync engine's link to the real KOReader (`SyncUI.engine`, the one way into it); sending at once; how the last sync went | KOReader widgets |
| `sleep` | a sync when the device goes to sleep, see Sleep above | `sync_ui`, KOReader's sleep handler, Wi-Fi |
| `menu`, `dialogs` | the Readwise menu, tag picker, note editor, the list of highlights not placed | KOReader widgets |
| `main` | plugin entry: registers the menu, the actions and the Save to Readwise button of KOReader's link dialog, installs the sleep handler, passes on changed highlights and page turns, applies a fetched position and places pending highlights when a book opens | |

### The sync steps (`sync.lua`)

`Sync.run(ctx)` does everything and returns a report (with `ctx.only` one document, see Sending at once); `Sync.place_pending(ctx, id)` and `Sync.apply_position(ctx, id)` are the two things that also happen when a book is opened (main.lua calls them).

0. **Send the saved links** (`Store:links`), before anything is read, so a page Reader has already fetched comes down in this same sync. A link leaves the list once Reader has it (201, or 200 when Reader had that URL already). One Reader refuses (4xx) leaves the list too and is named in the report, since it would be refused again. Any other failure stops the sync with the links still waiting. Reader fetches a saved page on its own time: one that has no text yet when step 4 asks for it is reported as "Reader is still fetching this page" and comes down at the sync after Reader has it.
1. **List the inbox.** `location=new`, all pages, without text. A failure stops the sync (nothing else is safe to decide without it).
2. **Fetch Reader's changed highlights.** `category=highlight`, `updatedAfter` = the earlier of the cursor and the `created_at` of the oldest document whose highlights were never asked for (a new download, or the first sync). Grouped by `parent_id`; highlights of documents that are neither on the device nor about to be downloaded are ignored. The cursor becomes the newest `updated_at` seen, never moves back, and moves only at the end of a sync in which every document was handled, so a sync that stops early fetches the same highlights again.
3. **Each document on the device**, one after the other, the store saved after each:
   1. Read KOReader's side (`Kodoc.read`). A file that is gone was deleted by hand: the record is marked `removed`. A document that is not in the inbox is asked for (`id=`) when something of the owner's waits for it: Reader's copy is what its edits are merged with, and an empty answer means it was deleted in Reader, so nothing is sent and rule 9 decides about the file. (A refused highlight is no proof either way: Reader may answer 400 as well as 404 for a document it no longer has.)
   2. Highlights: `Highlights.plan{ known, here, there, lost }` and its actions carried out in order: link, create in Reader, send, take or merge a note, delete in Reader, import as pending, forget. A highlight Reader refuses goes to `rejected`; one Reader no longer has (404) becomes `gone`.
   3. When the book is open, pending highlights are placed now (`Placement.find`, `Kodoc.add`); otherwise when it is next opened. A passage the book has several times, a single word above all, goes on the whole word (not the same letters inside a longer word) nearest to Reader's offset, counted in characters of the article; places in the title block do not count.
   4. Position (`Position.decide`): send, or take. A taken position is jumped to at once in the open book, else kept as `remote_progress` for the next open (also for a book never opened here). No position is sent for a PDF.
   5. Tags and note: edits made on the device are merged three ways with what Reader has now (a tag added or removed on either side stays added or removed; a note changed on both sides keeps both texts) and sent; without edits the record takes Reader's. When Reader refuses to show a document that is not in the inbox (a 400), its edits and its move wait for the next sync, because sending them unseen could overwrite a tag or a note made in Reader.
   6. Finished on the device, or Archive or Move to Later chosen: when everything above went through, the document is moved in Reader.
   One `PATCH` carries position, tags, note and location together. When Reader refuses it, each field is sent alone, so one refused field does not hold the others back; the move goes last and only when tags and note went through.
4. **Download** the documents in the inbox that have no record, of a type not switched off: one request for the text, then `Epub.build`. A position Reader already has is kept as `remote_progress`, and the highlights Reader already has for it (from step 2) are stored as pending. A document Reader has no text for is recorded as `skipped` and asked for again once Reader changed it. The file is named by `Sync.file_name`, "{title} From {author}" with at most 80 and 40 bytes, and is never renamed: kobo-draw's page notes hold the path of their book and never update it, so after a rename its notes list says "The book is not on the tablet at its old place any more" for them (tried on the bench with kobo-draw 1126f44; with the book open the notes are still found, by its checksum).
5. **Remove** from the device the documents that are no longer in the inbox (archived, moved or deleted in Reader, or moved in step 3), under rules 1, 2, 7 and 9, with `Kodoc.remove_file`, which refuses a file that still holds a highlight Reader does not have.

Cancel is asked between requests; what was done stays done.

### The menu

Tools > Readwise:

- Library: opens the Readwise folder in KOReader's file browser. All documents are EPUB files in that one folder; the plugin's own data is elsewhere (`<KOReader data dir>/koboreadwise/`).
- Sync: everything, in the order above, with a report at the end.
- For the open document: Tags, Note, Archive, Move to Later. Archive and Move to Later are remembered offline and carried out at the next sync, after which the document leaves the device. With Wi-Fi on they are carried out at once, the entries say so, and the document leaves the device at the next sync.
- Highlights not placed: highlights from Reader not found in a book's text, and highlights made here that Reader refused, by document.
- Links to save at the next Sync: N. Only there while links wait; shows them.
- Settings (access token, types, sync at sleep, last sync) and Update.

The token from the computer: a text file named `readwise-token.txt` holding only the token, put at the top level of the device's storage over USB (on a Kobo that is `/mnt/onboard`, KOReader's `Device.home_dir`) or in the Readwise folder. The plugin looks for it when the Readwise menu opens and when Sync starts, keeps the token in its settings and removes the file, so the token does not stay in a visible file. Settings > Token also takes it typed on the device.

Save to Readwise is not in this menu but in the dialog KOReader shows for a tapped link to the web (`ReaderLink:addToExternalLinkDialog`, as the Wallabag plugin does), for http and https links only. `Menu.save_link` puts the URL in the store and says so; nothing is asked of the network until Sync.

Highlighting needs no button of its own: a normal KOReader highlight in a book of the Readwise folder is sent to Reader, because the record knows which Reader document the file is.

The owner does not delete files by hand. A document leaves the device when it leaves the Inbox: archived or moved in Reader, finished on the device, or Archive or Move to Later chosen on the device. A file deleted by hand anyway stays in Reader's Inbox and is not downloaded again (`removed`).

### Position

Reader keeps one number per document, `reading_progress` from 0 to 1. The device sends the fraction at the top of the current page, `(page - 1) / pages`, and 1 only for a finished document. A fetched fraction opens the page that holds it. A side "moved" when its value is on another page of the device's book than the last agreed value (pages, not distance: in a two page article the agreed value can sit anywhere in page 1). Only one side moved, that side wins, also backwards; both moved, the more recent one wins, and when the times cannot be compared, the further one. A document finished in Reader opens its last page here and is not marked finished on the device. Before jumping, the current place goes on KOReader's location stack, so Back returns to it.

### Reader API facts this relies on

From https://readwise.io/reader_api as read on 2026-12-18. What the list returns was compared with a real account that day; creating, changing and deleting were not tried against one.

- `GET /api/v3/list/` with `location`, `category`, `updatedAfter`, `id`, `withHtmlContent`, `limit`, `pageCursor`. 20 requests a minute.
- Highlights are documents with `category = highlight` and `parent_id`. In the real account: the passage is in `content`, as plain text, its paragraphs separated by one or more line breaks; `notes` is the highlight's note (also listed as a document of category `note` whose parent is the highlight); title and author are empty. `highlight_offset` is near the passage's place in the parent's plain text, not on it: 4 to 12 characters off in texts of 30,000 for highlights made in Reader's apps, some 2,400 off for one made with the browser extension. `highlight_location` is a DOM position and is missing on some. The list has no filter by parent (`parent_id` is ignored), so all highlights are listed once, and after that only the changed ones.
- PDFs and EPUBs come with `html_content` too.
- `POST /api/v3/save/` with `parent_id`, `content`, `notes` creates a highlight; 400 when the passage is not found; 200 with the existing highlight when it is already there. 50 a minute.
- `POST /api/v3/save/` with `url` (and `saved_using`, the source Reader shows) saves a page: Reader fetches it itself, answers 201 with the new document's `id`, or 200 when it has that URL already. Without `location` the document goes to `new`, the Inbox.
- `PATCH /api/v3/update/<id>/` takes `reading_progress` (not for PDFs), `location` (`archive`), `tags` (replaces all), `notes`. On a highlight only `notes` and `tags`. 50 a minute.
- `DELETE /api/v3/delete/<id>/`. `GET /api/v3/tags/`. A 429 answer carries `Retry-After`.

## Develop

```bash
luajit koboreadwise.koplugin/tests/run.lua          # unit tests, KOReader and the network are fakes
luajit koboreadwise.koplugin/tests/run.lua --smoke  # also the slower smoke_*.lua
```

`bench/` runs the plugin in a real KOReader (Linux build, off screen) against a stand-in Readwise server: `bench/run.sh bench/scenarios/sync.lua` is the whole Sync end to end, `sync_trouble.lua` the failures. `words.lua` is single words and the shapes of a real account. See bench/README.md.

Release: push `main` and a tag `v*`. The workflow tests, zips the plugin stamped with the tag, and publishes it with its checksum. A tag with a dash (`v0.2.0-test.1`) is a test version, published as a pre-release.
