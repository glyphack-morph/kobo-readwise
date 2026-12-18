#!/usr/bin/env python3
"""
Asks your Readwise Reader account a few read-only questions and writes the
answers to readwise-probe.txt, so the plugin can be matched to what the API
really returns. It changes nothing in your account.

Run it on your own computer:

    python3 readwise_probe.py

It asks for your access token (https://readwise.io/access_token) without
showing it. The token is used only for the requests to readwise.io: it is
not written to the report or to any file.

The report holds the titles of up to ten inbox documents and the text of up
to three of your highlights. Read it before you send it to anyone.

Needs Python 3 and the curl command (both come with macOS).
"""

import getpass
import html
import html.parser
import json
import re
import subprocess
import sys
import time

BASE = "https://readwise.io"
OUT = "readwise-probe.txt"
PAUSE = 3.2  # the list endpoint allows 20 requests a minute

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
    done = subprocess.run(
        ["curl", "-K", "-"], input=config.encode(), capture_output=True, timeout=90
    )
    text = done.stdout.decode("utf-8", "replace")
    body, _, code = text.rpartition("\n")
    time.sleep(PAUSE)
    return int(code) if code.isdigit() else 0, body, done.stderr.decode("utf-8", "replace")


def get_json(path):
    status, body, err = call(path)
    if status != 200:
        say("  GET %s -> HTTP %s %s %s" % (path, status, body[:200], err[:200]))
        return None
    try:
        return json.loads(body)
    except ValueError as e:
        say("  GET %s -> not JSON: %s" % (path, e))
        return None


def short(value, limit=300):
    text = json.dumps(value, ensure_ascii=False)
    if len(text) > limit:
        return text[:limit] + " ...(%d characters)" % len(text)
    return text


def show_record(record, limit=300):
    for key in sorted(record):
        say("    %-20s %s" % (key, short(record[key], limit)))


class Text(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.skip = 0

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style"):
            self.skip += 1

    def handle_endtag(self, tag):
        if tag in ("script", "style") and self.skip:
            self.skip -= 1

    def handle_data(self, data):
        if not self.skip:
            self.parts.append(data)


def plain(markup):
    parser = Text()
    parser.feed(markup or "")
    return "".join(parser.parts)


def squeeze(text):
    return re.sub(r"\s+", " ", text or "").strip()


def main():
    global token
    token = getpass.getpass("Readwise access token (not shown): ").strip()
    if not token or re.search(r'["\\\s]', token):
        sys.exit("That does not look like a token.")

    say("Readwise probe, %s" % time.strftime("%Y-%m-%d %H:%M"))
    status, _, err = call("/api/v2/auth/")
    say("1. Token check: HTTP %s (204 means it works) %s" % (status, err[:200]))
    if status != 204:
        sys.exit("Stopping: the token was not accepted.")

    say("")
    say("2. How many documents each place holds")
    for location in ("new", "later", "shortlist", "archive", "feed"):
        page = get_json("/api/v3/list/?location=%s&limit=1" % location)
        if page is not None:
            say("  %-10s %s" % (location, page.get("count")))

    say("")
    say("3. The inbox (location new)")
    inbox = get_json("/api/v3/list/?location=new&limit=100")
    documents = (inbox or {}).get("results") or []
    kinds = {}
    for d in documents:
        kinds[d.get("category")] = kinds.get(d.get("category"), 0) + 1
    say("  count %s, on this page %d, by type %s" % ((inbox or {}).get("count"), len(documents), kinds))
    for d in documents[:10]:
        say(
            "  %-8s words %-6s progress %-6s parent %s  %s"
            % (d.get("category"), d.get("word_count"), d.get("reading_progress"),
               d.get("parent_id"), (d.get("title") or "")[:50])
        )
    if documents:
        say("  One whole record:")
        show_record(documents[0])

    say("")
    say("4. Highlights (category highlight)")
    found = get_json("/api/v3/list/?category=highlight&limit=5&withHtmlContent=true")
    highlights = (found or {}).get("results") or []
    say("  count %s" % (found or {}).get("count"))
    for h in highlights[:3]:
        say("  A highlight record:")
        show_record(h, 500)

    say("")
    say("5. Notes (category note)")
    notes = get_json("/api/v3/list/?category=note&limit=3")
    say("  count %s" % (notes or {}).get("count"))
    for n in ((notes or {}).get("results") or [])[:1]:
        say("  A note record:")
        show_record(n)

    say("")
    say("6. Where each highlight sits in its document")
    for h in highlights[:3]:
        parent_id = h.get("parent_id")
        if not parent_id:
            continue
        page = get_json("/api/v3/list/?id=%s&withHtmlContent=true" % parent_id)
        parents = (page or {}).get("results") or []
        if not parents:
            say("  parent %s: not returned" % parent_id)
            continue
        parent = parents[0]
        markup = parent.get("html_content") or ""
        text = plain(markup)
        passage = h.get("content") or plain(h.get("html_content") or "") or h.get("title") or ""
        say("  highlight %s on a %s, html %d bytes, plain text %d characters"
            % (h.get("id"), parent.get("category"), len(markup), len(text)))
        say("    highlight_offset   %s" % short(h.get("highlight_offset")))
        say("    highlight_location %s" % short(h.get("highlight_location")))
        say("    passage length %d, found as is at %d, found with spaces squeezed at %d (in %d)"
            % (len(passage), text.find(passage), squeeze(text).find(squeeze(passage)), len(squeeze(text))))
        say("    html starts: %s" % short(markup[:200], 260))
        say("    html tags used: %s" % sorted(set(re.findall(r"<([a-zA-Z0-9]+)", markup)))[:60])

    say("")
    say("7. Can highlights be asked for one document? (an undocumented filter, may be ignored)")
    if highlights and highlights[0].get("parent_id"):
        one = get_json("/api/v3/list/?category=highlight&limit=1&parent_id=%s" % highlights[0]["parent_id"])
        say("  count with parent_id filter: %s (all highlights: %s)"
            % ((one or {}).get("count"), (found or {}).get("count")))

    say("")
    say("8. Tags")
    tags = get_json("/api/v3/tags/")
    results = (tags or {}).get("results") or []
    say("  count %s, first: %s" % ((tags or {}).get("count"), short(results[:5])))

    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print("\nWritten to %s. Read it, then send it." % OUT)


if __name__ == "__main__":
    main()
