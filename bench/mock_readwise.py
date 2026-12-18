#!/usr/bin/env python3
"""A stand-in for the Readwise Reader API (https://readwise.io/reader_api),
for the kobo-readwise bench. Python 3 standard library only.

Two listeners share one in-memory library:
  - the API over HTTPS (certificate for "localhost" from bench/setup.sh),
    what the plugin talks to;
  - the same handler over plain HTTP on 127.0.0.1, for scenarios and curl
    (control endpoints /__*, and the API too).

  python3 bench/mock_readwise.py [--fixture basic] [--port 0] [--control-port 0]
        [--cert work/tls/server.pem --key work/tls/server.key] [--no-tls]
        [--token bench-token] [--ready-file path]

With --ready-file it writes {"api_url", "control_url", "pid"} once both
listeners accept connections. See bench/README.md for what it imitates.
"""

import argparse
import base64
import copy
import datetime as dt
import html
import html.parser
import json
import os
import re
import ssl
import struct
import sys
import threading
import time
import urllib.parse
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BENCH = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(BENCH, "fixtures")

LOCATIONS_LIST = ("new", "later", "shortlist", "archive", "feed")
LOCATIONS_SET = ("new", "later", "archive", "feed")
CATEGORIES = ("article", "email", "rss", "highlight", "note", "pdf", "epub", "tweet", "video")
# Documented per-token limits, requests per minute.
RATE_LIMITS = {"list": 20, "save": 50, "update": 50, "bulk_update": 20, "delete": 20, "tags": 20, "auth": 240}

DOC_UPDATE_KEYS = {"title", "author", "summary", "language", "published_date", "image_url", "seen",
                   "reading_progress", "location", "category", "tags", "notes"}
HIGHLIGHT_UPDATE_KEYS = {"notes", "tags"}
HIGHLIGHT_SAVE_KEYS = {"category", "content", "notes", "parent_id", "saved_using", "tags"}
DOC_SAVE_KEYS = {"url", "html", "should_clean_html", "title", "author", "summary", "language",
                 "published_date", "image_url", "location", "category", "saved_using", "tags", "notes"}


# ---------------------------------------------------------------- text

BLOCK_TAGS = {"p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "ul", "ol", "blockquote", "pre",
              "figure", "figcaption", "section", "article", "header", "footer", "br", "tr", "table",
              "hr", "dt", "dd", "dl", "aside", "main", "nav", "picture", "body", "html"}
SKIP_TAGS = {"script", "style", "head", "title", "noscript"}


class _TextExtractor(html.parser.HTMLParser):
    """The document's plain text: text of each block, whitespace collapsed
    (kept inside pre), blocks separated by one newline."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out = []
        self.skip = 0
        self.pre = 0

    def _newline(self):
        if self.out and not self.out[-1].endswith("\n"):
            # drop trailing spaces of the block
            self.out[-1] = self.out[-1].rstrip(" ")
            self.out.append("\n")

    def handle_starttag(self, tag, attrs):
        if tag in SKIP_TAGS:
            self.skip += 1
        elif tag in BLOCK_TAGS:
            self._newline()
        if tag == "pre":
            self.pre += 1

    def handle_startendtag(self, tag, attrs):
        if tag in BLOCK_TAGS:
            self._newline()

    def handle_endtag(self, tag):
        if tag in SKIP_TAGS:
            self.skip = max(0, self.skip - 1)
        elif tag in BLOCK_TAGS:
            self._newline()
        if tag == "pre":
            self.pre = max(0, self.pre - 1)

    def handle_data(self, data):
        if self.skip:
            return
        if not self.pre:
            data = re.sub(r"[ \t\r\n\f]+", " ", data)
            if not self.out or self.out[-1].endswith("\n") or self.out[-1].endswith(" "):
                data = data.lstrip(" ")
        if data:
            self.out.append(data)


def plain_text(html_content):
    p = _TextExtractor()
    p.feed(html_content or "")
    p.close()
    return "".join(p.out).strip("\n ")


def _normalize(s):
    """Whitespace runs (Unicode whitespace, so also no-break space) become
    one space. Returns the normalized string and, for each of its
    characters, the index of the character it came from."""
    out, idx = [], []
    in_space = False
    for i, ch in enumerate(s):
        if ch.isspace():
            if not in_space:
                out.append(" ")
                idx.append(i)
            in_space = True
        else:
            out.append(ch)
            idx.append(i)
            in_space = False
    return "".join(out), idx


def find_passage(text, passage, occurrence=1):
    """Character offset in `text` of the occurrence-th match of `passage`,
    whitespace differences ignored, everything else exact. None when not
    found."""
    hay, idx = _normalize(text)
    needle, _ = _normalize(passage.strip())
    if not needle:
        return None
    start = 0
    for _ in range(occurrence):
        pos = hay.find(needle, start)
        if pos < 0:
            return None
        start = pos + 1
    return idx[pos]


def same_passage(a, b):
    return _normalize((a or "").strip())[0] == _normalize((b or "").strip())[0]


# ---------------------------------------------------------------- time, ids

_clock_lock = threading.Lock()
_last_time = [0.0]


def now_iso():
    """Strictly increasing UTC timestamps, microseconds, like Reader's."""
    with _clock_lock:
        t = max(time.time(), _last_time[0] + 0.001)
        _last_time[0] = t
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).isoformat()


def parse_iso(s):
    s = s.strip().replace("Z", "+00:00")
    d = dt.datetime.fromisoformat(s)
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    return d


_id_counter = [0]


def new_id():
    _id_counter[0] += 1
    return "01mock%020d" % (int(time.time() * 1000) * 1000 + _id_counter[0])


def tag_key(name):
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or name


def tags_object(names, old=None):
    old = old or {}
    out = {}
    for name in names:
        key = tag_key(name)
        prev = old.get(key)
        out[key] = {"name": name, "type": "manual",
                    "created": prev["created"] if prev else int(time.time() * 1000)}
    return out


# ---------------------------------------------------------------- pictures

def png_bytes(width, height, rgb):
    raw = b"".join(b"\x00" + bytes(rgb) * width for _ in range(height))

    def chunk(kind, data):
        c = struct.pack(">I", len(data)) + kind + data
        return c + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def picture(name):
    """Any /img/<name>.png: a flat picture. Size from a WxH in the name
    (hero-640x360.png), else 320x200; colour from the name."""
    m = re.search(r"(\d+)x(\d+)", name)
    w, h = (int(m.group(1)), int(m.group(2))) if m else (320, 200)
    w, h = max(1, min(w, 2000)), max(1, min(h, 2000))
    c = zlib.crc32(name.encode())
    rgb = (64 + (c & 0x7F), 64 + ((c >> 8) & 0x7F), 64 + ((c >> 16) & 0x7F))
    return png_bytes(w, h, rgb)


# ---------------------------------------------------------------- library

class Library:
    def __init__(self, base_url):
        self.base_url = base_url
        self.lock = threading.RLock()
        self.tokens = {"bench-token"}
        self.reset_config()
        self.docs = {}
        self.note_ids = {}  # highlight id -> the id of its note document
        self.order = []
        self.log = []

    def reset_config(self):
        self.config = {
            "rate_limit": False,        # documented per-minute limits on
            "limits": dict(RATE_LIMITS),
            "retry_after": 3,           # seconds in Retry-After
            "force_429": 0,             # next N API requests answer 429
            "fail": [],                 # [{"path": "/api/v3/list/", "method": "GET", "status": 500, "count": 1}]
            "delay": 0.0,               # seconds before each API answer
        }
        self.hits = {}

    # -- fixtures

    def load(self, spec):
        """spec: a fixture name (fixtures/<name>.json) or the fixture itself."""
        if isinstance(spec, str):
            with open(os.path.join(FIXTURES, spec + ".json"), encoding="utf-8") as f:
                spec = json.load(f)
        with self.lock:
            self.docs, self.order, self.log, self.note_ids = {}, [], [], {}
            for d in spec.get("documents", []):
                self._add_fixture_doc(d)
            for h in spec.get("highlights", []):
                doc = self.make_highlight(h["parent_id"], h["content"], h.get("notes", ""),
                                          h.get("tags", []), h.get("occurrence", 1), h.get("id"),
                                          h.get("created_at"), h.get("offset_shift", 0),
                                          h.get("source", "reader-mobile-app"), h.get("located", True))
                if isinstance(doc, str):
                    raise ValueError("fixture highlight %r: %s" % (h.get("id"), doc))

    def _add_fixture_doc(self, d):
        d = dict(d)
        if "html_file" in d:
            with open(os.path.join(FIXTURES, d.pop("html_file")), encoding="utf-8") as f:
                d["html_content"] = f.read()
        if d.get("html_content"):
            d["html_content"] = d["html_content"].replace("{BASE}", self.base_url)
        if d.get("image_url"):
            d["image_url"] = d["image_url"].replace("{BASE}", self.base_url)
        t = d.pop("time", None) or now_iso()
        doc_id = d.get("id") or new_id()
        doc = self.blank_doc(doc_id, t)
        tags = d.pop("tags", [])
        doc.update(d)
        doc["tags"] = tags_object(tags) if isinstance(tags, list) else tags
        if doc.get("word_count") is None and doc.get("html_content"):
            doc["word_count"] = len(plain_text(doc["html_content"]).split())
        if doc.get("word_count"):
            doc["reading_time"] = "%d mins" % max(1, round(doc["word_count"] / 238))
        self.docs[doc_id] = doc
        self.order.append(doc_id)
        return doc

    def blank_doc(self, doc_id, t):
        return {
            "id": doc_id,
            "url": "https://read.readwise.io/new/read/%s" % doc_id,
            "source_url": None, "title": None, "author": None, "source": "Reader add from import URL",
            "category": "article", "location": "new", "tags": {}, "site_name": None,
            "word_count": None, "reading_time": None, "listening_time": None,
            "created_at": t, "updated_at": t, "published_date": None, "notes": "", "summary": None,
            "image_url": None, "parent_id": None, "content": None, "highlight_offset": None,
            "highlight_location": None, "reading_progress": 0, "first_opened_at": None,
            "last_opened_at": None, "saved_at": t, "last_moved_at": t, "html_content": None,
        }

    # -- highlights

    def make_highlight(self, parent_id, content, notes="", tags=(), occurrence=1, doc_id=None, t=None,
                       offset_shift=0, source="reader-mobile-app", located=True):
        """Creates a highlight, shaped as a real account returns one
        (2026-12-18): the passage in content, no title or author, and an
        offset that is near the passage, not always on it (offset_shift).
        A highlight made with the browser extension has no
        highlight_location (located=False). Returns the document, or an
        error string."""
        parent = self.docs.get(parent_id)
        if not parent or parent["category"] in ("highlight", "note"):
            return "parent document %s not found" % parent_id
        text = plain_text(parent.get("html_content") or "")
        offset = find_passage(text, content, occurrence)
        if offset is None:
            return "passage not found in the document's content"
        offset = max(0, offset + offset_shift)
        t = t or now_iso()
        doc_id = doc_id or new_id()
        h = self.blank_doc(doc_id, t)
        h.update({
            "url": "https://read.readwise.io/read/%s" % doc_id,
            "source": source, "category": "highlight", "location": None, "parent_id": parent_id,
            "content": content, "notes": notes or "", "tags": tags_object(list(tags)),
            "highlight_offset": offset,
            "highlight_location": "0/1:%d,0/1:%d" % (offset, offset + len(content)) if located else None,
            "reading_progress": 0, "last_moved_at": t,
        })
        self.docs[doc_id] = h
        self.order.append(doc_id)
        self.sync_note(h)
        return h

    def sync_note(self, h):
        """Reader also lists a highlight's note as a document of category
        note whose parent is the highlight."""
        note_id = self.note_ids.get(h["id"])
        text = h.get("notes") or ""
        if not text:
            if note_id:
                self.docs.pop(note_id, None)
                self.order = [i for i in self.order if i in self.docs]
                del self.note_ids[h["id"]]
            return
        t = now_iso()
        if note_id is None:
            note_id = new_id()
            note = self.blank_doc(note_id, t)
            note.update({"url": "https://read.readwise.io/read/%s" % note_id, "source": h.get("source"),
                         "category": "note", "location": None, "parent_id": h["id"]})
            self.docs[note_id] = note
            self.order.append(note_id)
            self.note_ids[h["id"]] = note_id
        self.docs[note_id]["content"] = text
        self.docs[note_id]["updated_at"] = t

    def highlights_of(self, parent_id):
        return [d for d in self.docs.values() if d["category"] == "highlight" and d["parent_id"] == parent_id]

    # -- changes

    def touch(self, doc):
        doc["updated_at"] = now_iso()

    def apply_update(self, doc, body, strict=True):
        """Applies an update body. Returns an error string or None."""
        is_hl = doc["category"] == "highlight"
        allowed = HIGHLIGHT_UPDATE_KEYS if is_hl else DOC_UPDATE_KEYS
        if strict:
            bad = sorted(set(body) - allowed)
            if bad:
                if is_hl:
                    return "On a highlight only notes and tags can be updated, not: %s" % ", ".join(bad)
                return "Unknown field(s): %s" % ", ".join(bad)
        if "reading_progress" in body:
            rp = body["reading_progress"]
            if isinstance(rp, bool) or not isinstance(rp, (int, float)) or not (0 <= rp <= 1):
                return "reading_progress must be a number between 0 and 1"
            if doc["category"] == "pdf" and strict:
                return "reading_progress is not yet supported for PDFs"
        if "location" in body and body["location"] not in (LOCATIONS_SET if strict else LOCATIONS_LIST):
            return "location must be one of: %s" % ", ".join(LOCATIONS_SET)
        if "category" in body and body["category"] not in CATEGORIES:
            return "category must be one of: %s" % ", ".join(CATEGORIES)
        if "tags" in body and (not isinstance(body["tags"], list)
                               or not all(isinstance(x, str) for x in body["tags"])):
            return "tags must be a list of strings"
        if "notes" in body and not isinstance(body["notes"], str):
            return "notes must be a string"
        if "seen" in body and not isinstance(body["seen"], bool):
            return "seen must be a boolean"
        t = now_iso()
        for k, v in body.items():
            if k == "tags":
                doc["tags"] = tags_object(v, doc["tags"])
            elif k == "seen":
                if v:
                    doc["first_opened_at"] = doc["first_opened_at"] or t
                    doc["last_opened_at"] = t
                else:
                    doc["first_opened_at"] = doc["last_opened_at"] = None
            elif k == "location":
                if doc["location"] != v:
                    doc["last_moved_at"] = t
                doc["location"] = v
            else:
                doc[k] = v
        doc["updated_at"] = t
        if is_hl:
            self.sync_note(doc)
        return None

    def delete(self, doc_id):
        """Deleting a document also deletes its highlights and their notes."""
        doc = self.docs.pop(doc_id, None)
        if doc is None:
            return False
        for h in [doc] + self.highlights_of(doc_id):
            self.docs.pop(h["id"], None)
            self.docs.pop(self.note_ids.pop(h["id"], None), None)
        self.order = [i for i in self.order if i in self.docs]
        return True

    # -- views

    def public(self, doc, with_html):
        out = {k: v for k, v in doc.items() if k != "html_content"}
        if with_html:
            out["html_content"] = doc.get("html_content")
        return out

    def state(self):
        with self.lock:
            docs = []
            for i in self.order:
                d = copy.deepcopy(self.docs[i])
                if d.get("html_content"):
                    d["plain_text"] = plain_text(d["html_content"])
                docs.append(d)
            return {"documents": docs, "config": self.config, "log": self.log, "time": now_iso()}


# ---------------------------------------------------------------- HTTP

def encode_cursor(offset):
    return base64.urlsafe_b64encode(("o:%d" % offset).encode()).decode().rstrip("=")


def decode_cursor(c):
    try:
        s = base64.urlsafe_b64decode(c + "=" * (-len(c) % 4)).decode()
        if s.startswith("o:"):
            return int(s[2:])
    except Exception:
        pass
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "mock-readwise/1"
    protocol_version = "HTTP/1.1"
    lib = None  # set by main

    def log_message(self, fmt, *args):  # quiet; the request log is in /__state
        if os.environ.get("MOCK_VERBOSE"):
            sys.stderr.write("mock: " + (fmt % args) + "\n")

    # -- helpers

    def _send(self, status, body=None, headers=None, ctype="application/json"):
        data = b""
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, str(v))
        self.end_headers()
        if data and self.command != "HEAD":
            self.wfile.write(data)
        self._status = status

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        self._raw = raw
        if not raw:
            return {}
        return json.loads(raw.decode("utf-8"))

    def _record(self, body_obj):
        lib = self.lib
        with lib.lock:
            lib.log.append({
                "time": now_iso(), "method": self.command, "path": self._path,
                "query": self._query, "status": getattr(self, "_status", None),
                "body": body_obj, "authorized": getattr(self, "_authorized", None),
            })

    def _route(self):
        u = urllib.parse.urlsplit(self.path)
        self._path = u.path
        self._query = {k: v[-1] for k, v in urllib.parse.parse_qs(u.query, keep_blank_values=True).items()}
        body_obj = None
        try:
            if self.command in ("POST", "PATCH", "PUT", "DELETE"):
                try:
                    body_obj = self._body()
                except (ValueError, UnicodeDecodeError):
                    body_obj = {"_raw": self._raw.decode("utf-8", "replace")}
                    if not self._path.startswith("/__"):
                        self._send(400, {"detail": "JSON parse error"})
                        return
            if self._path.startswith("/__"):
                self._control(body_obj)
                return
            if self._path.startswith("/img/"):
                self._img()
                return
            self._api(body_obj)
        except Exception as e:  # a bug in the stand-in: say so loudly
            import traceback
            traceback.print_exc()
            self._send(500, {"detail": "mock error: %s" % e})
        finally:
            if self._path.startswith("/api/"):
                self._record(body_obj)

    do_GET = do_POST = do_PATCH = do_DELETE = do_PUT = do_HEAD = lambda self: self._route()

    # -- pictures

    def _img(self):
        name = os.path.basename(self._path)
        if not name.lower().endswith(".png"):
            self._send(404, {"detail": "only .png pictures are served"})
            return
        self._send(200, picture(name), ctype="image/png")

    # -- control

    def _control(self, body):
        lib = self.lib
        p = self._path.rstrip("/")
        if p == "/__reset" and self.command == "POST":
            spec = body if body else "basic"
            if isinstance(body, dict) and "fixture" in body:
                spec = body["fixture"]
            lib.reset_config()
            if isinstance(body, dict) and "tokens" in body:
                lib.tokens = set(body["tokens"])
            try:
                lib.load(spec)
            except (OSError, ValueError, KeyError) as e:
                self._send(400, {"detail": str(e)})
                return
            self._send(200, {"ok": True, "documents": len(lib.docs)})
        elif p == "/__state" and self.command == "GET":
            self._send(200, lib.state())
        elif p == "/__log" and self.command == "GET":
            self._send(200, lib.log)
        elif p == "/__log" and self.command == "DELETE":
            with lib.lock:
                lib.log = []
            self._send(200, {"ok": True})
        elif p == "/__config" and self.command == "POST":
            with lib.lock:
                for k, v in (body or {}).items():
                    if k not in lib.config:
                        self._send(400, {"detail": "unknown config key %s" % k})
                        return
                    lib.config[k] = v
            self._send(200, lib.config)
        elif p == "/__set" and self.command == "POST":
            self._control_set(body or {})
        else:
            self._send(404, {"detail": "unknown control endpoint"})

    def _control_set(self, body):
        """Changes made as if by the owner in Reader. One of:
          {"id": "<doc>", "fields": {"reading_progress": 0.4, "location": "archive",
                                     "tags": ["a"], "notes": "..."}}
          {"new_highlight": {"parent_id", "content", "notes", "occurrence", "id"}}
          {"delete": "<id>"}
          {"new_document": {... as in a fixture ...}}
        """
        lib = self.lib
        with lib.lock:
            if "new_highlight" in body:
                h = body["new_highlight"]
                doc = lib.make_highlight(h["parent_id"], h["content"], h.get("notes", ""),
                                         h.get("tags", []), h.get("occurrence", 1), h.get("id"))
                if isinstance(doc, str):
                    self._send(400, {"detail": doc})
                else:
                    self._send(200, doc)
            elif "delete" in body:
                ok = lib.delete(body["delete"])
                self._send(200 if ok else 404, {"ok": ok})
            elif "new_document" in body:
                doc = lib._add_fixture_doc(body["new_document"])
                self._send(200, lib.public(doc, False))
            elif "id" in body:
                doc = lib.docs.get(body["id"])
                if not doc:
                    self._send(404, {"detail": "no such document"})
                    return
                err = lib.apply_update(doc, body.get("fields", {}), strict=False)
                if err:
                    self._send(400, {"detail": err})
                else:
                    self._send(200, lib.public(doc, False))
            else:
                self._send(400, {"detail": "nothing to do"})

    # -- API

    def _authorize(self):
        auth = self.headers.get("Authorization") or ""
        m = re.match(r"^Token\s+(\S+)$", auth)
        self._authorized = bool(m and m.group(1) in self.lib.tokens)
        if not self._authorized:
            self._send(401, {"detail": "Invalid token."})
        return self._authorized

    def _limited(self, bucket):
        """Answers 429 when a forced, injected or rate limit says so."""
        lib = self.lib
        cfg = lib.config
        with lib.lock:
            if cfg.get("delay"):
                time.sleep(float(cfg["delay"]))
            for f in cfg.get("fail", []):
                if f.get("count", 1) <= 0:
                    continue
                if f.get("path") and f["path"] != self._path and not self._path.startswith(f["path"]):
                    continue
                if f.get("method") and f["method"] != self.command:
                    continue
                f["count"] = f.get("count", 1) - 1
                self._send(int(f.get("status", 500)), f.get("body", {"detail": "injected failure"}),
                           headers=f.get("headers"))
                return True
            if cfg.get("force_429", 0) > 0:
                cfg["force_429"] -= 1
                self._send(429, {"detail": "Request was throttled."}, {"Retry-After": cfg["retry_after"]})
                return True
            if cfg.get("rate_limit"):
                now = time.time()
                hits = [t for t in lib.hits.get(bucket, []) if now - t < 60]
                limit = cfg["limits"].get(bucket, 1000)
                if len(hits) >= limit:
                    lib.hits[bucket] = hits
                    retry = max(1, int(60 - (now - hits[0])) + 1) if cfg.get("retry_after") is None \
                        else cfg["retry_after"]
                    self._send(429, {"detail": "Request was throttled. Expected available in %s seconds." % retry},
                               {"Retry-After": retry})
                    return True
                hits.append(now)
                lib.hits[bucket] = hits
        return False

    def _api(self, body):
        p = self._path
        m_cmd = self.command
        routes = [
            ("GET", r"^/api/v2/auth/?$", "auth", self.api_auth),
            ("GET", r"^/api/v3/list/?$", "list", self.api_list),
            ("POST", r"^/api/v3/save/?$", "save", self.api_save),
            ("PATCH", r"^/api/v3/update/([^/]+)/?$", "update", self.api_update),
            ("PATCH", r"^/api/v3/bulk_update/?$", "bulk_update", self.api_bulk_update),
            ("DELETE", r"^/api/v3/delete/([^/]+)/?$", "delete", self.api_delete),
            ("GET", r"^/api/v3/tags/?$", "tags", self.api_tags),
        ]
        path_known = False
        for method, pattern, bucket, fn in routes:
            m = re.match(pattern, p)
            if not m:
                continue
            path_known = True
            if method != m_cmd:
                continue
            if not self._authorize():
                return
            if self._limited(bucket):
                return
            with self.lib.lock:
                fn(body, *m.groups())
            return
        if path_known:
            self._send(405, {"detail": 'Method "%s" not allowed.' % m_cmd})
        else:
            self._send(404, {"detail": "Not found."})

    def api_auth(self, body):
        self._send(204)

    def api_list(self, body):
        lib, q = self.lib, self._query
        docs = [lib.docs[i] for i in lib.order]
        if "id" in q:
            docs = [d for d in docs if d["id"] == q["id"]]
        if "location" in q:
            if q["location"] not in LOCATIONS_LIST:
                self._send(400, {"detail": "location must be one of: %s" % ", ".join(LOCATIONS_LIST)})
                return
            docs = [d for d in docs if d["location"] == q["location"]]
        if "category" in q:
            if q["category"] not in CATEGORIES:
                self._send(400, {"detail": "category must be one of: %s" % ", ".join(CATEGORIES)})
                return
            docs = [d for d in docs if d["category"] == q["category"]]
        if "updatedAfter" in q:
            try:
                after = parse_iso(q["updatedAfter"])
            except ValueError:
                self._send(400, {"detail": "updatedAfter must be an ISO 8601 date"})
                return
            docs = [d for d in docs if parse_iso(d["updated_at"]) > after]
        tags = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query, keep_blank_values=True).get("tag")
        for t in (tags or [])[:5]:
            if t:
                docs = [d for d in docs if t in d["tags"]]
            else:  # ?tag= : untagged documents
                docs = [d for d in docs if not d["tags"]]
        limit = 100
        if "limit" in q:
            try:
                limit = int(q["limit"])
            except ValueError:
                limit = -1
            if not (1 <= limit <= 100):
                self._send(400, {"detail": "limit must be between 1 and 100"})
                return
        with_html = q.get("withHtmlContent", "false").lower()
        if with_html not in ("true", "false"):
            self._send(400, {"detail": "withHtmlContent must be true or false"})
            return
        # Newest change first, as Reader lists.
        docs.sort(key=lambda d: (d["updated_at"], d["id"]), reverse=True)
        offset = 0
        if q.get("pageCursor"):
            offset = decode_cursor(q["pageCursor"])
            if offset is None:
                self._send(400, {"detail": "invalid pageCursor"})
                return
        page = docs[offset:offset + limit]
        nxt = encode_cursor(offset + limit) if offset + limit < len(docs) else None
        self._send(200, {"count": len(docs), "nextPageCursor": nxt,
                         "results": [lib.public(d, with_html == "true") for d in page]})

    def api_save(self, body):
        lib = self.lib
        if not isinstance(body, dict):
            self._send(400, {"detail": "expected a JSON object"})
            return
        if "parent_id" in body:
            bad = sorted(set(body) - HIGHLIGHT_SAVE_KEYS)
            if bad:
                self._send(400, {"detail": "With parent_id only %s are accepted, not: %s"
                                 % (", ".join(sorted(HIGHLIGHT_SAVE_KEYS)), ", ".join(bad))})
                return
            if body.get("category", "highlight") != "highlight":
                self._send(400, {"detail": "parent_id implies category highlight"})
                return
            content = body.get("content")
            if not isinstance(content, str) or not content.strip():
                self._send(400, {"content": ["This field is required when parent_id is set."]})
                return
            parent = lib.docs.get(body["parent_id"])
            if not parent or parent["category"] in ("highlight", "note"):
                self._send(400, {"parent_id": ["Document %s not found." % body["parent_id"]]})
                return
            for h in lib.highlights_of(parent["id"]):
                if same_passage(h["content"], content):
                    if "notes" in body:
                        h["notes"] = body["notes"] or ""
                        lib.touch(h)
                        lib.sync_note(h)
                    self._send(200, lib.public(h, False))
                    return
            h = lib.make_highlight(parent["id"], content, body.get("notes", ""), body.get("tags", []))
            if isinstance(h, str):
                self._send(400, {"content": ["The passage was not found in the document: %s" % h]})
                return
            self._send(201, {"id": h["id"], "url": h["url"]})
            return
        bad = sorted(set(body) - DOC_SAVE_KEYS)
        if bad:
            self._send(400, {"detail": "Unknown field(s): %s" % ", ".join(bad)})
            return
        if not body.get("url"):
            self._send(400, {"url": ["This field is required."]})
            return
        for d in lib.docs.values():
            if d.get("source_url") == body["url"] and d["category"] != "highlight":
                self._send(200, {"id": d["id"], "url": d["url"]})
                return
        spec = {k: body[k] for k in ("title", "author", "summary", "image_url", "category", "notes",
                                     "published_date") if k in body}
        # Reader fetches the page and parses it; here its title and text
        # are made up, and there at once.
        page = urllib.parse.urlsplit(body["url"])
        spec.setdefault("title", (page.netloc + page.path).rstrip("/"))
        spec.update({"source_url": body["url"], "location": body.get("location", "new"),
                     "tags": body.get("tags", []), "source": body.get("saved_using") or "Reader API",
                     "html_content": body.get("html") or "<p>The page at %s, as Reader would have parsed it.</p>"
                                     % html.escape(body["url"])})
        doc = lib._add_fixture_doc(spec)
        self._send(201, {"id": doc["id"], "url": doc["url"]})

    def api_update(self, body, doc_id):
        lib = self.lib
        doc = lib.docs.get(doc_id)
        if not doc:
            self._send(404, {"detail": "Not found."})
            return
        if not isinstance(body, dict):
            self._send(400, {"detail": "expected a JSON object"})
            return
        if doc["category"] == "note":
            self._send(400, {"detail": "Notes cannot be updated directly: update notes on their highlight."})
            return
        err = lib.apply_update(doc, body)
        if err:
            self._send(400, {"detail": err})
            return
        self._send(200, {"id": doc["id"], "url": doc["url"]})

    def api_bulk_update(self, body):
        lib = self.lib
        ups = body.get("updates") if isinstance(body, dict) else None
        if not isinstance(ups, list) or len(ups) > 50:
            self._send(400, {"detail": "updates must be a list of at most 50 items"})
            return
        results, failed = [], False
        for item in ups:
            item = dict(item)
            doc = lib.docs.get(item.pop("id", None))
            if not doc:
                results.append({"id": None, "success": False, "error": "Document not found"})
                failed = True
                continue
            err = lib.apply_update(doc, item)
            results.append({"id": doc["id"], "success": err is None, **({"error": err} if err else {})})
            failed = failed or err is not None
        self._send(207 if failed else 200, {"results": results})

    def api_delete(self, body, doc_id):
        if not self.lib.delete(doc_id):
            self._send(404, {"detail": "Not found."})
            return
        self._send(204)

    def api_tags(self, body):
        seen = {}
        for d in self.lib.docs.values():
            for k, v in d["tags"].items():
                seen.setdefault(k, v["name"])
        results = [{"key": k, "name": seen[k]} for k in sorted(seen)]
        self._send(200, {"count": len(results), "nextPageCursor": None, "results": results})


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        # A client that refuses our certificate (as it should without the
        # bench CA) or hangs up is not an error of the stand-in.
        exc = sys.exc_info()[1]
        if isinstance(exc, (ssl.SSLError, ConnectionError, TimeoutError)):
            if os.environ.get("MOCK_VERBOSE"):
                sys.stderr.write("mock: %s: %s\n" % (client_address, exc))
            return
        super().handle_error(request, client_address)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--fixture", default="basic")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0, help="HTTPS API port (0: any free port)")
    ap.add_argument("--control-port", type=int, default=0, help="plain HTTP port (0: any free port)")
    ap.add_argument("--cert", default=os.path.join(BENCH, "work", "tls", "server.pem"))
    ap.add_argument("--key", default=os.path.join(BENCH, "work", "tls", "server.key"))
    ap.add_argument("--no-tls", action="store_true", help="serve the API port as plain HTTP too")
    ap.add_argument("--token", action="append", help="accepted token (repeatable), default bench-token")
    ap.add_argument("--ready-file")
    args = ap.parse_args()

    api = Server((args.host, args.port), Handler)
    scheme = "http"
    if not args.no_tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(args.cert, args.key)
        # Handshake in the request thread, so a stalled client blocks nobody.
        api.socket = ctx.wrap_socket(api.socket, server_side=True, do_handshake_on_connect=False)
        scheme = "https"
    control = Server((args.host, args.control_port), Handler)

    api_url = "%s://localhost:%d" % (scheme, api.server_address[1])
    control_url = "http://127.0.0.1:%d" % control.server_address[1]
    lib = Library(api_url)
    if args.token:
        lib.tokens = set(args.token)
    lib.load(args.fixture)
    Handler.lib = lib

    for srv in (api, control):
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    info = {"api_url": api_url, "control_url": control_url, "pid": os.getpid()}
    if args.ready_file:
        tmp = args.ready_file + ".tmp"
        with open(tmp, "w") as f:
            json.dump(info, f)
        os.replace(tmp, args.ready_file)
    print("mock-readwise: API %s, control %s, fixture %s" % (api_url, control_url, args.fixture), flush=True)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
