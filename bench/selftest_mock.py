#!/usr/bin/env python3
"""Self-test of the stand-in Readwise server: starts it on free ports, checks
every endpoint over HTTPS with the bench CA, stops it.

  python3 bench/selftest_mock.py      (after bench/setup.sh)
"""
import json
import os
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

BENCH = os.path.dirname(os.path.abspath(__file__))
CA = os.path.join(BENCH, "work", "tls", "ca.pem")
TOKEN = "bench-token"
failures = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        failures.append(what)


class Client:
    def __init__(self, base, ctx=None):
        self.base, self.ctx = base, ctx

    def call(self, method, path, body=None, token=TOKEN):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        if token:
            req.add_header("Authorization", "Token " + token)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, context=self.ctx, timeout=10) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw and r.headers.get_content_type() == "application/json"
                                  else raw), r.headers
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                raw = json.loads(raw)
            except ValueError:
                pass
            return e.code, raw, e.headers


def main():
    tmp = tempfile.mkdtemp(prefix="mock-selftest-")
    ready = os.path.join(tmp, "ready.json")
    proc = subprocess.Popen([sys.executable, "-I", os.path.join(BENCH, "mock_readwise.py"),
                             "--ready-file", ready], stdout=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if os.path.exists(ready):
                break
            time.sleep(0.05)
        info = json.load(open(ready))
        ctx = ssl.create_default_context(cafile=CA)  # checks certificate and host name
        api = Client(info["api_url"], ctx)
        ctl = Client(info["control_url"])

        # TLS: a client without the bench CA must refuse the certificate.
        try:
            urllib.request.urlopen(info["api_url"] + "/api/v2/auth/", context=ssl.create_default_context(),
                                   timeout=5)
            check(False, "TLS refused without the bench CA")
        except urllib.error.URLError as e:
            check("CERTIFICATE_VERIFY_FAILED" in str(e), "TLS refused without the bench CA")

        s, _, _ = api.call("GET", "/api/v2/auth/")
        check(s == 204, "auth with token: 204")
        s, _, _ = api.call("GET", "/api/v2/auth/", token="wrong")
        check(s == 401, "auth with a wrong token: 401")
        s, _, _ = api.call("GET", "/api/v3/list/", token=None)
        check(s == 401, "list without token: 401")

        s, b, _ = api.call("GET", "/api/v3/list/?location=new")
        ids = [d["id"] for d in b["results"]]
        check(s == 200 and set(ids) == {"doc_small_tools", "doc_cafe", "doc_canal", "doc_email", "doc_video"},
              "list location=new: the inbox, no highlights")
        check(all("html_content" not in d for d in b["results"]), "list without withHtmlContent: no html_content")
        d0 = b["results"][0]
        for k in ("id", "url", "source_url", "title", "author", "category", "location", "tags", "site_name",
                  "word_count", "created_at", "updated_at", "notes", "summary", "image_url", "parent_id",
                  "highlight_offset", "highlight_location", "reading_progress", "first_opened_at",
                  "last_opened_at", "saved_at", "last_moved_at"):
            check(k in d0, "document field " + k)
        s, b, _ = api.call("GET", "/api/v3/list/?id=doc_small_tools&withHtmlContent=true")
        doc = b["results"][0]
        check(b["count"] == 1 and "std::vector&lt;T&gt;" in doc["html_content"], "list id + withHtmlContent")
        check(doc["tags"].get("unix-tools", {}).get("name") == "Unix tools", "tags object keyed by tag key")
        check(info["api_url"] + "/img/" in doc["html_content"], "picture URLs point at the stand-in")
        s, b, _ = api.call("GET", "/api/v3/list/?location=new&category=video")
        check([d["id"] for d in b["results"]] == ["doc_video"], "list category=video")
        s, b, _ = api.call("GET", "/api/v3/list/?limit=2")
        pages, cursor, seen = 1, b["nextPageCursor"], [d["id"] for d in b["results"]]
        while cursor:
            s, b, _ = api.call("GET", "/api/v3/list/?limit=2&pageCursor=" + cursor)
            seen += [d["id"] for d in b["results"]]
            cursor, pages = b["nextPageCursor"], pages + 1
        check(len(seen) == len(set(seen)) == b["count"] and pages == (b["count"] + 1) // 2, "paging with pageCursor")
        s, _, _ = api.call("GET", "/api/v3/list/?limit=101")
        check(s == 400, "limit 101: 400")

        s, b, _ = api.call("GET", "/api/v3/list/?category=highlight")
        hl = {d["id"]: d for d in b["results"]}
        check(len(hl) == 7 and all(d["parent_id"] and d["content"] for d in hl.values()), "highlights listed")
        s, st, _ = ctl.call("GET", "/__state", token=None)
        text = [d for d in st["documents"] if d["id"] == "doc_small_tools"][0]["plain_text"]
        h = hl["hl_second_occurrence"]
        first = text.find("Measure before you cut.")
        check(h["highlight_offset"] > first and text[h["highlight_offset"]:].startswith("Measure before you cut."),
              "second occurrence: highlight_offset points at the second one")

        # save
        s, b, _ = api.call("POST", "/api/v3/save/", {"parent_id": "doc_small_tools",
                                                    "content": "Make it right.", "notes": "n1"})
        check(s == 201 and set(b) == {"id", "url"}, "save a new highlight: 201 {id, url}")
        new_id = b["id"]
        s, b, _ = api.call("POST", "/api/v3/save/", {"parent_id": "doc_small_tools",
                                                    "content": "Make it  right.", "notes": "n2"})
        check(s == 200 and b["id"] == new_id and b["notes"] == "n2", "same passage again: 200, existing, note set")
        s, b, _ = api.call("POST", "/api/v3/save/", {"parent_id": "doc_small_tools", "content": "not in there"})
        check(s == 400 and isinstance(b, dict), "passage not found: 400 with JSON")
        s, b, _ = api.call("POST", "/api/v3/save/", {"parent_id": "doc_small_tools", "content": "x", "title": "t"})
        check(s == 400, "save with parent_id and another key: 400")
        s, b, _ = api.call("POST", "/api/v3/save/", {"parent_id": "doc_cafe",
                                                    "content": "Mme Benoît, has run the place for 31 years."})
        check(s == 201, "no-break spaces in the text match plain spaces")

        # update
        before = [d for d in ctl.call("GET", "/__state", token=None)[1]["documents"] if d["id"] == "doc_cafe"][0]
        s, b, _ = api.call("PATCH", "/api/v3/update/doc_cafe/", {"reading_progress": 0.6, "tags": ["a", "B c"],
                                                                "notes": "doc note", "seen": True})
        after = [d for d in ctl.call("GET", "/__state", token=None)[1]["documents"] if d["id"] == "doc_cafe"][0]
        check(s == 200 and after["reading_progress"] == 0.6 and set(after["tags"]) == {"a", "b-c"}
              and after["notes"] == "doc note" and after["first_opened_at"], "update a document")
        check(after["updated_at"] > before["updated_at"], "update changes updated_at")
        s, _, _ = api.call("PATCH", "/api/v3/update/doc_cafe/", {"reading_progress": 1.5})
        check(s == 400, "reading_progress 1.5: 400")
        s, _, _ = api.call("PATCH", "/api/v3/update/hl_accented/", {"notes": "changed", "tags": ["x"]})
        check(s == 200, "update a highlight's notes and tags")
        s, _, _ = api.call("PATCH", "/api/v3/update/hl_accented/", {"reading_progress": 0.1})
        check(s == 400, "update a highlight with another key: 400")
        s, _, _ = api.call("PATCH", "/api/v3/update/doc_cafe/", {"location": "archive"})
        s, b, _ = api.call("GET", "/api/v3/list/?location=new")
        check("doc_cafe" not in [d["id"] for d in b["results"]], "archived leaves the inbox")
        s, _, _ = api.call("PATCH", "/api/v3/update/nope/", {"notes": ""})
        check(s == 404, "update unknown id: 404")

        # updatedAfter
        s, b, _ = api.call("GET", "/api/v3/list/?category=highlight&updatedAfter=" + before["updated_at"]
                           .replace("+", "%2B"))
        check({d["id"] for d in b["results"]} >= {"hl_accented", new_id}, "updatedAfter")

        # tags
        s, b, _ = api.call("GET", "/api/v3/tags/")
        check(s == 200 and {"key": "b-c", "name": "B c"} in b["results"], "tags list")

        # delete
        s, _, _ = api.call("DELETE", "/api/v3/delete/doc_small_tools/")
        s2, b, _ = api.call("GET", "/api/v3/list/?category=highlight")
        check(s == 204 and not [d for d in b["results"] if d["parent_id"] == "doc_small_tools"],
              "delete a document: 204, its highlights go too")

        # control: owner changes
        s, b, _ = ctl.call("POST", "/__set", {"id": "doc_canal", "fields": {"reading_progress": 0.9}}, token=None)
        check(s == 200 and b["reading_progress"] == 0.9, "/__set changes a document")
        s, b, _ = ctl.call("POST", "/__set", {"new_highlight": {"parent_id": "doc_canal",
                                                                 "content": "The walk ends at the basin"}}, token=None)
        check(s == 200 and b["category"] == "highlight", "/__set new_highlight")

        # rate limiting
        ctl.call("POST", "/__config", {"force_429": 1, "retry_after": 7}, token=None)
        s, _, hdr = api.call("GET", "/api/v3/tags/")
        check(s == 429 and hdr.get("Retry-After") == "7", "forced 429 with Retry-After")
        ctl.call("POST", "/__config", {"rate_limit": True, "limits": {"tags": 2}, "retry_after": None}, token=None)
        codes = [api.call("GET", "/api/v3/tags/")[0] for _ in range(3)]
        check(codes == [200, 200, 429], "rate limit per minute")
        ctl.call("POST", "/__config", {"rate_limit": False,
                                       "fail": [{"path": "/api/v3/list/", "status": 502, "count": 1}]}, token=None)
        codes = [api.call("GET", "/api/v3/list/")[0] for _ in range(2)]
        check(codes == [502, 200], "injected failure, once")

        # pictures, log, reset
        s, b, hdr = api.call("GET", "/img/pipes-600x300.png", token=None)
        check(s == 200 and b[:8] == b"\x89PNG\r\n\x1a\n" and hdr.get_content_type() == "image/png", "pictures")
        s, b, _ = ctl.call("GET", "/__log", token=None)
        check(s == 200 and any(e["path"] == "/api/v3/save/" and e["status"] == 201 for e in b), "request log")
        s, b, _ = ctl.call("POST", "/__reset", {"fixture": "basic"}, token=None)
        s, b, _ = api.call("GET", "/api/v3/list/?location=new")
        check(b["count"] == 5, "/__reset")
    finally:
        proc.terminate()
        proc.wait(5)
    print("\n%d failure(s)" % len(failures))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
