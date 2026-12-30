import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from html import escape
from urllib.parse import parse_qs, unquote

# The test servers are local: no proxy between them and the backend.
os.environ["no_proxy"] = "127.0.0.1"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "backend"))

import net  # noqa: E402
from main import Reader  # noqa: E402

FEED = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>本地 Feed</title><link>SITE/</link>
<item><title>中文 &lt;b&gt;标题&lt;/b&gt;</title><link>https://example.com/1</link><guid>one</guid>
  <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
  <description>&lt;p&gt;Hello &lt;a href="/rel"&gt;link&lt;/a&gt;&lt;/p&gt;&lt;img src="/p.png"&gt;</description></item>
<item><title>Video</title><link>https://www.youtube.com/watch?v=dQw4w9WgXcQ</link><guid>two</guid>
  <pubDate>Mon, 13 Nov 2023 22:13:20 GMT</pubDate><description>clip</description></item>
<item><title>Odd link</title><link>mailto:someone@example.com</link><guid>three</guid>
  <pubDate>Sun, 12 Nov 2023 22:13:20 GMT</pubDate><description>x</description>
  <enclosure url="file:///etc/passwd" type="image/png"/></item>
</channel></rss>"""

# One transparent pixel.
WEBP = bytes.fromhex("524946461a000000574542505650384c0d0000002f00000010071011118888fe0700")
GIF = bytes.fromhex("47494638396101000100800000000000ffffff2c00000000010001000002024401003b")

READ_LATER = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel><title>Read Later</title>
<link>SITE/</link>ITEMS</channel></rss>"""

READ_LATER_ITEM = """<item><title>feed title %(id)d</title><link>SITE/articles/%(id)d</link>
  <guid isPermaLink="false">read-later:%(id)d</guid><pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
  <description>saved summary</description>
  <content:encoded>&lt;p&gt;saved text %(id)d&lt;/p&gt;</content:encoded><source>%(sourceUrl)s</source></item>"""


class Server:
    """A feed and the Read Later of a NewRSS server on a local port."""

    def __init__(self):
        self.items = []  # newest first, as the server lists them
        self.cap = 50  # how many of them its feed carries
        self.page = 100  # how many it lists at a time
        self.jobs = {}  # id -> the address a job fetches, and how often it was looked at
        self.failing = ""  # what every job fails with
        self.down = False
        self.lists_down = False
        self.feed_name = "read later"
        self.asked = []  # the paths of the Read Later requests
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def answer(self, status, body, kind="application/json", etag=None):
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(data)))
                if etag:
                    self.send_header("ETag", etag)
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                path, _, query = self.path.partition("?")
                path = unquote(path)
                if path.startswith(("/api/", "/feeds/")):
                    owner.asked.append(path)
                if path == "/feed.xml":
                    self.answer(200, FEED.replace("SITE", owner.url).encode(), "application/rss+xml")
                elif path == "/p.webp":
                    self.answer(200, WEBP, "image/webp")
                elif path == "/p.gif":
                    self.answer(200, GIF, "image/gif")
                elif path == "/p.txt":
                    self.answer(200, b"push graphic-context", "image/webp")
                elif owner.down or (owner.lists_down and path == "/api/read-later/items"):
                    self.answer(503, {"ok": False})
                elif path == "/api/read-later/items":
                    offset = int(parse_qs(query)["offset"][0])
                    items = owner.items[offset:offset + min(owner.page, int(parse_qs(query)["limit"][0]))]
                    self.answer(200, {"ok": True, "items": items, "total": len(owner.items)})
                elif path == "/api/feeds":
                    feeds = [{"name": "tech", "isManaged": False}, {"name": owner.feed_name, "isManaged": True}]
                    self.answer(200, {"ok": True, "feeds": feeds})
                elif path == "/feeds/%s.xml" % owner.feed_name:
                    items = "".join(
                        READ_LATER_ITEM % dict(item, sourceUrl=escape(item["sourceUrl"])) for item in owner.items[:owner.cap]
                    )
                    feed = READ_LATER.replace("ITEMS", items).replace("SITE", owner.url)
                    # Like the real one, it changes with every item, also those the feed does not carry.
                    etag = '"%s"' % "-".join(str(item["id"]) for item in owner.items)
                    if self.headers["If-None-Match"] == etag:
                        self.send_response(304)
                        self.end_headers()
                    else:
                        self.answer(200, feed.encode(), "application/rss+xml", etag)
                elif path.startswith("/api/read-later/jobs/") and path[21:] in owner.jobs:
                    job = owner.jobs[path[21:]]
                    job["looks"] += 1
                    if job["looks"] < 2:
                        self.answer(200, {"jobId": path[21:], "status": "running", "result": None, "error": None})
                    elif owner.failing:
                        self.answer(200, {"jobId": path[21:], "status": "failed", "result": None, "error": owner.failing})
                    else:
                        if job["looks"] == 2:
                            owner.save(job["url"])
                        self.answer(200, {"jobId": path[21:], "status": "done", "result": {"existed": False}, "error": None})
                else:
                    self.answer(404, {"ok": False})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if owner.down or self.path != "/api/read-later/jobs":
                    self.answer(503, {"ok": False})
                elif self.headers["Content-Type"] != "application/json":
                    self.answer(415, {"ok": False})
                else:
                    job = "job %d" % (len(owner.jobs) + 1)
                    owner.jobs[job] = {"url": body["url"], "looks": 0}
                    self.answer(202, {"jobId": job, "status": "queued", "result": None, "error": None})

            def do_DELETE(self):
                found = [item for item in owner.items if self.path == "/api/read-later/items/%d" % item["id"]]
                if owner.down:
                    self.answer(503, {"ok": False})
                elif not found:
                    self.answer(404, {"ok": False, "error": "read-later item not found"})
                else:
                    owner.items.remove(found[0])
                    self.answer(200, {"ok": True, "deleted": found[0]})

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d" % self.http.server_port
        threading.Thread(target=self.http.serve_forever, daemon=True).start()

    def save(self, url, title="", published="2023-11-14T22:13:20.000Z"):
        self.newest = getattr(self, "newest", 0) + 1
        self.items.insert(0, {
            "id": self.newest, "title": title, "sourceUrl": url, "articleUrl": "%s/articles/%d" % (self.url, self.newest),
            "sourcePublishedAt": published, "refreshedAt": "2023-01-01T00:00:00.000Z", "translated": False,
        })

    def close(self):
        self.http.shutdown()
        self.http.server_close()


class ReaderTests(unittest.TestCase):
    def setUp(self):
        self._saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE")}
        for key in self._saved_env:
            os.environ.pop(key, None)
        os.environ["LANG"] = "zh_CN.UTF-8"
        self.folder = tempfile.TemporaryDirectory()
        self.server = Server()
        self.messages = []
        self.opened = os.path.join(self.folder.name, "opened")
        opener = os.path.join(self.folder.name, "opener")
        with open(opener, "w") as file:
            file.write('#!/bin/sh\nprintf "%%s" "$1" > "%s"\n' % self.opened)
        os.chmod(opener, 0o755)
        self.reader = self.start(opener)
        self.feed = self.ask("add", input=self.server.url + "/feed.xml", folder="TECH")["feed"]

    def start(self, opener="/usr/bin/true"):
        return Reader(
            os.path.join(self.folder.name, "data"), os.path.join(self.folder.name, "cache"), opener,
            self.messages.append,
        )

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
        self.reader.handle(dict(arguments, id=1, cmd=command))
        reply = next(message for message in reversed(self.messages) if message.get("id") == 1)
        self.messages.remove(reply)
        return reply

    def until(self, condition):
        deadline = time.monotonic() + 5
        while not condition():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.01)

    def settle(self):
        self.until(
            lambda: not self.reader.syncing.locked() and not self.reader.sync_wanted.is_set()
            and not self.reader.loading_icons.locked() and not self.reader.saving
        )

    def sync(self):
        self.reader.sync()
        self.settle()

    def entries(self, kind="all", **more):
        return self.ask("entries", scope=dict(more, kind=kind))["entries"]

    def test_subscribing_and_reading(self):
        state = self.ask("state")
        (feed,) = state["feeds"]
        self.assertEqual((feed["title"], feed["folder"], feed["unread"], state["starred"]), ("本地 Feed", "TECH", 3, 0))
        self.assertEqual(self.ask("add", input=self.server.url + "/feed.xml")["error"], "已经订阅过了")
        first, video, odd = self.entries()
        self.assertEqual((first["title"], first["video"], video["video"], first["starred"]), ("中文 标题", 0, 1, False))
        self.assertEqual(self.entries("folder", value="TECH"), self.entries("feed", value=self.feed))
        article = self.ask("article", entry=first["id"])["article"]
        self.assertEqual(article["url"], "https://example.com/1")
        self.assertEqual(article["text"], "Hello link")
        self.assertEqual(
            article["blocks"],
            [
                {"type": "html", "html": '<p>Hello <a href="https://example.com/rel">link</a></p>'},
                {"type": "image", "url": "https://example.com/p.png"},
            ],
        )
        self.assertEqual(self.ask("article", entry=odd["id"])["article"]["url"], "")
        played = self.ask("article", entry=video["id"])["article"]
        self.assertEqual((played["video"], played["video_id"]), (True, "dQw4w9WgXcQ"))
        self.assertEqual((article["video"], article["video_id"]), (False, ""))
        # A picture is only ever asked for from the web.
        self.assertEqual(odd["image"], "")
        self.assertFalse(self.ask("article", entry=10 ** 6)["ok"])
        self.ask("read", entry=first["id"], read=True)
        self.assertEqual(self.ask("state")["feeds"][0]["unread"], 2)
        self.assertEqual(len(self.ask("entries", scope={"kind": "all"}, unread=True, keep=[first["id"]])["entries"]), 3)
        self.ask("read_all", scope={"kind": "all"})
        self.assertEqual(self.ask("state")["feeds"][0]["unread"], 0)
        self.assertEqual(self.ask("nonsense")["error"], "未知命令")

    def test_opening(self):
        first, video, odd = self.entries()
        self.assertTrue(self.ask("open", entry=video["id"])["ok"])
        self.until(lambda: os.path.exists(self.opened))
        with open(self.opened) as file:
            self.assertEqual(file.read(), "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        for request in [{"url": "file:///etc/passwd"}, {"url": "javascript:alert(1)"}, {"entry": odd["id"]}]:
            self.assertEqual(self.ask("open", **request)["error"], "没有可以打开的地址")

    def test_pictures_the_window_cannot_draw(self):
        self.assertFalse(self.ask("picture", url="file:///etc/passwd")["ok"])
        # Only pictures are kept and only two formats are handed to ImageMagick, whatever the server calls the bytes.
        self.assertEqual(self.ask("picture", url=self.server.url + "/p.txt")["error"], "无法显示这张图片")
        with open(self.ask("picture", url=self.server.url + "/p.gif")["path"], "rb") as file:
            self.assertEqual(file.read(), GIF)
        if shutil.which("magick"):
            path = self.ask("picture", url=self.server.url + "/p.webp")["path"]
            with open(path, "rb") as file:
                self.assertTrue(file.read().startswith(b"\x89PNG"))
            self.assertEqual(self.ask("picture", url=self.server.url + "/p.webp")["path"], path)

    def test_subscriptions(self):
        self.ask("rename", feed=self.feed, title="  新名字 ")
        self.ask("move", feed=self.feed, folder="AI")
        self.ask("rename_folder", folder="AI", name="ML")
        feed = self.ask("state")["feeds"][0]
        self.assertEqual((feed["title"], feed["folder"]), ("新名字", "ML"))
        self.ask("delete", feed=self.feed)
        self.assertEqual(self.ask("state")["feeds"], [])
        self.assertEqual(self.entries(), [])

    # MARK: Read Later

    def connect(self):
        self.assertEqual(self.ask("server", url=self.server.url.replace("http://", "") + "/")["url"], self.server.url)
        self.settle()

    def test_starring_needs_a_server(self):
        first = self.entries()[0]
        self.assertEqual(self.ask("star", entry=first["id"], starred=True)["error"], "先在设置里填写 NewRSS 服务器地址")
        self.assertEqual(self.ask("state")["starred"], 0)
        self.assertEqual(self.server.jobs, {})

    def test_read_later_is_taken_over(self):
        self.server.save("https://example.com/old", published=None)  # dated by when the server fetched it
        self.server.save("https://example.com/1", title="服务器上的 <i>标题</i>")
        self.server.save("https://example.com/a?b=1&c=2", published="2025-01-01T00:00:00.000Z")
        self.server.items.append({"id": 9, "sourceUrl": "javascript:alert(1)", "title": "x"})
        self.server.cap, self.server.page = 2, 2
        self.connect()
        state = self.ask("state")
        self.assertEqual((state["starred"], state["server"], state["sync_error"]), (3, self.server.url, ""))
        newest, known, old = self.entries("starred")
        self.assertEqual([row["id"] for row in (newest, known, old)], [-3, -2, -1])
        self.assertEqual(
            (newest["title"], newest["feed"], newest["summary"], newest["starred"], newest["read"], newest["video"]),
            ("feed title 3", "example.com", "saved summary", True, 1, 0),
        )
        self.assertEqual(known["title"], "服务器上的 <i>标题</i>")
        article = self.ask("article", entry=newest["id"])["article"]
        self.assertEqual(
            (article["url"], article["blocks"], article["text"], article["starred"], article["video"]),
            ("https://example.com/a?b=1&c=2", [{"type": "html", "html": "<p>saved text 3</p>"}], "saved text 3", True, False),
        )
        # The feed carries two of the three: the oldest is read on the server.
        old_article = self.ask("article", entry=old["id"])["article"]
        (block,) = old_article["blocks"]
        self.assertIn('<a href="%s/articles/1">' % self.server.url, block["html"])
        self.assertEqual(old_article["text"], "")
        self.assertEqual(old["title"], "https://example.com/old")
        # The entry of the subscribed feed with a saved address carries the mark.
        self.assertEqual([entry["starred"] for entry in self.entries()], [True, False, False])
        self.assertTrue(self.ask("open", entry=newest["id"])["ok"])
        self.until(lambda: os.path.exists(self.opened))

    def test_starring_saves_to_read_later(self):
        first = self.entries()[0]
        self.connect()
        self.reader.POLL = 0.01
        self.assertTrue(self.ask("star", entry=first["id"], starred=True)["ok"])
        # Marked while the server still fetches the article.
        self.assertTrue(self.entries()[0]["starred"])
        self.assertTrue(self.ask("star", entry=first["id"], starred=True)["ok"])
        self.assertEqual(self.ask("star", entry=first["id"], starred=False)["error"], "还在收藏中，稍后再试")
        self.until(lambda: not self.reader.saving)
        self.assertEqual([job["url"] for job in self.server.jobs.values()], ["https://example.com/1"])
        self.assertEqual([item["sourceUrl"] for item in self.server.items], ["https://example.com/1"])
        self.assertEqual(self.ask("state")["starred"], 1)
        (row,) = self.entries("starred")
        self.assertEqual((row["title"], row["starred"]), ("feed title 1", True))
        self.assertTrue(self.ask("article", entry=first["id"])["article"]["starred"])
        self.assertNotIn("notice", [message.get("event") for message in self.messages])
        # Already there: nothing more to ask of the server.
        self.assertTrue(self.ask("star", entry=first["id"], starred=True)["ok"])
        self.assertEqual(len(self.server.jobs), 1)

    def test_an_article_the_server_cannot_fetch(self):
        first = self.entries()[0]
        self.connect()
        self.reader.POLL = 0.01
        self.server.failing = "readability failed to extract article content"
        self.ask("star", entry=first["id"], starred=True)
        self.until(lambda: not self.reader.saving)
        self.until(lambda: {"event": "notice", "text": "收藏失败：" + self.server.failing} in self.messages)
        self.assertFalse(self.entries()[0]["starred"])
        self.assertEqual(self.ask("state")["starred"], 0)

    def test_what_read_later_cannot_hold(self):
        _, video, odd = self.entries()
        self.connect()
        self.assertEqual(self.ask("star", entry=video["id"], starred=True)["error"], "Read Later 存不了视频")
        self.assertEqual(self.ask("star", entry=odd["id"], starred=True)["error"], "这篇文章没有可以收藏的地址")
        self.assertEqual(self.ask("star", entry=10 ** 6, starred=True)["error"], "文章不存在")
        self.assertEqual(self.server.jobs, {})

    def test_unstarring_deletes_from_read_later(self):
        first, video, _ = self.entries()
        self.server.save("https://example.com/1")
        self.server.save("https://example.com/elsewhere")
        self.connect()
        self.assertEqual(self.ask("star", entry=video["id"], starred=False)["error"], "这篇文章不在 Read Later 里")
        self.assertTrue(self.ask("star", entry=first["id"], starred=False)["ok"])
        self.assertEqual([item["id"] for item in self.server.items], [2])
        self.assertFalse(self.entries()[0]["starred"])
        (row,) = self.entries("starred")
        # Another device deleted it in the meantime.
        del self.server.items[:]
        self.assertTrue(self.ask("star", entry=row["id"], starred=False)["ok"])
        self.assertEqual(self.entries("starred"), [])

    def test_a_server_that_cannot_be_reached(self):
        first = self.entries()[0]
        self.server.save("https://example.com/elsewhere")
        self.connect()
        self.server.down = True
        self.sync()
        self.assertIn("读不到 Read Later", self.ask("state")["sync_error"])
        self.assertEqual(len(self.entries("starred")), 1)  # what was read before stays
        self.assertEqual(self.ask("star", entry=first["id"], starred=True)["error"], "HTTP 503")
        self.assertEqual(self.ask("star", entry=-1, starred=False)["error"], "HTTP 503")
        self.assertEqual((self.reader.saving, len(self.entries("starred"))), (set(), 1))
        self.server.down = False
        self.sync()
        self.assertEqual(self.ask("state")["sync_error"], "")

    def test_read_later_is_read_only_when_it_changed(self):
        feed, listing = "/feeds/read later.xml", "/api/read-later/items"
        self.server.save("https://example.com/elsewhere")
        self.connect()

        def asked():
            self.server.asked.clear()
            self.sync()
            return self.server.asked

        self.assertEqual(asked(), [feed])
        self.assertEqual(self.ask("state")["starred"], 1)
        # A list that could not be read is asked for again.
        self.server.save("https://example.com/1")
        self.server.lists_down = True
        self.assertEqual(asked(), [feed, listing])
        self.assertIn("读不到 Read Later", self.ask("state")["sync_error"])
        self.server.lists_down = False
        self.assertEqual(asked(), [feed, listing])
        self.assertEqual((self.ask("state")["starred"], self.ask("state")["sync_error"]), (2, ""))
        self.assertEqual(asked(), [feed])
        # An unchanged feed also ends an error.
        self.server.down = True
        self.sync()
        self.server.down = False
        self.assertEqual(asked(), [feed])
        self.assertEqual(self.ask("state")["sync_error"], "")
        # The feed was given another name.
        self.server.feed_name = "later"
        self.assertEqual(asked(), [feed, "/api/feeds", "/feeds/later.xml", listing])
        self.assertEqual(asked(), ["/feeds/later.xml"])
        # The same server set anew after none has to be read in full.
        self.ask("server", url="")
        self.settle()
        self.connect()
        self.assertEqual(self.ask("state")["starred"], 2)

    def test_server_address(self):
        self.assertEqual(self.ask("server", url="ftp://example.com")["error"], "地址无效")
        self.server.save("https://example.com/elsewhere")
        self.connect()
        self.assertEqual(self.ask("state")["starred"], 1)
        # Another server has another list; none has none.
        self.assertEqual(self.ask("server", url="")["url"], "")
        self.settle()
        state = self.ask("state")
        self.assertEqual((state["server"], state["starred"]), ("", 0))

    def test_json_requests(self):
        self.assertEqual(net.call("GET", self.server.url + "/api/read-later/items?limit=1&offset=0")["total"], 0)
        with self.assertRaises(net.FetchError):
            net.call("GET", self.server.url + "/feed.xml")
        with self.assertRaises(net.FetchError):
            net.call("GET", "file:///etc/passwd")


if __name__ == "__main__":
    unittest.main()
