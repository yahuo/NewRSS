import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

os.environ["no_proxy"] = "127.0.0.1"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "backend"))

import feedparse  # noqa: E402
from main import Reader  # noqa: E402

RSS_TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>%(title)s</title><link>%(site)s</link>
<item><title>%(item_title)s</title><link>%(site)s/1</link><guid>%(guid)s</guid>
  <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
  <description>&lt;p&gt;Body %(item_title)s&lt;/p&gt;</description></item>
</channel></rss>"""

PNG_ICON = b"\x89PNG\r\n\x1a\n" + b"\x00" * 24


class HostedServer:
    """Mock NewRSS hosted subscriptions API + local RSS feeds & OPML."""

    def __init__(self, prefix="", support_folders=False):
        self.prefix = prefix.rstrip("/")
        self.support_folders = support_folders
        self.subscriptions = []  # [{"url": ..., "title": ..., "folder": ...}]
        self.folder_order = None  # None = sort by name; list[str] = custom order
        self.feeds = {}  # path+query -> (title, item_title, guid)
        self.opml_body = ""
        self.requests = []  # list of (method, path, query, body)
        self.mode = "ok"  # "ok", "500", "201", "non_json", "bad_ok", "bad_list", "bad_item", "bad_types", "dup_url"
        self.folders_mode = "ok"  # "ok", "500", "missing_folders", "bad_folders"
        self.error_body = None
        self.get_started = threading.Event()
        self.get_release = None  # optional Event to stall GET /api/subscriptions
        self.put_started = threading.Event()
        self.put_release = None  # optional Event to stall PUT /api/subscriptions
        self.put_folders_started = threading.Event()
        self.put_folders_release = None  # optional Event to stall PUT /api/subscriptions/folders
        self.put_folders_delay = 0.0
        self.feed_started = threading.Event()
        self.feed_release = None  # optional Event to stall RSS feed GET
        self.lock = threading.Lock()
        owner = self

        def current_folders_locked():
            existing = {row["folder"] for row in owner.subscriptions if row.get("folder")}
            if not existing:
                return []
            if owner.folder_order is None:
                return sorted(existing)
            ordered = []
            included = set()
            for name in owner.folder_order:
                if name in existing and name not in included:
                    included.add(name)
                    ordered.append(name)
            for name in sorted(existing - included):
                ordered.append(name)
            return ordered

        def with_folders_locked(payload):
            if owner.support_folders:
                payload["folders"] = current_folders_locked()
            return payload

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def send_json(self, status, payload):
                data = json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def send_raw(self, status, data, content_type):
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def api_path(self):
                return owner.prefix + "/api/subscriptions"

            def folders_api_path(self):
                return owner.prefix + "/api/subscriptions/folders"

            def maybe_fail(self):
                mode = owner.mode
                if mode == "ok":
                    return False
                if mode == "500":
                    body = owner.error_body if owner.error_body is not None else {"ok": False, "error": "server boom"}
                    self.send_json(500, body)
                    return True
                if mode == "201":
                    self.send_json(201, {"ok": True, "subscriptions": list(owner.subscriptions)})
                    return True
                if mode == "non_json":
                    self.send_raw(200, b"<opml><body/></opml>", "application/xml")
                    return True
                if mode == "bad_ok":
                    self.send_json(200, {"ok": False, "subscriptions": []})
                    return True
                if mode == "bad_list":
                    self.send_json(200, {"ok": True, "subscriptions": {}})
                    return True
                if mode == "bad_item":
                    self.send_json(200, {"ok": True, "subscriptions": ["not-an-object"]})
                    return True
                if mode == "bad_types":
                    self.send_json(
                        200,
                        {"ok": True, "subscriptions": [{"url": "http://example.com/a", "title": 123, "folder": ""}]},
                    )
                    return True
                if mode == "dup_url":
                    u = owner.url + "/feed-a.xml"
                    self.send_json(
                        200,
                        {
                            "ok": True,
                            "subscriptions": [
                                {"url": u, "title": "A1", "folder": ""},
                                {"url": u, "title": "A2", "folder": ""},
                            ],
                        },
                    )
                    return True
                if mode == "incomplete_read":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", "200")
                    self.end_headers()
                    self.wfile.write(b'{"ok":true,"sub')
                    self.wfile.flush()
                    self.close_connection = True
                    return True
                if mode == "incomplete_502":
                    self.send_response(502)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    self.wfile.write(b"10\r\n{\"ok\":false")
                    self.wfile.flush()
                    self.close_connection = True
                    return True
                return False

            def do_GET(self):
                split = urlsplit(self.path)
                with owner.lock:
                    owner.requests.append(("GET", split.path, split.query, None))
                if split.path == self.api_path():
                    owner.get_started.set()
                    if owner.get_release is not None:
                        owner.get_release.wait(timeout=5)
                    if self.maybe_fail():
                        return
                    with owner.lock:
                        snapshot = [dict(row) for row in owner.subscriptions]
                        payload = with_folders_locked({"ok": True, "subscriptions": snapshot})
                    self.send_json(200, payload)
                    return
                if split.path == "/list.opml":
                    self.send_raw(200, owner.opml_body.encode("utf-8"), "application/xml")
                    return
                key = self.path
                if key in owner.feeds:
                    owner.feed_started.set()
                    if owner.feed_release is not None:
                        owner.feed_release.wait(timeout=5)
                    title, item_title, guid = owner.feeds[key]
                    xml = RSS_TEMPLATE % {
                        "title": title,
                        "site": owner.url,
                        "item_title": item_title,
                        "guid": guid,
                    }
                    self.send_raw(200, xml.encode("utf-8"), "application/rss+xml")
                    return
                self.send_json(404, {"ok": False, "error": "not found"})

            def do_POST(self):
                split = urlsplit(self.path)
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = json.loads(raw) if raw else {}
                with owner.lock:
                    owner.requests.append(("POST", split.path, split.query, body))
                if split.path != self.api_path():
                    self.send_json(404, {"ok": False, "error": "not found"})
                    return
                if self.maybe_fail():
                    return
                items = body.get("subscriptions") or []
                with owner.lock:
                    existing = {row["url"] for row in owner.subscriptions}
                    added = 0
                    for item in items:
                        if item["url"] not in existing:
                            folder = item.get("folder") or ""
                            owner.subscriptions.append({
                                "url": item["url"],
                                "title": item.get("title") or item["url"],
                                "folder": folder,
                            })
                            existing.add(item["url"])
                            if owner.folder_order is not None and folder and folder not in owner.folder_order:
                                owner.folder_order.append(folder)
                            added += 1
                    snapshot = [dict(row) for row in owner.subscriptions]
                    payload = with_folders_locked({"ok": True, "added": added, "subscriptions": snapshot})
                self.send_json(200, payload)

            def do_PUT(self):
                split = urlsplit(self.path)
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = json.loads(raw) if raw else {}
                with owner.lock:
                    owner.requests.append(("PUT", split.path, split.query, body))
                if split.path == self.folders_api_path():
                    if not owner.support_folders:
                        self.send_json(404, {"ok": False, "error": "not found"})
                        return
                    owner.put_folders_started.set()
                    if owner.put_folders_release is not None:
                        owner.put_folders_release.wait(timeout=5)
                    if owner.put_folders_delay:
                        time.sleep(owner.put_folders_delay)
                    if self.maybe_fail():
                        return
                    if owner.folders_mode == "500":
                        self.send_json(500, {"ok": False, "error": "folders boom"})
                        return
                    if owner.folders_mode == "missing_folders":
                        with owner.lock:
                            snapshot = [dict(row) for row in owner.subscriptions]
                        self.send_json(200, {"ok": True, "subscriptions": snapshot})
                        return
                    if owner.folders_mode == "bad_folders":
                        with owner.lock:
                            snapshot = [dict(row) for row in owner.subscriptions]
                        self.send_json(200, {"ok": True, "subscriptions": snapshot, "folders": [123]})
                        return
                    requested = body.get("folders")
                    if not isinstance(requested, list) or any(not isinstance(x, str) or not x.strip() for x in requested):
                        self.send_json(400, {"ok": False, "error": "invalid folders"})
                        return
                    with owner.lock:
                        current = current_folders_locked()
                        current_set = set(current)
                        next_order = []
                        seen = set()
                        for name in [x.strip() for x in requested]:
                            if name in current_set and name not in seen:
                                seen.add(name)
                                next_order.append(name)
                        for name in current:
                            if name not in seen:
                                seen.add(name)
                                next_order.append(name)
                        owner.folder_order = next_order
                        snapshot = [dict(row) for row in owner.subscriptions]
                        payload = {"ok": True, "folders": list(next_order), "subscriptions": snapshot}
                    self.send_json(200, payload)
                    return
                if split.path != self.api_path():
                    self.send_json(404, {"ok": False, "error": "not found"})
                    return
                owner.put_started.set()
                if owner.put_release is not None:
                    owner.put_release.wait(timeout=5)
                if self.maybe_fail():
                    return
                items = body.get("subscriptions") or []
                with owner.lock:
                    before_folders = {row["folder"] for row in owner.subscriptions if row.get("folder")}
                    before_by_url = {row["url"]: row.get("folder") or "" for row in owner.subscriptions}
                    by_url = {row["url"]: row for row in owner.subscriptions}
                    updated = 0
                    for item in items:
                        row = by_url.get(item["url"])
                        if row is not None:
                            row["title"] = item["title"] or item["url"]
                            row["folder"] = item["folder"]
                            updated += 1
                    if owner.folder_order is not None and updated > 0:
                        after_folders = {row["folder"] for row in owner.subscriptions if row.get("folder")}
                        sources = {}
                        for row in owner.subscriptions:
                            f = row.get("folder") or ""
                            if f and f not in before_folders:
                                sources.setdefault(f, set()).add(before_by_url.get(row["url"], ""))
                        replacements = {}
                        for new_f, srcs in sources.items():
                            if len(srcs) == 1:
                                old_f = next(iter(srcs))
                                if old_f and old_f not in after_folders and old_f in owner.folder_order:
                                    replacements[old_f] = new_f
                        next_order = []
                        seen = set()
                        for f in owner.folder_order:
                            cand = replacements.get(f, f)
                            if cand in after_folders and cand not in seen:
                                seen.add(cand)
                                next_order.append(cand)
                        for item in items:
                            f = item.get("folder") or ""
                            if f and f in after_folders and f not in seen:
                                seen.add(f)
                                next_order.append(f)
                        for f in sorted(after_folders - seen):
                            next_order.append(f)
                        owner.folder_order = next_order
                    snapshot = [dict(row) for row in owner.subscriptions]
                    payload = with_folders_locked({"ok": True, "updated": updated, "subscriptions": snapshot})
                self.send_json(200, payload)

            def do_DELETE(self):
                split = urlsplit(self.path)
                with owner.lock:
                    owner.requests.append(("DELETE", split.path, split.query, None))
                if split.path != self.api_path():
                    self.send_json(404, {"ok": False, "error": "not found"})
                    return
                if self.maybe_fail():
                    return
                params = parse_qs(split.query, keep_blank_values=True)
                target = (params.get("url") or [""])[0]
                with owner.lock:
                    before = len(owner.subscriptions)
                    owner.subscriptions = [row for row in owner.subscriptions if row["url"] != target]
                    deleted = before - len(owner.subscriptions)
                    if owner.folder_order is not None and deleted > 0:
                        existing = {row["folder"] for row in owner.subscriptions if row.get("folder")}
                        owner.folder_order = [f for f in owner.folder_order if f in existing]
                    snapshot = [dict(row) for row in owner.subscriptions]
                    payload = with_folders_locked({"ok": True, "deleted": deleted, "subscriptions": snapshot})
                self.send_json(200, payload)

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d" % self.http.server_port
        self.sub_url = self.url + self.prefix + "/subscriptions.opml"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()

    def register_feed(self, path, title, item_title, guid):
        self.feeds[path] = (title, item_title, guid)
        return self.url + path

    def close(self):
        self.http.shutdown()
        self.http.server_close()


class HostedSubscriptionsTests(unittest.TestCase):
    def setUp(self):
        self._saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE")}
        for key in self._saved_env:
            os.environ.pop(key, None)
        os.environ["LANG"] = "zh_CN.UTF-8"
        self.folder = tempfile.TemporaryDirectory()
        self.server = HostedServer()
        self.messages = []
        self.msg_lock = threading.Lock()
        self.req_id = 0
        self.reader = Reader(
            os.path.join(self.folder.name, "data"),
            os.path.join(self.folder.name, "cache"),
            "/usr/bin/true",
            self._emit,
        )
        self.feed_a = self.server.register_feed("/feed-a.xml", "Feed A", "Article A", "guid-a")
        self.feed_b = self.server.register_feed("/feed-b.xml", "Feed B", "Article B", "guid-b")
        self.feed_c = self.server.register_feed("/feed-c.xml", "Feed C", "Article C", "guid-c")
        self.feed_q = self.server.register_feed("/feed?cat=tech&page=1", "Query Feed", "Query Article", "guid-q")

    def _emit(self, message):
        with self.msg_lock:
            self.messages.append(message)

    def tearDown(self):
        self.settle()
        self.server.close()
        self.reader.store.db.close()
        self.folder.cleanup()
        for key, value in self._saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def ask(self, command, **arguments):
        with self.msg_lock:
            self.req_id += 1
            rid = self.req_id
        self.reader.handle(dict(arguments, id=rid, cmd=command))
        with self.msg_lock:
            reply = next(m for m in reversed(self.messages) if m.get("id") == rid)
            self.messages.remove(reply)
        return reply

    def until(self, condition):
        deadline = time.monotonic() + 5
        while not condition():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.01)

    def settle(self):
        self.until(
            lambda: not self.reader.syncing.locked()
            and not self.reader.sync_wanted.is_set()
            and not self.reader.refreshing.locked()
            and not self.reader.loading_icons.locked()
            and not self.reader.saving
        )

    def test_url_validation_and_normalization(self):
        for bad in ("ftp://example.com/subscriptions.opml", "http://bad host/subscriptions.opml"):
            reply = self.ask("subscriptions_url", url=bad)
            self.assertFalse(reply["ok"], bad)
            self.assertEqual(reply["error"], "地址无效")
        for unsupported in (
            self.server.url,
            self.server.url + "/opml.xml",
            self.server.url + "/subscriptions.opml/",
            self.server.url + "/subscriptions.opml?x=1",
            self.server.url + "/subscriptions.opml#frag",
        ):
            reply = self.ask("subscriptions_url", url=unsupported)
            self.assertFalse(reply["ok"], unsupported)
            self.assertIn("/subscriptions.opml", reply["error"])
        # English error text check.
        self.ask("ui_language", value="en")
        reply = self.ask("subscriptions_url", url=self.server.url + "/other.opml")
        self.assertFalse(reply["ok"])
        self.assertIn("/subscriptions.opml", reply["error"])
        self.ask("ui_language", value="zh-Hans")

        # Strips whitespace and prepends http:// when scheme is omitted.
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        bare = "  " + self.server.sub_url.replace("http://", "") + "  "
        saved = self.ask("subscriptions_url", url=bare)
        self.assertTrue(saved["ok"])
        self.assertEqual(saved["url"], self.server.sub_url)
        self.settle()
        self.assertEqual(self.ask("state")["subscriptions_url"], self.server.sub_url)

    def test_initial_connect_reconciles_and_preserves_matching_feed_state(self):
        # Local has Feed A (will stay with updated title/folder) and Feed B (extra, will be deleted).
        fid_a = self.ask("add", input=self.feed_a, folder="OldFolder")["feed"]
        fid_b = self.ask("add", input=self.feed_b, folder="Extra")["feed"]
        self.settle()
        entries_a = self.ask("entries", scope={"kind": "feed", "value": fid_a})["entries"]
        self.assertEqual(len(entries_a), 1)
        self.ask("read", entry=entries_a[0]["id"], read=True)
        with self.reader.lock:
            self.reader.store.set_icon(fid_a, PNG_ICON)

        # Remote has Feed A (renamed + moved) and Feed C (new), does NOT have Feed B.
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "Remote A", "folder": "AI/LLM"},
            {"url": self.feed_c, "title": "Remote C", "folder": "News"},
        ]
        reply = self.ask("subscriptions_url", url=self.server.sub_url)
        self.assertTrue(reply["ok"])
        self.settle()

        # Did not upload local Feed B; only GET /api/subscriptions was sent.
        api_methods = [req[0] for req in self.server.requests if req[1] == "/api/subscriptions"]
        self.assertEqual(api_methods, ["GET"])

        feeds = {f["url"]: f for f in self.ask("state")["feeds"]}
        self.assertEqual(set(feeds.keys()), {self.feed_a, self.feed_c})
        # Matching URL keeps id, entries, read state, and icon; title and folder follow remote.
        self.assertEqual(feeds[self.feed_a]["id"], fid_a)
        self.assertEqual(feeds[self.feed_a]["title"], "Remote A")
        self.assertEqual(feeds[self.feed_a]["folder"], "AI/LLM")
        self.assertNotEqual(feeds[self.feed_a]["icon"], "")
        entries_a_after = self.ask("entries", scope={"kind": "feed", "value": fid_a})["entries"]
        self.assertEqual(len(entries_a_after), 1)
        self.assertEqual(entries_a_after[0]["read"], 1)
        # Deleted feed and its entries are gone.
        self.assertEqual(self.ask("entries", scope={"kind": "feed", "value": fid_b})["entries"], [])
        # Newly added Feed C was fetched automatically after saving URL.
        entries_c = self.ask("entries", scope={"kind": "feed", "value": feeds[self.feed_c]["id"]})["entries"]
        self.assertEqual(len(entries_c), 1)
        self.assertEqual(entries_c[0]["title"], "Article C")

    def test_valid_empty_list_clears_local_feeds(self):
        self.ask("add", input=self.feed_a, folder="Local")
        self.settle()
        self.server.subscriptions = []
        reply = self.ask("subscriptions_url", url=self.server.sub_url)
        self.assertTrue(reply["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["feeds"], [])
        self.assertEqual(self.ask("entries", scope={"kind": "all"})["entries"], [])

    def test_failures_leave_local_unchanged_and_do_not_save_url(self):
        self.ask("add", input=self.feed_a, folder="Keep")
        self.settle()
        before_feeds = self.ask("state")["feeds"]

        # Unreachable port.
        dead = HostedServer()
        dead_url = dead.sub_url
        dead.close()
        reply = self.ask("subscriptions_url", url=dead_url)
        self.assertFalse(reply["ok"])
        self.assertEqual(self.ask("state")["subscriptions_url"], "")
        self.assertEqual(self.ask("state")["feeds"], before_feeds)

        # 500, non-200 (201), non-JSON, bad ok, bad list, bad item, bad field types, duplicate URL.
        for mode in ("500", "201", "non_json", "bad_ok", "bad_list", "bad_item", "bad_types", "dup_url"):
            self.server.mode = mode
            reply = self.ask("subscriptions_url", url=self.server.sub_url)
            self.assertFalse(reply["ok"], mode)
            self.assertEqual(self.ask("state")["subscriptions_url"], "", mode)
            self.assertEqual(self.ask("state")["feeds"], before_feeds, mode)

        # Now connect cleanly, then verify sync failures during refresh leave local untouched.
        self.server.mode = "ok"
        self.server.subscriptions = [{"url": self.feed_a, "title": "Feed A", "folder": "Keep"}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        for mode in ("500", "201", "non_json", "bad_ok", "bad_list", "bad_item", "bad_types"):
            self.server.mode = mode
            self.reader.refresh(wait=True)
            state = self.ask("state")
            self.assertTrue(state["subscriptions_sync_error"], mode)
            self.assertEqual([f["url"] for f in state["feeds"]], [self.feed_a], mode)

    def test_mutations_write_back_and_rollback_on_failure(self):
        # Connect to empty list first.
        self.server.subscriptions = []
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # 1. Add single feed (with query & ampersand in URL and "/" in folder name).
        add_reply = self.ask("add", input=self.feed_q, folder="Tech/AI")
        self.assertTrue(add_reply["ok"])
        fid_q = add_reply["feed"]
        self.settle()
        self.assertEqual(
            self.server.subscriptions,
            [{"url": self.feed_q, "title": "Query Feed", "folder": "Tech/AI"}],
        )
        # Single feed already fetched before POST, so entries exist immediately.
        self.assertEqual(len(self.ask("entries", scope={"kind": "feed", "value": fid_q})["entries"]), 1)

        # Invalid feed URL fails before calling server.
        self.server.requests.clear()
        bad_add = self.ask("add", input=self.server.url + "/missing.xml")
        self.assertFalse(bad_add["ok"])
        self.assertEqual([r for r in self.server.requests if r[1] == "/api/subscriptions"], [])

        # 2. Add via OPML URL.
        self.server.opml_body = (
            '<?xml version="1.0"?><opml version="2.0"><body>'
            '<outline text="Group/One" title="Group/One">'
            '<outline type="rss" text="Feed A" xmlUrl="%s"/>'
            '</outline></body></opml>' % self.feed_a
        )
        opml_url_reply = self.ask("add", input=self.server.url + "/list.opml")
        self.assertTrue(opml_url_reply["ok"])
        self.assertEqual(opml_url_reply["added"], 1)
        self.settle()
        self.assertEqual(len(self.server.subscriptions), 2)

        # 3. Add via OPML file.
        opml_path = os.path.join(self.folder.name, "import.opml")
        with open(opml_path, "w", encoding="utf-8") as file:
            file.write(
                '<?xml version="1.0"?><opml version="2.0"><body>'
                '<outline text="Group/One" title="Group/One">'
                '<outline type="rss" text="Feed B" xmlUrl="%s"/>'
                '</outline></body></opml>' % self.feed_b
            )
        opml_file_reply = self.ask("add", input=opml_path)
        self.assertTrue(opml_file_reply["ok"])
        self.assertEqual(opml_file_reply["added"], 1)
        self.settle()
        self.assertEqual(len(self.server.subscriptions), 3)

        # 4. Rename feed -> PUT with both title and folder.
        self.server.requests.clear()
        self.assertTrue(self.ask("rename", feed=fid_q, title="Renamed Query")["ok"])
        put_req = next(r for r in self.server.requests if r[0] == "PUT")
        self.assertEqual(
            put_req[3],
            {"subscriptions": [{"url": self.feed_q, "title": "Renamed Query", "folder": "Tech/AI"}]},
        )

        # 5. Move feed -> PUT with both title and folder.
        self.server.requests.clear()
        self.assertTrue(self.ask("move", feed=fid_q, folder="Group/One")["ok"])
        put_req = next(r for r in self.server.requests if r[0] == "PUT")
        self.assertEqual(
            put_req[3],
            {"subscriptions": [{"url": self.feed_q, "title": "Renamed Query", "folder": "Group/One"}]},
        )

        # 6. Rename folder -> ONE PUT submitting all feeds in that folder.
        self.server.requests.clear()
        self.assertTrue(self.ask("rename_folder", folder="Group/One", name="Dev/News")["ok"])
        put_reqs = [r for r in self.server.requests if r[0] == "PUT"]
        self.assertEqual(len(put_reqs), 1)
        self.assertEqual(len(put_reqs[0][3]["subscriptions"]), 3)
        self.assertTrue(all(item["folder"] == "Dev/News" for item in put_reqs[0][3]["subscriptions"]))

        # 7. When server fails, every mutation returns error and leaves local DB unchanged.
        before = self.ask("state")["feeds"]
        self.server.mode = "500"
        self.assertFalse(self.ask("add", input=self.feed_c)["ok"])
        self.assertFalse(self.ask("rename", feed=fid_q, title="Should Not Stick")["ok"])
        self.assertFalse(self.ask("move", feed=fid_q, folder="Other")["ok"])
        self.assertFalse(self.ask("rename_folder", folder="Dev/News", name="Nope")["ok"])
        self.assertFalse(self.ask("delete", feed=fid_q)["ok"])
        self.assertEqual(self.ask("state")["feeds"], before)

        # 8. Delete feed with & and ? in URL -> DELETE with percent-encoded query param.
        self.server.mode = "ok"
        self.assertTrue(self.ask("delete", feed=fid_q)["ok"])
        self.assertEqual(
            {row["url"] for row in self.server.subscriptions},
            {self.feed_a, self.feed_b},
        )
        self.assertEqual(
            {f["url"] for f in self.ask("state")["feeds"]},
            {self.feed_a, self.feed_b},
        )

    def test_refresh_syncs_first_then_fetches_and_handles_sync_failure(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Another device adds Feed B on server.
        self.server.subscriptions.append({"url": self.feed_b, "title": "B", "folder": ""})
        # Timed refresh (older_than=900) syncs list first, then fetches newly added Feed B immediately.
        self.reader.refresh(older_than=900, wait=True)
        feeds = {f["url"]: f for f in self.ask("state")["feeds"]}
        self.assertEqual(set(feeds.keys()), {self.feed_a, self.feed_b})
        self.assertEqual(len(self.ask("entries", scope={"kind": "feed", "value": feeds[self.feed_b]["id"]})["entries"]), 1)

        # When sync fails during refresh, error is recorded/notified, and existing feeds are still fetched.
        self.server.feeds["/feed-a.xml"] = ("Feed A", "Article A2", "guid-a2")
        self.server.mode = "500"
        self.messages.clear()
        self.reader.refresh(wait=True)
        self.assertTrue(self.ask("state")["subscriptions_sync_error"])
        self.assertTrue(any(m.get("event") == "notice" for m in self.messages))
        entries_a = self.ask("entries", scope={"kind": "feed", "value": feeds[self.feed_a]["id"]})["entries"]
        self.assertEqual({e["title"] for e in entries_a}, {"Article A", "Article A2"})

    def test_earlier_get_does_not_overwrite_later_mutation(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "Original", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        fid_a = self.ask("state")["feeds"][0]["id"]

        # Stall GET /api/subscriptions.
        self.server.get_started.clear()
        self.server.get_release = threading.Event()
        sync_thread = threading.Thread(target=self.reader.sync_subscriptions)
        sync_thread.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        # While GET is stalled in-flight, complete a rename mutation.
        # Note: our mock server mutates self.subscriptions during PUT, so to simulate an earlier
        # GET response that already read the old state before PUT, return the old title when released.
        old_snapshot = [{"url": self.feed_a, "title": "Original", "folder": ""}]
        self.assertTrue(self.ask("rename", feed=fid_a, title="Updated")["ok"])
        self.assertEqual(self.ask("state")["feeds"][0]["title"], "Updated")

        # Temporarily swap server list back to old_snapshot right as the stalled GET reads it.
        self.server.subscriptions = old_snapshot
        self.server.get_release.set()
        sync_thread.join(timeout=3)
        self.assertFalse(sync_thread.is_alive())

        # Local DB must still keep "Updated", NOT overwritten by earlier GET.
        self.assertEqual(self.ask("state")["feeds"][0]["title"], "Updated")

    def test_clearing_or_changing_url_invalidates_inflight_requests(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "Server A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        fid_a = self.ask("state")["feeds"][0]["id"]

        # 1. Stalled GET invalidated by clearing URL -> local feeds kept & unchanged.
        self.server.get_started.clear()
        self.server.get_release = threading.Event()
        self.server.subscriptions = []  # would wipe local if applied!
        sync_thread = threading.Thread(target=self.reader.sync_subscriptions)
        sync_thread.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        # Clear URL while GET is in flight.
        clear_reply = self.ask("subscriptions_url", url="")
        self.assertTrue(clear_reply["ok"])
        self.assertEqual(clear_reply["url"], "")
        self.server.get_release.set()
        sync_thread.join(timeout=3)
        self.assertFalse(sync_thread.is_alive())
        # Local feed must still be preserved!
        self.assertEqual([f["url"] for f in self.ask("state")["feeds"]], [self.feed_a])

        # 2. Stalled PUT invalidated by clearing URL -> PUT response discarded, local DB untouched.
        self.server.get_release = None
        self.server.subscriptions = [{"url": self.feed_a, "title": "Server A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        self.server.put_started.clear()
        self.server.put_release = threading.Event()
        put_result = {}

        def run_rename():
            put_result["reply"] = self.ask("rename", feed=fid_a, title="Should Be Discarded")

        t = threading.Thread(target=run_rename)
        t.start()
        self.assertTrue(self.server.put_started.wait(timeout=3))

        self.assertTrue(self.ask("subscriptions_url", url="")["ok"])
        self.server.put_release.set()
        t.join(timeout=3)
        self.assertFalse(t.is_alive())
        self.assertFalse(put_result["reply"]["ok"])
        self.assertEqual(self.ask("state")["feeds"][0]["title"], "Server A")

    def test_empty_url_makes_no_requests_and_clearing_keeps_subscriptions(self):
        self.server.requests.clear()
        fid_a = self.ask("add", input=self.feed_a, folder="Local")["feed"]
        self.ask("rename", feed=fid_a, title="Local Renamed")
        self.ask("move", feed=fid_a, folder="Local2")
        self.ask("rename_folder", folder="Local2", name="Local3")
        self.reader.refresh(wait=True)
        self.ask("delete", feed=fid_a)
        self.assertEqual([r for r in self.server.requests if r[1] == "/api/subscriptions"], [])

        # Connect, then clear URL -> stops syncing and keeps local subscriptions.
        self.server.subscriptions = [{"url": self.feed_a, "title": "Kept", "folder": "F"}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.assertTrue(self.ask("subscriptions_url", url="")["ok"])
        self.server.requests.clear()
        self.reader.refresh(wait=True)
        self.assertEqual([r for r in self.server.requests if r[1] == "/api/subscriptions"], [])
        feeds = self.ask("state")["feeds"]
        self.assertEqual([(f["url"], f["title"], f["folder"]) for f in feeds], [(self.feed_a, "Kept", "F")])

    def test_subpath_base_url(self):
        sub_server = HostedServer(prefix="/newrss")
        self.addCleanup(sub_server.close)
        sub_feed = sub_server.register_feed("/sub.xml", "Sub Feed", "Sub Item", "sub-1")
        sub_server.subscriptions = [{"url": sub_feed, "title": "Sub Feed", "folder": ""}]
        reply = self.ask("subscriptions_url", url=sub_server.sub_url)
        self.assertTrue(reply["ok"])
        self.settle()
        self.assertTrue(any(r[1] == "/newrss/api/subscriptions" for r in sub_server.requests))
        self.assertEqual([f["url"] for f in self.ask("state")["feeds"]], [sub_feed])

    def test_resaving_same_url_does_not_overwrite_later_mutation(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "Original", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        fid_a = self.ask("state")["feeds"][0]["id"]

        self.server.get_started.clear()
        self.server.get_release = threading.Event()
        save_result = {}

        def resave():
            save_result["reply"] = self.ask("subscriptions_url", url=self.server.sub_url)

        t = threading.Thread(target=resave)
        t.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        # Complete a rename while the re-save GET is in-flight.
        self.assertTrue(self.ask("rename", feed=fid_a, title="Updated")["ok"])
        self.assertEqual(self.ask("state")["feeds"][0]["title"], "Updated")

        # Release stalled GET with the stale pre-rename snapshot.
        self.server.subscriptions = [{"url": self.feed_a, "title": "Original", "folder": ""}]
        self.server.get_release.set()
        t.join(timeout=3)
        self.assertFalse(t.is_alive())
        self.assertTrue(save_result["reply"]["ok"])
        self.assertEqual(self.ask("state")["feeds"][0]["title"], "Updated")

    def test_switching_or_clearing_url_during_add_subscribe_aborts(self):
        server_b = HostedServer()
        self.addCleanup(server_b.close)
        server_b.subscriptions = []

        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # 1. Switch from A to B while cmd_add is fetching feed_b -> must NOT POST to B.
        self.server.feed_started.clear()
        self.server.feed_release = threading.Event()
        add_result = {}

        def run_add():
            add_result["reply"] = self.ask("add", input=self.feed_b)

        t = threading.Thread(target=run_add)
        t.start()
        self.assertTrue(self.server.feed_started.wait(timeout=3))

        self.assertTrue(self.ask("subscriptions_url", url=server_b.sub_url)["ok"])
        self.server.feed_release.set()
        t.join(timeout=3)
        self.assertFalse(t.is_alive())
        self.assertFalse(add_result["reply"]["ok"])
        self.assertEqual(server_b.subscriptions, [])
        self.assertEqual(self.ask("state")["feeds"], [])

        # 2. Clear URL while cmd_add is fetching -> must NOT insert locally.
        self.server.feed_release = None
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.server.feed_started.clear()
        self.server.feed_release = threading.Event()
        add_result.clear()
        t2 = threading.Thread(target=run_add)
        t2.start()
        self.assertTrue(self.server.feed_started.wait(timeout=3))

        self.assertTrue(self.ask("subscriptions_url", url="")["ok"])
        self.server.feed_release.set()
        t2.join(timeout=3)
        self.assertFalse(t2.is_alive())
        self.assertFalse(add_result["reply"]["ok"])
        self.assertEqual([f["url"] for f in self.ask("state")["feeds"]], [self.feed_a])

    def test_inflight_refresh_does_not_corrupt_reused_feed_id_after_switch(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Stall feed-a fetch during refresh.
        self.server.feed_started.clear()
        self.server.feed_release = threading.Event()
        refresh_thread = threading.Thread(target=self.reader.refresh, kwargs={"wait": True})
        refresh_thread.start()
        self.assertTrue(self.server.feed_started.wait(timeout=3))

        # Switch to empty list (deletes id=1), then connect to feed_b (SQLite reuses id=1!).
        self.server.subscriptions = []
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.assertEqual(self.ask("state")["feeds"], [])
        self.server.subscriptions = [{"url": self.feed_b, "title": "B", "folder": ""}]
        # Save URL without stalling feed_b: release after saving? Wait: feed_release stalls all feeds,
        # so insert feed_b directly via subscriptions_url with feed_release still set on server?
        # Even cleaner: register feed_b on a second server so its fetch is not stalled.
        server_b = HostedServer()
        self.addCleanup(server_b.close)
        other_b = server_b.register_feed("/other-b.xml", "Other B", "Article Other B", "guid-ob")
        server_b.subscriptions = [{"url": other_b, "title": "Other B", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=server_b.sub_url)["ok"])
        (feed_b_row,) = self.ask("state")["feeds"]
        self.assertEqual(feed_b_row["id"], 1)  # rowid reused!

        # Now release old feed_a fetch!
        self.server.feed_release.set()
        refresh_thread.join(timeout=3)
        self.assertFalse(refresh_thread.is_alive())
        self.settle()

        # Feed B (id=1) must NOT receive Feed A's article!
        entries = self.ask("entries", scope={"kind": "feed", "value": feed_b_row["id"]})["entries"]
        self.assertEqual([e["title"] for e in entries], ["Article Other B"])

    def test_duplicate_add_emits_changed_when_remote_removed_another_feed(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": ""},
            {"url": self.feed_b, "title": "B", "folder": ""},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Another device deletes Feed B on server.
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.messages.clear()

        # Re-adding Feed A returns added=0 and full list without Feed B.
        reply = self.ask("add", input=self.feed_a)
        self.assertFalse(reply["ok"])
        self.assertEqual(reply["error"], "已经订阅过了")
        self.assertEqual([f["url"] for f in self.ask("state")["feeds"]], [self.feed_a])
        self.assertIn({"event": "changed"}, self.messages)

    def test_incomplete_read_during_refresh_reports_error_and_still_fetches_feeds(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        fid_a = self.ask("state")["feeds"][0]["id"]

        self.server.feeds["/feed-a.xml"] = ("Feed A", "Article After Truncated Sync", "guid-a-trunc")
        self.server.mode = "incomplete_read"
        self.messages.clear()
        self.reader.refresh(wait=True)

        state = self.ask("state")
        self.assertTrue(state["subscriptions_sync_error"])
        self.assertTrue(any(m.get("event") == "notice" for m in self.messages))
        entries = self.ask("entries", scope={"kind": "feed", "value": fid_a})["entries"]
        self.assertIn("Article After Truncated Sync", {e["title"] for e in entries})

    def test_incomplete_502_during_refresh_reports_error_and_still_fetches_feeds(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        fid_a = self.ask("state")["feeds"][0]["id"]

        self.server.feeds["/feed-a.xml"] = ("Feed A", "Article After Truncated 502", "guid-a-502")
        self.server.mode = "incomplete_502"
        self.messages.clear()
        self.reader.refresh(wait=True)

        state = self.ask("state")
        self.assertIn("HTTP 502", state["subscriptions_sync_error"])
        self.assertTrue(any(m.get("event") == "notice" for m in self.messages))
        entries = self.ask("entries", scope={"kind": "feed", "value": fid_a})["entries"]
        self.assertIn("Article After Truncated 502", {e["title"] for e in entries})

    def test_queued_mutation_aborts_when_server_switches(self):
        server_b = HostedServer()
        self.addCleanup(server_b.close)
        server_b.subscriptions = [
            {"url": self.feed_a, "title": "B-A", "folder": ""},
            {"url": self.feed_b, "title": "B-B", "folder": ""},
        ]
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A-A", "folder": ""},
            {"url": self.feed_b, "title": "A-B", "folder": ""},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        feeds = {f["url"]: f["id"] for f in self.ask("state")["feeds"]}
        fid_a, fid_b = feeds[self.feed_a], feeds[self.feed_b]

        # Stall a rename PUT on Server A so sub_write_lock is held.
        self.server.put_started.clear()
        self.server.put_release = threading.Event()
        res_rename, res_delete = {}, {}
        t_rename = threading.Thread(target=lambda: res_rename.setdefault("r", self.ask("rename", feed=fid_a, title="A2")))
        t_rename.start()
        self.assertTrue(self.server.put_started.wait(timeout=3))

        # Queue a delete on Server A while sub_write_lock is held.
        t_delete = threading.Thread(target=lambda: res_delete.setdefault("r", self.ask("delete", feed=fid_b)))
        t_delete.start()
        time.sleep(0.1)

        # Switch to Server B (which also has feed_b!) while delete is queued.
        self.assertTrue(self.ask("subscriptions_url", url=server_b.sub_url)["ok"])
        self.server.put_release.set()
        t_rename.join(timeout=3)
        t_delete.join(timeout=3)
        self.assertFalse(t_rename.is_alive())
        self.assertFalse(t_delete.is_alive())

        # Both queued delete and stalled rename must fail; Server B must NOT lose feed_b.
        self.assertFalse(res_rename["r"]["ok"])
        self.assertFalse(res_delete["r"]["ok"])
        self.assertEqual({row["url"] for row in server_b.subscriptions}, {self.feed_a, self.feed_b})
        self.assertEqual({f["url"] for f in self.ask("state")["feeds"]}, {self.feed_a, self.feed_b})

    def test_resaving_same_url_applies_newer_list_after_older_refresh_get_commits(self):
        self.server.subscriptions = [{"url": self.feed_a, "title": "A", "folder": ""}]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Start an older refresh GET that sees only [A] and stalls before returning.
        self.server.get_started.clear()
        old_release = threading.Event()
        self.server.get_release = old_release
        t_old = threading.Thread(target=self.reader.sync_subscriptions)
        t_old.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        # Now another device adds B on the server, and user re-saves the same URL.
        # Let re-save GET capture [A, B] and stall briefly while old GET commits [A] first!
        save_release = threading.Event()
        save_started = threading.Event()
        orig_call = self.reader._call_subscriptions
        call_num = [0]

        def tracked_call(method, sub_url, payload=None, query=""):
            if method == "GET":
                call_num[0] += 1
                if call_num[0] == 1:
                    # This is the re-save GET (old GET is already inside server).
                    save_started.set()
                    save_release.wait(timeout=5)
            return orig_call(method, sub_url, payload, query)

        self.reader._call_subscriptions = tracked_call
        save_res = {}
        t_save = threading.Thread(
            target=lambda: save_res.setdefault("r", self.ask("subscriptions_url", url=self.server.sub_url))
        )
        t_save.start()
        self.assertTrue(save_started.wait(timeout=3))

        # Old GET commits [A] first.
        old_release.set()
        t_old.join(timeout=3)
        self.assertFalse(t_old.is_alive())

        # Now server has [A, B], and re-save GET finishes and commits!
        self.server.get_release = None
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": ""},
            {"url": self.feed_b, "title": "B", "folder": ""},
        ]
        save_release.set()
        t_save.join(timeout=3)
        self.assertFalse(t_save.is_alive())
        self.settle()

        self.assertTrue(save_res["r"]["ok"])
        self.assertEqual({f["url"] for f in self.ask("state")["feeds"]}, {self.feed_a, self.feed_b})


class FolderOrderTests(unittest.TestCase):
    def setUp(self):
        self._saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE", "HOME")}
        for key in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE"):
            os.environ.pop(key, None)
        os.environ["LANG"] = "zh_CN.UTF-8"
        self.folder = tempfile.TemporaryDirectory()
        os.environ["HOME"] = self.folder.name
        self.server = HostedServer(support_folders=True)
        self.messages = []
        self.msg_lock = threading.Lock()
        self.req_id = 0
        self.reader = self._new_reader()
        self.feed_a = self.server.register_feed("/feed-a.xml", "Feed A", "Art A", "ga")
        self.feed_b = self.server.register_feed("/feed-b.xml", "Feed B", "Art B", "gb")
        self.feed_c = self.server.register_feed("/feed-c.xml", "Feed C", "Art C", "gc")
        self.feed_d = self.server.register_feed("/feed-d.xml", "Feed D", "Art D", "gd")
        self.feed_e = self.server.register_feed("/feed-e.xml", "Feed E", "Art E", "ge")

    def _new_reader(self):
        return Reader(
            os.path.join(self.folder.name, "data"),
            os.path.join(self.folder.name, "cache"),
            "/usr/bin/true",
            self._emit,
        )

    def _emit(self, message):
        with self.msg_lock:
            self.messages.append(message)

    def tearDown(self):
        self.settle()
        self.server.close()
        self.reader.store.db.close()
        self.folder.cleanup()
        for key, value in self._saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def ask(self, command, **arguments):
        with self.msg_lock:
            self.req_id += 1
            rid = self.req_id
        self.reader.handle(dict(arguments, id=rid, cmd=command))
        return self._take_reply(rid)

    def dispatch_req(self, command, **arguments):
        with self.msg_lock:
            self.req_id += 1
            rid = self.req_id
        self.reader.dispatch(dict(arguments, id=rid, cmd=command))
        return rid

    def _take_reply(self, rid):
        deadline = time.monotonic() + 5
        while True:
            with self.msg_lock:
                for message in self.messages:
                    if message.get("id") == rid:
                        self.messages.remove(message)
                        return message
            self.assertLess(time.monotonic(), deadline, "timed out waiting for reply %s" % rid)
            time.sleep(0.01)

    def until(self, condition):
        deadline = time.monotonic() + 5
        while not condition():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.01)

    def settle(self):
        self.until(
            lambda: not self.reader.syncing.locked()
            and not self.reader.sync_wanted.is_set()
            and not self.reader.refreshing.locked()
            and not self.reader.loading_icons.locked()
            and not self.reader.saving
            and self.reader._move_pending == 0
        )

    def test_hosted_order_follows_server_on_connect_refresh_and_mutations(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
        ]
        self.server.folder_order = ["Gamma", "Alpha", "Beta"]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Gamma", "Alpha", "Beta"])

        # Refresh follows updated server order.
        self.server.folder_order = ["Beta", "Gamma", "Alpha"]
        self.reader.sync_subscriptions()
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Gamma", "Alpha"])

        # Add new folder -> server appends it at end and client follows.
        self.assertTrue(self.ask("add", input=self.feed_d, folder="Delta")["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Gamma", "Alpha", "Delta"])

        # Rename folder -> server keeps position and client follows.
        self.assertTrue(self.ask("rename_folder", folder="Gamma", name="Zeta")["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Zeta", "Alpha", "Delta"])

        # Delete last feed in folder -> server removes folder and client follows.
        fid_beta = next(f["id"] for f in self.ask("state")["feeds"] if f["folder"] == "Beta")
        self.assertTrue(self.ask("delete", feed=fid_beta)["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Zeta", "Alpha", "Delta"])

    def test_hosted_move_folder_writes_server_handles_boundaries_and_rollback_on_failure(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Beta", "Gamma"])

        # Boundary: first up / last down -> no-op, no HTTP request.
        self.server.requests.clear()
        top = self.ask("move_folder", folder="Alpha", delta=-1)
        bottom = self.ask("move_folder", folder="Gamma", delta=1)
        self.assertTrue(top["ok"] and not top["moved"])
        self.assertTrue(bottom["ok"] and not bottom["moved"])
        self.assertEqual(self.server.requests, [])

        # Move down writes PUT /api/subscriptions/folders and adopts server response.
        moved = self.ask("move_folder", folder="Alpha", delta=1)
        self.assertTrue(moved["ok"] and moved["moved"])
        self.assertEqual(moved["folders"], ["Beta", "Alpha", "Gamma"])
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Alpha", "Gamma"])
        self.assertEqual(self.server.folder_order, ["Beta", "Alpha", "Gamma"])
        self.assertEqual(
            [(r[0], r[1], r[3]) for r in self.server.requests],
            [("PUT", "/api/subscriptions/folders", {"folders": ["Beta", "Alpha", "Gamma"]})],
        )

        # Server failure leaves local order untouched and returns error.
        self.server.folders_mode = "500"
        failed = self.ask("move_folder", folder="Alpha", delta=1)
        self.assertFalse(failed["ok"])
        self.assertEqual(failed["error"], "folders boom")
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Alpha", "Gamma"])

        # Missing or invalid folders field in PUT /api/subscriptions/folders fails without changing local order.
        for bad_mode in ("missing_folders", "bad_folders"):
            self.server.folders_mode = bad_mode
            bad = self.ask("move_folder", folder="Alpha", delta=1)
            self.assertFalse(bad["ok"], bad_mode)
            self.assertEqual(self.ask("state")["folders"], ["Beta", "Alpha", "Gamma"], bad_mode)

    def test_hosted_inflight_old_refresh_does_not_overwrite_folder_order(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Case 1: GET started before move_folder completes and returns stale order afterward.
        self.server.get_started.clear()
        self.server.get_release = threading.Event()
        sync_thread = threading.Thread(target=self.reader.sync_subscriptions)
        sync_thread.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        self.assertTrue(self.ask("move_folder", folder="Alpha", delta=1)["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Alpha", "Gamma"])

        # Simulate stale GET seeing old order before the move.
        self.server.folder_order = ["Alpha", "Beta", "Gamma"]
        self.server.get_release.set()
        sync_thread.join(timeout=3)
        self.assertFalse(sync_thread.is_alive())
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Alpha", "Gamma"])

        # Case 2: GET starts while PUT /api/subscriptions/folders is in-flight and sees stale order.
        self.server.folder_order = ["Beta", "Alpha", "Gamma"]
        self.server.put_folders_started.clear()
        self.server.put_folders_release = threading.Event()
        self.server.get_started.clear()
        self.server.get_release = threading.Event()

        move_res = {}
        move_thread = threading.Thread(
            target=lambda: move_res.setdefault("r", self.ask("move_folder", folder="Alpha", delta=1))
        )
        move_thread.start()
        self.assertTrue(self.server.put_folders_started.wait(timeout=3))

        sync_thread2 = threading.Thread(target=self.reader.sync_subscriptions)
        sync_thread2.start()
        self.assertTrue(self.server.get_started.wait(timeout=3))

        # Let PUT finish first (saves ["Beta", "Gamma", "Alpha"]), then release stale GET.
        self.server.put_folders_release.set()
        move_thread.join(timeout=3)
        self.assertTrue(move_res["r"]["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Gamma", "Alpha"])

        self.server.folder_order = ["Beta", "Alpha", "Gamma"]
        self.server.get_release.set()
        sync_thread2.join(timeout=3)
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Gamma", "Alpha"])

    def test_rapid_consecutive_folder_moves_via_dispatch_preserve_every_step(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
            {"url": self.feed_d, "title": "D", "folder": "Delta"},
        ]
        self.server.folder_order = ["Alpha", "Beta", "Gamma", "Delta"]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.server.requests.clear()

        # Simulate network latency on PUT /api/subscriptions/folders while firing rapid moves:
        # 4 downs (only first 3 move Alpha to the end; 4th is at boundary and must not send HTTP) + 1 up.
        self.server.put_folders_delay = 0.05
        rids = [
            self.dispatch_req("move_folder", folder="Alpha", delta=1),
            self.dispatch_req("move_folder", folder="Alpha", delta=1),
            self.dispatch_req("move_folder", folder="Alpha", delta=1),
            self.dispatch_req("move_folder", folder="Alpha", delta=1),
            self.dispatch_req("move_folder", folder="Alpha", delta=-1),
        ]
        replies = [self._take_reply(rid) for rid in rids]
        self.settle()

        self.assertEqual([r["ok"] for r in replies], [True, True, True, True, True])
        self.assertEqual([r["moved"] for r in replies], [True, True, True, False, True])
        self.assertEqual(self.ask("state")["folders"], ["Beta", "Gamma", "Alpha", "Delta"])
        self.assertEqual(self.server.folder_order, ["Beta", "Gamma", "Alpha", "Delta"])
        put_calls = [r for r in self.server.requests if r[0] == "PUT" and r[1] == "/api/subscriptions/folders"]
        self.assertEqual(len(put_calls), 4)

    def test_queued_folder_moves_abort_when_subscriptions_url_changes_or_clears(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        self.server.put_folders_started.clear()
        self.server.put_folders_release = threading.Event()
        rid1 = self.dispatch_req("move_folder", folder="Alpha", delta=1)
        self.assertTrue(self.server.put_folders_started.wait(timeout=3))
        rid2 = self.dispatch_req("move_folder", folder="Alpha", delta=1)

        # Clear subscriptions URL while rid1 is in-flight and rid2 is queued.
        self.assertTrue(self.ask("subscriptions_url", url="")["ok"])
        self.server.put_folders_release.set()
        r1 = self._take_reply(rid1)
        r2 = self._take_reply(rid2)
        self.settle()

        self.assertFalse(r1["ok"])
        self.assertFalse(r2["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Beta", "Gamma"])

    def test_legacy_server_without_folders_field_sorts_by_name_and_move_fails_safely(self):
        # Start with a modern server and custom order.
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Zulu"},
            {"url": self.feed_b, "title": "B", "folder": "Alpha"},
        ]
        self.server.folder_order = ["Zulu", "Alpha"]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Zulu", "Alpha"])

        # Connect to a legacy server whose responses omit `folders` and lack PUT /api/subscriptions/folders.
        legacy = HostedServer(support_folders=False)
        self.addCleanup(legacy.close)
        lf1 = legacy.register_feed("/l1.xml", "L1", "LA1", "lg1")
        lf2 = legacy.register_feed("/l2.xml", "L2", "LA2", "lg2")
        legacy.subscriptions = [
            {"url": lf1, "title": "L1", "folder": "Zulu"},
            {"url": lf2, "title": "L2", "folder": "Alpha"},
        ]
        self.assertTrue(self.ask("subscriptions_url", url=legacy.sub_url)["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Zulu"])

        # Moving a folder fails with HTTP 404 (or server error) and keeps order unchanged.
        failed = self.ask("move_folder", folder="Alpha", delta=1)
        self.assertFalse(failed["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Zulu"])

    def test_local_mode_folder_order_persistence_and_rules(self):
        self.assertTrue(self.ask("add", input=self.feed_a, folder="Charlie")["ok"])
        self.assertTrue(self.ask("add", input=self.feed_b, folder="Alpha")["ok"])
        self.assertTrue(self.ask("add", input=self.feed_c, folder="Beta")["ok"])
        self.settle()
        # Uncustomized -> sorted by name.
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Beta", "Charlie"])

        # Move Charlie up once -> ["Alpha", "Charlie", "Beta"].
        res = self.ask("move_folder", folder="Charlie", delta=-1)
        self.assertTrue(res["ok"] and res["moved"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Charlie", "Beta"])

        # Restart reader -> custom order is preserved.
        self.reader.store.db.close()
        self.reader = self._new_reader()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Charlie", "Beta"])

        # Adding a feed in a new folder appends that folder at the end.
        self.assertTrue(self.ask("add", input=self.feed_d, folder="AAA")["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Charlie", "Beta", "AAA"])

        # Renaming a folder to a new name keeps its original position.
        self.assertTrue(self.ask("rename_folder", folder="Charlie", name="Delta")["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Delta", "Beta", "AAA"])

        # Renaming a folder to an existing name merges and keeps the existing folder's position.
        self.assertTrue(self.ask("rename_folder", folder="AAA", name="Alpha")["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Delta", "Beta"])

        # Deleting the last feed in a folder removes its position; recreating appends it at the end.
        fid_delta = next(f["id"] for f in self.ask("state")["feeds"] if f["folder"] == "Delta")
        self.assertTrue(self.ask("delete", feed=fid_delta)["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Beta"])
        self.assertTrue(self.ask("add", input=self.feed_e, folder="Delta")["ok"])
        self.settle()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Beta", "Delta"])

    def test_clearing_online_url_keeps_subscriptions_and_folder_order(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
        ]
        self.server.folder_order = ["Gamma", "Beta", "Alpha"]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Clear online URL: keep feeds and exact folder order.
        self.assertTrue(self.ask("subscriptions_url", url="")["ok"])
        state = self.ask("state")
        self.assertEqual(state["subscriptions_url"], "")
        self.assertEqual(state["folders"], ["Gamma", "Beta", "Alpha"])
        self.assertEqual({f["url"] for f in state["feeds"]}, {self.feed_a, self.feed_b, self.feed_c})

        # Further local moves & restarts keep working without contacting server.
        self.server.requests.clear()
        self.assertTrue(self.ask("move_folder", folder="Alpha", delta=-1)["ok"])
        self.assertEqual(self.server.requests, [])
        self.reader.store.db.close()
        self.reader = self._new_reader()
        self.assertEqual(self.ask("state")["folders"], ["Gamma", "Alpha", "Beta"])

    def test_export_opml_and_offline_startup_use_saved_folder_order(self):
        self.server.subscriptions = [
            {"url": self.feed_a, "title": "A", "folder": "Alpha"},
            {"url": self.feed_b, "title": "B", "folder": "Beta"},
            {"url": self.feed_c, "title": "C", "folder": "Gamma"},
            {"url": self.feed_d, "title": "Loose", "folder": ""},
        ]
        self.server.folder_order = ["Gamma", "Alpha", "Beta"]
        self.assertTrue(self.ask("subscriptions_url", url=self.server.sub_url)["ok"])
        self.settle()

        # Exported OPML follows the exact folder order, with ungrouped feeds first.
        export_reply = self.ask("export")
        self.assertTrue(export_reply["ok"])
        with open(export_reply["path"], "rb") as file:
            exported = feedparse.parse_opml(file.read())
        self.assertEqual([item["folder"] for item in exported], ["", "Gamma", "Alpha", "Beta"])

        # Stop server and reopen reader offline -> last saved folder order is shown immediately.
        self.server.mode = "500"
        self.reader.store.db.close()
        self.reader = self._new_reader()
        self.assertEqual(self.ask("state")["folders"], ["Gamma", "Alpha", "Beta"])
        self.reader.refresh(wait=True)
        self.assertEqual(self.ask("state")["folders"], ["Gamma", "Alpha", "Beta"])

    def test_legacy_database_opens_in_reader_and_supports_folder_order(self):
        self.reader.store.db.close()
        db_path = os.path.join(self.folder.name, "data", "reader.db")
        os.remove(db_path)
        conn = sqlite3.connect(db_path)
        conn.executescript(
            """
            CREATE TABLE feeds (
              id INTEGER PRIMARY KEY,
              url TEXT NOT NULL UNIQUE,
              title TEXT NOT NULL,
              site_url TEXT,
              folder TEXT NOT NULL DEFAULT '',
              etag TEXT,
              last_modified TEXT,
              last_error TEXT,
              last_fetched_at REAL,
              created_at REAL NOT NULL,
              icon BLOB
            );
            CREATE TABLE entries (
              id INTEGER PRIMARY KEY,
              feed_id INTEGER NOT NULL REFERENCES feeds(id) ON DELETE CASCADE,
              guid TEXT NOT NULL,
              url TEXT,
              title TEXT NOT NULL,
              author TEXT,
              summary TEXT NOT NULL DEFAULT '',
              content_html TEXT NOT NULL DEFAULT '',
              image_url TEXT,
              video_id TEXT,
              published_at REAL NOT NULL,
              fetched_at REAL NOT NULL,
              read INTEGER NOT NULL DEFAULT 0,
              UNIQUE(feed_id, guid)
            );
            CREATE TABLE saved (
              id INTEGER PRIMARY KEY,
              url TEXT NOT NULL,
              site TEXT NOT NULL,
              title TEXT NOT NULL,
              author TEXT,
              summary TEXT NOT NULL DEFAULT '',
              content_html TEXT NOT NULL DEFAULT '',
              image_url TEXT,
              published_at REAL NOT NULL
            );
            CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """
        )
        conn.execute(
            "INSERT INTO feeds (url, title, folder, created_at) VALUES (?, ?, ?, ?)",
            (self.feed_a, "A", "Zulu", 1.0),
        )
        conn.execute(
            "INSERT INTO feeds (url, title, folder, created_at) VALUES (?, ?, ?, ?)",
            (self.feed_b, "B", "Alpha", 1.0),
        )
        conn.commit()
        conn.close()

        self.reader = self._new_reader()
        self.assertEqual(self.ask("state")["folders"], ["Alpha", "Zulu"])
        self.assertTrue(self.ask("move_folder", folder="Zulu", delta=-1)["ok"])
        self.assertEqual(self.ask("state")["folders"], ["Zulu", "Alpha"])


if __name__ == "__main__":
    unittest.main()
