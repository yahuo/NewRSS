"""Subscriptions and entries in SQLite. Same schema as the Apple app."""

import sqlite3
import time

SCHEMA = """
CREATE TABLE IF NOT EXISTS feeds (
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
CREATE TABLE IF NOT EXISTS entries (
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
CREATE INDEX IF NOT EXISTS entries_published ON entries(published_at DESC);
CREATE INDEX IF NOT EXISTS entries_feed_read ON entries(feed_id, read);
CREATE TABLE IF NOT EXISTS saved (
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
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""

# `saved` is a copy of the Read Later list on the NewRSS server, replaced by
# every sync; `id` is the server's. Among entries such a row goes by its
# negative id.


def _filter(scope):
    """SQL condition and parameters for {"kind": "all" | "folder" | "feed", "value": …}."""
    kind = (scope or {}).get("kind")
    if kind == "folder":
        return "f.folder = ?", [scope.get("value")]
    if kind == "feed":
        return "e.feed_id = ?", [scope.get("value")]
    return "1", []


class Store:
    """Used from several threads; the caller holds one lock around every call."""

    def __init__(self, path):
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA foreign_keys = ON")
        self.db.execute("PRAGMA journal_mode = WAL")
        self.db.executescript(SCHEMA)

    def _rows(self, sql, parameters=()):
        return [dict(row) for row in self.db.execute(sql, parameters)]

    # MARK: Feeds

    def feeds(self):
        return self._rows(
            """
            SELECT f.id, f.url, f.title, f.site_url, f.folder, f.last_error AS error,
              (SELECT COUNT(*) FROM entries e WHERE e.feed_id = f.id AND e.read = 0) AS unread
            FROM feeds f ORDER BY f.title COLLATE NOCASE
            """
        )

    def fetch_states(self, feed_id=None, older_than=None, feed_ids=None):
        """Feeds to refresh: one, a given set, all, or those not fetched for `older_than` seconds."""
        if feed_ids is not None:
            ids = [int(item) for item in feed_ids]
            if not ids:
                return []
            return self._rows(
                "SELECT id, url, etag, last_modified FROM feeds WHERE id IN (%s)" % ",".join("?" * len(ids)),
                ids,
            )
        return self._rows(
            """
            SELECT id, url, etag, last_modified FROM feeds
            WHERE (?1 IS NULL OR id = ?1) AND (?2 IS NULL OR last_fetched_at IS NULL OR last_fetched_at < ?2)
            """,
            (feed_id, None if older_than is None else time.time() - older_than),
        )

    def feed(self, feed_id):
        rows = self._rows("SELECT id, url, title, site_url, folder FROM feeds WHERE id = ?", (feed_id,))
        return rows[0] if rows else None

    def feed_by_url(self, url):
        rows = self._rows("SELECT id, url, title, site_url, folder FROM feeds WHERE url = ?", (url,))
        return rows[0] if rows else None

    def feeds_in_folder(self, folder):
        return self._rows("SELECT id, url, title, site_url, folder FROM feeds WHERE folder = ?", (folder,))

    def sync_feeds(self, items, subscriptions_url=None):
        """Reconciles local feeds to match `items` in one transaction.

        Feeds whose `url` stays keep their id, entries, read state and icon.
        When `subscriptions_url` is given, it is saved in the same transaction.
        Returns the ids of newly inserted feeds.
        """
        now = time.time()
        added_ids = []
        self.db.execute("BEGIN")
        try:
            existing = {
                row["url"]: (row["id"], row["title"], row["folder"])
                for row in self.db.execute("SELECT id, url, title, folder FROM feeds")
            }
            remote_urls = {item["url"] for item in items}
            for item in items:
                url = item["url"]
                title = item["title"] or url
                folder = item["folder"]
                if url in existing:
                    feed_id, old_title, old_folder = existing[url]
                    if old_title != title or old_folder != folder:
                        self.db.execute("UPDATE feeds SET title = ?, folder = ? WHERE id = ?", (title, folder, feed_id))
                else:
                    cursor = self.db.execute(
                        "INSERT INTO feeds (url, title, site_url, folder, created_at) VALUES (?, ?, NULL, ?, ?)",
                        (url, title, folder, now),
                    )
                    added_ids.append(cursor.lastrowid)
            for url, (feed_id, _, _) in existing.items():
                if url not in remote_urls:
                    self.db.execute("DELETE FROM feeds WHERE id = ?", (feed_id,))
            if subscriptions_url is not None:
                self.db.execute(
                    "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
                    ("subscriptions_url", subscriptions_url),
                )
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        return added_ids

    def insert_feed(self, url, title, site_url, folder):
        """The new feed's id, or None when the address is already subscribed."""
        cursor = self.db.execute(
            "INSERT OR IGNORE INTO feeds (url, title, site_url, folder, created_at) VALUES (?, ?, ?, ?, ?)",
            (url, title, site_url, folder, time.time()),
        )
        return cursor.lastrowid if cursor.rowcount else None

    def record_fetch(self, feed_id, etag, modified, site_url):
        self.db.execute(
            """
            UPDATE feeds SET etag = ?, last_modified = ?, site_url = COALESCE(?, site_url), last_error = NULL,
              last_fetched_at = ? WHERE id = ?
            """,
            (etag, modified, site_url, time.time(), feed_id),
        )

    def record_not_modified(self, feed_id):
        self.db.execute("UPDATE feeds SET last_error = NULL, last_fetched_at = ? WHERE id = ?", (time.time(), feed_id))

    def record_error(self, feed_id, message):
        self.db.execute("UPDATE feeds SET last_error = ? WHERE id = ?", (message, feed_id))

    def rename_feed(self, feed_id, title):
        self.db.execute("UPDATE feeds SET title = ? WHERE id = ?", (title, feed_id))

    def move_feed(self, feed_id, folder):
        self.db.execute("UPDATE feeds SET folder = ? WHERE id = ?", (folder, feed_id))

    def rename_folder(self, old, new):
        self.db.execute("UPDATE feeds SET folder = ? WHERE folder = ?", (new, old))

    def delete_feed(self, feed_id):
        self.db.execute("DELETE FROM feeds WHERE id = ?", (feed_id,))

    # MARK: Icons

    def icons(self):
        """`icon` is NULL until it was looked up, then the image or an empty blob
        for a site that has none."""
        return {row["id"]: row["icon"] for row in self.db.execute("SELECT id, icon FROM feeds WHERE length(icon) > 0")}

    def feeds_without_icon(self):
        """Feeds fetched at least once (so their site is known) whose icon was not looked up yet."""
        return self._rows("SELECT id, url, site_url FROM feeds WHERE icon IS NULL AND last_fetched_at IS NOT NULL")

    def set_icon(self, feed_id, icon):
        self.db.execute("UPDATE feeds SET icon = ? WHERE id = ?", (icon, feed_id))

    # MARK: Entries

    def upsert(self, items, feed_id):
        """Inserts new items and refreshes the content of known ones. Read state
        and the original date of a known item are kept."""
        now = time.time()
        self.db.execute("BEGIN")
        try:
            for item in items:
                self.db.execute(
                    """
                    INSERT INTO entries
                      (feed_id, guid, url, title, author, summary, content_html, image_url, video_id, published_at,
                       fetched_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(feed_id, guid) DO UPDATE SET
                      url = excluded.url, title = excluded.title, author = excluded.author,
                      summary = excluded.summary, content_html = excluded.content_html,
                      image_url = excluded.image_url, video_id = excluded.video_id
                    """,
                    (
                        feed_id, item["guid"], item["url"], item["title"], item["author"], item["summary"],
                        item["content_html"], item["image_url"], item["video_id"],
                        min(item["published_at"] or now, now), now,
                    ),
                )
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

    def entries(self, scope, unread_only, keep=(), limit=500):
        """`keep` are read entries the list already shows: they stay in an
        unread-only list so a refresh does not pull them from under the reader."""
        if (scope or {}).get("kind") == "starred":
            return self._rows(
                """
                SELECT -id AS id, NULL AS feed_id, site AS feed, title, substr(summary, 1, 160) AS summary,
                  image_url AS image, 0 AS video, published_at AS time, 1 AS read, url
                FROM saved ORDER BY published_at DESC, id DESC LIMIT ?
                """,
                (limit,),
            )
        condition, parameters = _filter(scope)
        if unread_only:
            kept = [int(entry_id) for entry_id in keep][:limit]
            condition += " AND (e.read = 0 OR e.id IN (%s))" % ",".join("?" * len(kept))
            parameters += kept
        return self._rows(
            """
            SELECT e.id, e.feed_id, f.title AS feed, e.title, substr(e.summary, 1, 160) AS summary, e.image_url AS image,
              e.video_id IS NOT NULL AS video, e.published_at AS time, e.read, e.url
            FROM entries e JOIN feeds f ON f.id = e.feed_id
            WHERE %s ORDER BY e.published_at DESC, e.id DESC LIMIT %d
            """
            % (condition, limit),
            parameters,
        )

    def entry(self, entry_id):
        """A negative id is a saved row."""
        if isinstance(entry_id, int) and entry_id < 0:
            rows = self._rows(
                """
                SELECT -id AS id, NULL AS feed_id, site AS feed, title, url, author, content_html, image_url AS image,
                  NULL AS video, published_at AS time
                FROM saved WHERE id = ?
                """,
                (-entry_id,),
            )
        else:
            rows = self._rows(
                """
                SELECT e.id, e.feed_id, f.title AS feed, e.title, e.url, e.author, e.content_html,
                  e.image_url AS image, e.video_id AS video, e.published_at AS time
                FROM entries e JOIN feeds f ON f.id = e.feed_id WHERE e.id = ?
                """,
                (entry_id,),
            )
        return rows[0] if rows else None

    def set_read(self, entry_id, read):
        self.db.execute("UPDATE entries SET read = ? WHERE id = ?", (1 if read else 0, entry_id))

    def mark_all_read(self, scope):
        condition, parameters = _filter(scope)
        self.db.execute(
            """
            UPDATE entries SET read = 1 WHERE read = 0 AND id IN (
              SELECT e.id FROM entries e JOIN feeds f ON f.id = e.feed_id WHERE %s)
            """
            % condition,
            parameters,
        )

    # MARK: Saved

    def replace_saved(self, items):
        """`items` have id, url, site, title, author, summary, content_html, image_url and published_at."""
        self.db.execute("BEGIN")
        try:
            self.db.execute("DELETE FROM saved")
            self.db.executemany(
                """
                INSERT OR REPLACE INTO saved (id, url, site, title, author, summary, content_html, image_url, published_at)
                VALUES (:id, :url, :site, :title, :author, :summary, :content_html, :image_url, :published_at)
                """,
                items,
            )
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

    def saved(self):
        """The server's id of everything saved, by address."""
        return {row["url"]: row["id"] for row in self.db.execute("SELECT url, id FROM saved")}

    def forget_saved(self, saved_id):
        self.db.execute("DELETE FROM saved WHERE id = ?", (saved_id,))

    # MARK: Settings

    def setting(self, key):
        row = self.db.execute("SELECT value FROM settings WHERE key = ?", (key,)).fetchone()
        return row[0] if row else ""

    def set_setting(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", (key, value))
