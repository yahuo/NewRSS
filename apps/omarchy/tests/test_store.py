import os
import sqlite3
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "backend"))

from store import Store  # noqa: E402

ALL = {"kind": "all"}
STARRED = {"kind": "starred"}


def item(guid, title="Title", published=1700000000.0, **more):
    base = {
        "guid": guid, "url": "https://example.com/" + guid, "title": title, "author": None, "summary": "summary",
        "content_html": "<p>text</p>", "image_url": None, "video_id": None, "published_at": published,
    }
    base.update(more)
    return base


def saved(number, title="Saved", published=1700000000.0, **more):
    base = {
        "id": number, "url": "https://example.com/%d" % number, "site": "example.com", "title": title, "author": None,
        "summary": "summary", "content_html": "<p>saved text</p>", "image_url": None, "published_at": published,
    }
    base.update(more)
    return base


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.store = Store(os.path.join(self.folder.name, "reader.db"))
        self.feed = self.store.insert_feed("https://example.com/feed", "Feed", None, "TECH")

    def tearDown(self):
        self.store.db.close()
        self.folder.cleanup()

    def ids(self, scope=ALL, unread=False, keep=()):
        return [entry["id"] for entry in self.store.entries(scope, unread, keep)]

    def test_subscribing_twice(self):
        self.assertIsNone(self.store.insert_feed("https://example.com/feed", "Again", None, ""))
        self.assertEqual(len(self.store.feeds()), 1)

    def test_refresh_keeps_read_state_and_date(self):
        self.store.upsert([item("a", published=1700000000.0)], self.feed)
        entry = self.store.entries(ALL, False)[0]
        self.store.set_read(entry["id"], True)
        self.store.upsert([item("a", title="Edited", published=1800000000.0)], self.feed)
        again = self.store.entries(ALL, False)
        self.assertEqual(len(again), 1)
        self.assertEqual((again[0]["title"], again[0]["read"], again[0]["time"]), ("Edited", 1, 1700000000.0))

    def test_dates_in_the_future_and_missing_dates(self):
        self.store.upsert([item("a", published=time.time() + 86400), item("b", published=None)], self.feed)
        for entry in self.store.entries(ALL, False):
            self.assertLessEqual(entry["time"], time.time())

    def test_scopes_and_unread_counts(self):
        other = self.store.insert_feed("https://other.example/feed", "Other", None, "")
        self.store.upsert([item("a", published=3.0), item("b", published=2.0)], self.feed)
        self.store.upsert([item("c", published=1.0)], other)
        a, b, c = self.ids()
        self.assertEqual(self.ids({"kind": "folder", "value": "TECH"}), [a, b])
        self.assertEqual(self.ids({"kind": "feed", "value": other}), [c])
        self.store.set_read(a, True)
        self.assertEqual(self.ids(unread=True), [b, c])
        # An entry read in the list that is showing stays there over a refresh.
        self.assertEqual(self.ids(unread=True, keep=[a]), [a, b, c])
        self.assertEqual({feed["title"]: feed["unread"] for feed in self.store.feeds()}, {"Feed": 1, "Other": 1})
        self.store.mark_all_read({"kind": "folder", "value": "TECH"})
        self.assertEqual(self.ids(unread=True), [c])

    def test_unsubscribing_removes_entries(self):
        self.store.upsert([item("a")], self.feed)
        self.store.delete_feed(self.feed)
        self.assertEqual(self.ids(), [])

    def test_feeds_to_refresh(self):
        self.assertEqual(len(self.store.fetch_states(older_than=900)), 1)
        self.store.record_fetch(self.feed, "etag", None, "https://example.com/")
        self.assertEqual(self.store.fetch_states(older_than=900), [])
        self.assertEqual(self.store.fetch_states()[0]["etag"], "etag")
        self.assertEqual(self.store.feeds()[0]["site_url"], "https://example.com/")
        self.store.record_fetch(self.feed, None, None, None)
        self.assertEqual(self.store.feeds()[0]["site_url"], "https://example.com/")

    def test_icons(self):
        self.assertEqual(self.store.feeds_without_icon(), [])
        self.store.record_not_modified(self.feed)
        self.assertEqual(len(self.store.feeds_without_icon()), 1)
        self.store.set_icon(self.feed, b"")
        self.assertEqual(self.store.feeds_without_icon(), [])
        self.assertEqual(self.store.icons(), {})
        self.store.set_icon(self.feed, b"\x89PNG")
        self.assertEqual(self.store.icons(), {self.feed: b"\x89PNG"})

    # MARK: Saved

    def test_saved_rows_go_by_negative_ids(self):
        self.store.upsert([item("a")], self.feed)
        self.store.replace_saved([saved(1, published=1.0), saved(2, title="Newer", published=2.0, image_url="https://example.com/i.png")])
        newer, older = self.store.entries(STARRED, True)  # the unread filter does not apply
        self.assertEqual((newer["id"], older["id"]), (-2, -1))
        self.assertEqual(
            (newer["title"], newer["feed"], newer["image"], newer["read"], newer["video"], newer["url"]),
            ("Newer", "example.com", "https://example.com/i.png", 1, 0, "https://example.com/2"),
        )
        entry = self.store.entry(-2)
        self.assertEqual((entry["url"], entry["content_html"], entry["video"]), ("https://example.com/2", "<p>saved text</p>", None))
        self.assertIsNone(self.store.entry(-3))
        # Saved rows are no entries of a feed.
        self.assertEqual(len(self.ids()), 1)
        self.assertEqual(self.store.saved(), {"https://example.com/1": 1, "https://example.com/2": 2})

    def test_every_sync_replaces_the_saved_rows(self):
        self.store.replace_saved([saved(1), saved(2)])
        self.store.replace_saved([saved(2, title="Renamed"), saved(3)])
        self.assertEqual({row["title"] for row in self.store.entries(STARRED, False)}, {"Renamed", "Saved"})
        self.assertEqual(sorted(self.store.saved().values()), [2, 3])
        self.store.forget_saved(2)
        self.assertEqual(list(self.store.saved().values()), [3])
        # Rows that cannot be stored leave the list as it was.
        with self.assertRaises(Exception):
            self.store.replace_saved([saved(4), {"id": 5}])
        self.assertEqual(list(self.store.saved().values()), [3])

    def test_settings(self):
        self.assertEqual(self.store.setting("server"), "")
        self.store.set_setting("server", "http://a.example:8787")
        self.store.set_setting("server", "http://b.example:8787")
        self.assertEqual(self.store.setting("server"), "http://b.example:8787")

    def test_sync_feeds_is_transactional_and_preserves_matching_feed(self):
        self.store.upsert([item("a")], self.feed)
        entry = self.store.entries(ALL, False)[0]
        self.store.set_read(entry["id"], True)
        self.store.set_icon(self.feed, b"\x89PNG")
        extra = self.store.insert_feed("https://extra.example/feed", "Extra", None, "OLD")
        self.store.upsert([item("x")], extra)

        added = self.store.sync_feeds(
            [
                {"url": "https://example.com/feed", "title": "Renamed", "folder": "AI/LLM"},
                {"url": "https://new.example/feed?a=1&b=2", "title": "New", "folder": "News"},
            ],
            subscriptions_url="http://127.0.0.1:8787/subscriptions.opml",
        )
        self.assertEqual(len(added), 1)
        self.assertEqual(self.store.setting("subscriptions_url"), "http://127.0.0.1:8787/subscriptions.opml")
        feeds = {row["url"]: row for row in self.store.feeds()}
        self.assertEqual(set(feeds.keys()), {"https://example.com/feed", "https://new.example/feed?a=1&b=2"})
        self.assertEqual(feeds["https://example.com/feed"]["id"], self.feed)
        self.assertEqual(feeds["https://example.com/feed"]["title"], "Renamed")
        self.assertEqual(feeds["https://example.com/feed"]["folder"], "AI/LLM")
        self.assertEqual(self.store.icons(), {self.feed: b"\x89PNG"})
        self.assertEqual(self.store.entries({"kind": "feed", "value": self.feed}, False)[0]["read"], 1)
        self.assertEqual(self.store.entries({"kind": "feed", "value": extra}, False), [])

        # Rollback on failure leaves both feeds and setting unchanged.
        with self.assertRaises(Exception):
            self.store.sync_feeds(
                [{"url": "https://dup.example/1", "title": "1", "folder": ""}, {"url": "https://dup.example/1", "title": "2", "folder": ""}],
                subscriptions_url="http://127.0.0.1:9999/subscriptions.opml",
            )
        self.assertEqual(self.store.setting("subscriptions_url"), "http://127.0.0.1:8787/subscriptions.opml")
        self.assertEqual(
            {row["url"] for row in self.store.feeds()},
            {"https://example.com/feed", "https://new.example/feed?a=1&b=2"},
        )

    def test_folder_order_defaults_and_local_rules(self):
        self.store.insert_feed("https://example.com/f1", "F1", None, "Folder 10")
        self.store.insert_feed("https://example.com/f2", "F2", None, "Folder 2")
        self.store.insert_feed("https://example.com/f3", "F3", None, "Alpha")
        self.store.insert_feed("https://example.com/f4", "F4", None, "")
        self.store.insert_feed("https://example.com/f_zh1", "ZH1", None, "新闻")
        self.store.insert_feed("https://example.com/f_zh2", "ZH2", None, "科技")
        # Default order before customization: zh-CN numeric collation matching the server.
        self.assertEqual(self.store.folders(), ["科技", "新闻", "Alpha", "Folder 2", "Folder 10", "TECH"])

        # Custom order persists and new folders append to the end.
        self.assertEqual(
            self.store.set_folder_order(["TECH", "Folder 10", "Alpha", "Folder 2", "新闻", "科技"]),
            ["TECH", "Folder 10", "Alpha", "Folder 2", "新闻", "科技"],
        )
        new_id = self.store.insert_feed("https://example.com/f5", "F5", None, "AAA")
        self.assertEqual(self.store.folders(), ["TECH", "Folder 10", "Alpha", "Folder 2", "新闻", "科技", "AAA"])

        # Renaming a folder to a new name keeps its position.
        self.store.rename_folder("Folder 10", "Beta")
        self.assertEqual(self.store.folders(), ["TECH", "Beta", "Alpha", "Folder 2", "新闻", "科技", "AAA"])

        # Renaming a folder to an existing name merges and keeps the existing folder's position.
        self.store.rename_folder("TECH", "Folder 2")
        self.assertEqual(self.store.folders(), ["Beta", "Alpha", "Folder 2", "新闻", "科技", "AAA"])

        # Emptying a folder via move or delete removes its saved position; recreating appends at end.
        self.store.move_feed(new_id, "")
        self.assertEqual(self.store.folders(), ["Beta", "Alpha", "Folder 2", "新闻", "科技"])
        self.store.move_feed(new_id, "AAA")
        self.assertEqual(self.store.folders(), ["Beta", "Alpha", "Folder 2", "新闻", "科技", "AAA"])

        # Deleting all feeds keeps the custom-order mode (sentinel), so newly added folders follow insertion order.
        for row in self.store.feeds():
            self.store.delete_feed(row["id"])
        self.assertEqual(self.store.folders(), [])
        self.store.insert_feed("https://example.com/z", "Z", None, "Zulu")
        self.store.insert_feed("https://example.com/a", "A", None, "Alpha")
        self.assertEqual(self.store.folders(), ["Zulu", "Alpha"])

    def test_legacy_database_upgrade_opens_and_supports_folder_order(self):
        legacy_path = os.path.join(self.folder.name, "legacy.db")
        conn = sqlite3.connect(legacy_path)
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
            ("https://example.com/z", "Z Feed", "Zulu", 1.0),
        )
        conn.execute(
            "INSERT INTO feeds (url, title, folder, created_at) VALUES (?, ?, ?, ?)",
            ("https://example.com/a", "A Feed", "Alpha", 1.0),
        )
        conn.commit()
        conn.close()

        upgraded = Store(legacy_path)
        self.addCleanup(upgraded.db.close)
        self.assertEqual(upgraded.folders(), ["Alpha", "Zulu"])
        self.assertEqual(upgraded.set_folder_order(["Zulu", "Alpha"]), ["Zulu", "Alpha"])
        upgraded.db.close()

        reopened = Store(legacy_path)
        self.addCleanup(reopened.db.close)
        self.assertEqual(reopened.folders(), ["Zulu", "Alpha"])


if __name__ == "__main__":
    unittest.main()
