#!/usr/bin/env python3
"""
Asks your Readwise Reader account a few read-only questions and writes the
answers to readwise-probe.txt, so the plugin can be matched to what the API
really returns. It changes nothing in your account. The report is short
enough to paste into a message.

Run it on your own computer:

    python3 readwise_probe.py

It asks for your access token (https://readwise.io/access_token) without
showing it, or takes it from the environment variable READWISE_TOKEN. The
token is used only for the requests to readwise.io: it is not written to
the report or to any file.

The report holds the text of up to four of your highlights with a little of
the page around each, and the fields of one inbox document (its title and
address among them, cut short). Read it before you send it to anyone.

Needs Python 3 and the curl command (both come with macOS).
"""

import bisect
import getpass
import html.parser
import json
import os
import re
import subprocess
import sys
import time

BASE = "https://readwise.io"
OUT = "readwise-probe.txt"
PAUSE = 1  # the list endpoint allows 20 requests a minute; this makes about a dozen

# Characters that look like nothing or like a plain space. The report shows
# them as \\uXXXX: they decide whether a passage is found in a text.
UNSEEN = set(
    [0x00A0, 0x00AD, 0x2009, 0x200A, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2028, 0x2029, 0x202F, 0x2060, 0xFEFF]
)
# The fields of a highlight that could hold its passage.
PASSAGE_FIELDS = ("content", "text", "title", "summary")

lines = []
token = ""


def say(text=""):
    text = str(text)
    if token:
        text = text.replace(token, "<token>")
    lines.append(text)
    print(text)


def call(path):
    """One GET. The token goes to curl through its standard input, so it
    never shows in the list of running programs."""
    config = (
        'url = "%s%s"\n'
        'header = "Authorization: Token %s"\n'
        "silent\nshow-error\n"
        'write-out = "\\n%%{http_code}"\n' % (BASE, path, token)
    )
    for attempt in (1, 2):
        done = subprocess.run(["curl", "-K", "-"], input=config.encode(), capture_output=True, timeout=90)
        text = done.stdout.decode("utf-8", "replace")
        body, _, code = text.rpartition("\n")
        status = int(code) if code.isdigit() else 0
        time.sleep(PAUSE)
        if status != 429 or attempt == 2:
            break
        print("Reader asks for a pause: waiting a minute.")
        time.sleep(60)
    return status, body, done.stderr.decode("utf-8", "replace")


def get_json(path):
    status, body, err = call(path)
    if status != 200:
        say("  GET %s -> HTTP %s %s %s" % (path, status, body[:200], err[:200]))
        return {}
    try:
        data = json.loads(body)
    except ValueError as e:
        say("  GET %s -> not JSON: %s" % (path, e))
        return {}
    return data if isinstance(data, dict) else {"results": data}


def visible(text):
    return "".join("\\u%04x" % ord(c) if ord(c) in UNSEEN else c for c in text)


def short(value, limit=160):
    text = visible(json.dumps(value, ensure_ascii=False))
    if len(text) > limit:
        return text[:limit] + " ...(%d characters)" % len(text)
    return text


def show_record(record, limit=160, long_fields=(), empty=True):
    """A record's fields; with empty=False only the ones that hold something."""
    for key in sorted(record):
        if empty or record[key] not in (None, "", [], {}):
            say("    %-20s %s" % (key, short(record[key], 700 if key in long_fields else limit)))


class Page(html.parser.HTMLParser):
    """The text of an HTML document as its text nodes joined, with where
    each node starts in the HTML."""

    def __init__(self, markup):
        super().__init__(convert_charrefs=True)
        self.markup = markup
        self.line_starts = [0]
        for line in markup.split("\n"):
            self.line_starts.append(self.line_starts[-1] + len(line) + 1)
        self.plain_starts, self.html_starts, self.parts = [], [], []
        self.length = 0
        self.skip = 0
        self.feed(markup)
        self.close()
        self.text = "".join(self.parts)

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style"):
            self.skip += 1

    def handle_endtag(self, tag):
        if tag in ("script", "style") and self.skip:
            self.skip -= 1

    def handle_data(self, data):
        if self.skip:
            return
        line, column = self.getpos()
        self.plain_starts.append(self.length)
        self.html_starts.append(self.line_starts[line - 1] + column)
        self.parts.append(data)
        self.length += len(data)

    def html_at(self, index):
        """About where the character at `index` of the text is in the HTML."""
        if not self.parts:
            return 0
        node = max(0, bisect.bisect_right(self.plain_starts, index) - 1)
        return self.html_starts[node] + index - self.plain_starts[node]

    def around(self, start, end, margin=160):
        first = max(0, self.html_at(start) - margin)
        last = min(len(self.markup), self.html_at(end) + margin)
        piece = self.markup[first:last]
        if len(piece) > 900:
            piece = piece[:450] + " ...(cut)... " + piece[-450:]
        return piece


def plain(markup):
    return Page(markup or "").text


def squeeze(text):
    """Runs of plain spaces, tabs and line ends as one space."""
    return re.sub(r"[ \t\r\n\f\v]+", " ", text or "").strip()


def loose_map(text):
    """Every kind of space as one space, and the characters that show as
    nothing removed; with where each character left was in `text`."""
    out, where = [], []
    space = True
    for index, c in enumerate(text or ""):
        if c in "\u00ad\u200b\u200c\u200d\u200e\u200f\u2060\ufeff":
            continue
        if c.isspace():
            if not space:
                out.append(" ")
                where.append(index)
            space = True
        else:
            out.append(c)
            where.append(index)
            space = False
    if out and out[-1] == " ":
        out.pop()
        where.pop()
    return "".join(out), where


def loose(text):
    return loose_map(text)[0]


def places(text, passage):
    """How often and where first a passage is in a text."""
    if not passage:
        return "0 times"
    count = text.count(passage)
    return "%d times, first at %d" % (count, text.find(passage)) if count else "0 times"


def first_difference(a, b):
    n = 0
    while n < len(a) and n < len(b) and a[n] == b[n]:
        n += 1
    return n


def passage_of(highlight):
    for field in PASSAGE_FIELDS:
        if isinstance(highlight.get(field), str) and highlight[field].strip():
            return field, highlight[field]
    return None, ""


def pick(highlights):
    """Up to four highlights worth a close look: the newest, one with a
    note, one over more than one line, the longest."""
    chosen = []

    def add(h):
        if h is not None and h not in chosen and len(chosen) < 4:
            chosen.append(h)

    add(highlights[0] if highlights else None)
    add(next((h for h in highlights if h.get("notes")), None))
    add(next((h for h in highlights if "\n" in passage_of(h)[1].strip()), None))
    add(max(highlights, key=lambda h: len(passage_of(h)[1]), default=None))
    return chosen


def guarded(title, step, *args):
    """One part of the report. A surprise in it is written down and the
    next part still runs."""
    say("")
    say(title)
    try:
        return step(*args)
    except Exception as e:  # noqa: BLE001 - the report must go on
        say("  This part failed: %s: %s" % (type(e).__name__, e))
        return None


def inbox():
    page = get_json("/api/v3/list/?location=new&limit=100")
    documents = page.get("results") or []
    kinds = {}
    for d in documents:
        kinds[d.get("category")] = kinds.get(d.get("category"), 0) + 1
    say("  count %s, on this page %d, by type %s" % (page.get("count"), len(documents), kinds))
    if documents:
        say("  One whole record:")
        show_record(documents[0], 120)


def list_highlights():
    page = get_json("/api/v3/list/?category=highlight&limit=100&withHtmlContent=true")
    highlights = page.get("results") or []
    say("  count %s, on this page %d, more pages: %s" % (page.get("count"), len(highlights), bool(page.get("nextPageCursor"))))
    filled = {}
    for h in highlights:
        for key, value in h.items():
            if value not in (None, "", [], {}):
                filled[key] = filled.get(key, 0) + 1
    say("  all fields: %s" % " ".join(sorted(set(key for h in highlights for key in h))))
    say("  fields that hold something, and in how many of these: %s" % json.dumps(filled, sort_keys=True))
    with_note = sum(1 for h in highlights if h.get("notes"))
    over_lines = sum(1 for h in highlights if "\n" in passage_of(h)[1].strip())
    say("  with a note: %d, passage over more than one line: %d" % (with_note, over_lines))
    return page.get("count"), highlights


def notes(highlights):
    page = get_json("/api/v3/list/?category=note&limit=5")
    found = page.get("results") or []
    say("  count %s" % page.get("count"))
    by_id = dict((h.get("id"), h) for h in highlights)
    for n in found[:1]:
        say("  A note record (the fields that hold something):")
        show_record(n, 160, ("content", "text", "notes"), empty=False)
        parent = by_id.get(n.get("parent_id"))
        say("  its parent is one of the highlights above: %s" % bool(parent))
        if parent:
            say("    that highlight's notes field: %s" % short(parent.get("notes"), 300))


def look(highlight, parents):
    say("  A highlight record (the fields that hold something):")
    show_record(highlight, 160, PASSAGE_FIELDS + ("notes", "highlight_location", "html_content", "tags"), empty=False)
    parent_id = highlight.get("parent_id")
    if not parent_id:
        say("  It has no parent_id.")
        return
    if parent_id not in parents:
        found = get_json("/api/v3/list/?id=%s&withHtmlContent=true" % parent_id).get("results") or []
        parents[parent_id] = found[0] if found else None
        parent = parents[parent_id]
        if parent is None:
            say("  Its parent %s was not returned." % parent_id)
            return
        markup = parent.get("html_content") or ""
        say("  Its document: category %s, location %s, html %d characters, words %s, progress %s, parent %s"
            % (parent.get("category"), parent.get("location"), len(markup), parent.get("word_count"),
               parent.get("reading_progress"), parent.get("parent_id")))
        say("    tags      %s" % short(parent.get("tags"), 300))
        say("    notes     %s" % short(parent.get("notes"), 200))
        say("    html starts %s" % short(markup[:240], 300))
        say("    html tags used %s" % " ".join(sorted(set(t.lower() for t in re.findall(r"<([a-zA-Z0-9]+)", markup)))[:70]))
        picture = re.search(r"<img\b[^>]*>", markup)
        say("    first picture %s" % short(picture.group(0) if picture else None, 300))
    parent = parents[parent_id]
    if parent is None:
        return
    page = Page(parent.get("html_content") or "")
    text = page.text
    say("  Where it sits (the document's text is %d characters, %d with spaces squeezed):"
        % (len(text), len(squeeze(text))))
    say("    highlight_offset %s" % short(highlight.get("highlight_offset")))
    shown = False
    for field in PASSAGE_FIELDS:
        passage = highlight.get(field)
        if not isinstance(passage, str) or not passage.strip():
            continue
        say("    %s, %d characters: as it is %s; spaces squeezed %s; loosely %s"
            % (field, len(passage), places(text, passage), places(squeeze(text), squeeze(passage)),
               places(loose(text), loose(passage))))
        if shown:
            continue
        at = text.find(passage)
        if at >= 0:
            shown = True
            say("    the html there: %s" % short(page.around(at, at + len(passage)), 1100))
            continue
        # Not found as it is: where it is loosely, and where the two texts part.
        body, where = loose_map(text)
        wanted = loose(passage)
        start = -1
        for length in (len(wanted), 25, 12):
            if start < 0:
                start = body.find(wanted[:length])
        if start < 0:
            say("    not in the document's text, its first 12 characters neither")
            continue
        shown = True
        raw = where[start]
        written = passage.lstrip()
        n = first_difference(text[raw:], written)
        say("    loosely it starts at %d of the text. As written the two part after %d characters:" % (raw, n))
        say("      the highlight has %s" % short(written[max(0, n - 30):n + 40], 300))
        say("      the document has  %s" % short(text[raw + max(0, n - 30):raw + n + 40], 300))
        say("    the html there: %s" % short(page.around(raw, raw + len(written)), 1100))


def other_kinds():
    for category in ("pdf", "epub"):
        page = get_json("/api/v3/list/?category=%s&limit=1&withHtmlContent=true" % category)
        found = page.get("results") or []
        say("  %s: count %s" % (category, page.get("count")))
        for d in found:
            markup = d.get("html_content") or ""
            say("    in %s, html %d characters, words %s, progress %s, source %s"
                % (d.get("location"), len(markup), d.get("word_count"), d.get("reading_progress"), short(d.get("source"))))
            say("    html starts %s" % short(markup[:200], 260))


def parent_filter(count, highlights):
    parent_id = next((h.get("parent_id") for h in highlights if h.get("parent_id")), None)
    if not parent_id:
        say("  No highlight with a parent to ask with.")
        return
    here = sum(1 for h in highlights if h.get("parent_id") == parent_id)
    one = get_json("/api/v3/list/?category=highlight&limit=1&parent_id=%s" % parent_id)
    say("  count with parent_id filter: %s (all highlights: %s; that document has %d among the ones listed)"
        % (one.get("count"), count, here))


def tags():
    page = get_json("/api/v3/tags/")
    results = page.get("results") or []
    say("  count %s, first: %s" % (page.get("count"), short(results[:5], 300)))


def main():
    global token
    token = (os.environ.get("READWISE_TOKEN") or getpass.getpass("Readwise access token (not shown): ")).strip()
    if not token or re.search(r'["\\\s]', token):
        sys.exit("That does not look like a token.")

    say("Readwise probe, %s" % time.strftime("%Y-%m-%d %H:%M"))
    status, _, err = call("/api/v2/auth/")
    say("1. Token check: HTTP %s (204 means it works) %s" % (status, err[:200]))
    if status != 204:
        sys.exit("Stopping: the token was not accepted.")

    guarded("2. The inbox (location new)", inbox)
    count, highlights = guarded("3. Highlights (category highlight), newest first", list_highlights) or (None, [])
    parents = {}
    for number, highlight in enumerate(pick(highlights), 1):
        guarded("4.%d A highlight and where it sits in its document" % number, look, highlight, parents)
    guarded("5. Notes (category note)", notes, highlights)
    guarded("6. PDFs and EPUBs: do they come with text?", other_kinds)
    guarded("7. Can highlights be asked for one document? (an undocumented filter, may be ignored)",
            parent_filter, count, highlights)
    guarded("8. Tags", tags)

    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print("\nWritten to %s (%d characters). Read it, then send it." % (OUT, sum(len(line) + 1 for line in lines)))


if __name__ == "__main__":
    main()
