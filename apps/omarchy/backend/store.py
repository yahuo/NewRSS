"""Subscriptions and entries in SQLite. Same schema as the Apple app."""

import ctypes
import ctypes.util
from functools import cmp_to_key
import re
import sqlite3
import threading
import time

FOLDER_ORDER_SENTINEL = ""
FOLDER_ORDER_SENTINEL_POSITION = -1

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
CREATE TABLE IF NOT EXISTS folder_orders (
  folder TEXT PRIMARY KEY,
  position INTEGER NOT NULL
);
"""


def _fallback_folder_sort_key(name):
    parts = re.split(r"(\d+)", name)
    return (
        [(0, int(part)) if part.isdigit() else (1, part.casefold()) for part in parts],
        name,
    )


_ICU_LOCK = threading.Lock()
_ICU_COLLATOR = None  # False when unavailable, or (coll, ucol_strcollUTF8)


def _load_icu_collator():
    """Loads system ICU (libicui18n on Linux, libicucore on macOS) for zh-CN
    numeric collation matching the server's Intl.Collator('zh-CN', { numeric: true })."""
    candidates = []
    for lib_name in ("icui18n", "icucore"):
        found = ctypes.util.find_library(lib_name)
        if found:
            candidates.append(found)
    candidates.append("/usr/lib/libicucore.dylib")
    for path in candidates:
        try:
            lib = ctypes.CDLL(path)
        except OSError:
            continue
        match = re.search(r"\.so\.(\d+)", path)
        suffixes = ["_" + match.group(1), ""] if match else [""]
        for suffix in suffixes:
            try:
                ucol_open = getattr(lib, "ucol_open" + suffix)
                ucol_set_attr = getattr(lib, "ucol_setAttribute" + suffix)
                ucol_strcoll = getattr(lib, "ucol_strcollUTF8" + suffix)
                ucol_close = getattr(lib, "ucol_close" + suffix)
            except AttributeError:
                continue
            ucol_open.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_int)]
            ucol_open.restype = ctypes.c_void_p
            ucol_set_attr.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
            ucol_strcoll.argtypes = [
                ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32,
                ctypes.c_char_p, ctypes.c_int32, ctypes.POINTER(ctypes.c_int),
            ]
            ucol_strcoll.restype = ctypes.c_int
            ucol_close.argtypes = [ctypes.c_void_p]
            status = ctypes.c_int(0)
            coll = ucol_open(b"zh-CN", ctypes.byref(status))
            if not coll or status.value > 0:
                if coll:
                    ucol_close(coll)
                continue
            status = ctypes.c_int(0)
            # UCOL_NUMERIC_COLLATION = 7, UCOL_ON = 17
            ucol_set_attr(coll, 7, 17, ctypes.byref(status))
            if status.value > 0:
                ucol_close(coll)
                continue
            return coll, ucol_strcoll
    return False


def _sort_folders(names):
    global _ICU_COLLATOR
    names = list(names)
    if len(names) <= 1:
        return names
    with _ICU_LOCK:
        if _ICU_COLLATOR is None:
            _ICU_COLLATOR = _load_icu_collator()
        icu = _ICU_COLLATOR
        if icu:
            coll, ucol_strcoll = icu

            def compare(left, right):
                lb = left.encode("utf-8")
                rb = right.encode("utf-8")
                status = ctypes.c_int(0)
                diff = ucol_strcoll(coll, lb, len(lb), rb, len(rb), ctypes.byref(status))
                if diff != 0:
                    return diff
                return -1 if left < right else (1 if left > right else 0)

            return sorted(names, key=cmp_to_key(compare))
    return sorted(names, key=_fallback_folder_sort_key)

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

    def _existing_folders(self):
        return {
            row["folder"]
            for row in self.db.execute("SELECT DISTINCT folder FROM feeds WHERE folder != ''")
        }

    def _read_folder_order_state(self):
        rows = self.db.execute("SELECT folder FROM folder_orders ORDER BY position ASC, folder ASC").fetchall()
        return len(rows) > 0, [row["folder"] for row in rows if row["folder"] != FOLDER_ORDER_SENTINEL]

    def _replace_folder_order(self, folders):
        self.db.execute("DELETE FROM folder_orders")
        self.db.execute(
            "INSERT INTO folder_orders (folder, position) VALUES (?, ?)",
            (FOLDER_ORDER_SENTINEL, FOLDER_ORDER_SENTINEL_POSITION),
        )
        for position, folder in enumerate(folders):
            self.db.execute(
                "INSERT INTO folder_orders (folder, position) VALUES (?, ?)",
                (folder, position),
            )

    def _clear_folder_order(self):
        self.db.execute("DELETE FROM folder_orders")

    @staticmethod
    def _merge_folder_order(preferred, existing):
        ordered = []
        included = set()
        for folder in preferred:
            if folder in existing and folder not in included:
                included.add(folder)
                ordered.append(folder)
        missing = _sort_folders(folder for folder in existing if folder not in included)
        ordered.extend(missing)
        return ordered

    def folders(self, feeds=None):
        """All non-empty folder names in display order."""
        if feeds is None:
            existing = self._existing_folders()
        else:
            existing = {feed["folder"] for feed in feeds if feed.get("folder")}
        if not existing:
            return []
        has_saved, saved = self._read_folder_order_state()
        if not has_saved:
            return _sort_folders(existing)
        return self._merge_folder_order(saved, existing)

    def set_folder_order(self, requested_folders):
        """Saves custom folder order for existing folders, keeping unlisted ones in relative order."""
        self.db.execute("BEGIN")
        try:
            current = self.folders()
            current_set = set(current)
            next_order = []
            included = set()
            for folder in requested_folders:
                if folder in current_set and folder not in included:
                    included.add(folder)
                    next_order.append(folder)
            for folder in current:
                if folder not in included:
                    included.add(folder)
                    next_order.append(folder)
            self._replace_folder_order(next_order)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        return next_order

    def sync_feeds(self, items, subscriptions_url=None, folders=None):
        """Reconciles local feeds to match `items` in one transaction.

        Feeds whose `url` stays keep their id, entries, read state and icon.
        When `subscriptions_url` is given, it is saved in the same transaction.
        When `folders` is a list, it replaces the saved folder order; when None,
        any saved custom folder order is cleared so folders sort by name.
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
            if folders is None:
                self._clear_folder_order()
            else:
                existing_folders = {item["folder"] for item in items if item.get("folder")}
                self._replace_folder_order(self._merge_folder_order(folders, existing_folders))
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        return added_ids

    def insert_feed(self, url, title, site_url, folder):
        """The new feed's id, or None when the address is already subscribed."""
        self.db.execute("BEGIN")
        try:
            cursor = self.db.execute(
                "INSERT OR IGNORE INTO feeds (url, title, site_url, folder, created_at) VALUES (?, ?, ?, ?, ?)",
                (url, title, site_url, folder, time.time()),
            )
            feed_id = cursor.lastrowid if cursor.rowcount else None
            if feed_id is not None and folder:
                has_saved, saved = self._read_folder_order_state()
                if has_saved:
                    existing = self._existing_folders()
                    preferred = [name for name in saved if name in existing]
                    if folder not in preferred:
                        preferred.append(folder)
                    next_order = self._merge_folder_order(preferred, existing)
                    if next_order != saved:
                        self._replace_folder_order(next_order)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        return feed_id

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
        self.db.execute("BEGIN")
        try:
            cursor = self.db.execute("UPDATE feeds SET folder = ? WHERE id = ?", (folder, feed_id))
            if cursor.rowcount:
                has_saved, saved = self._read_folder_order_state()
                if has_saved:
                    existing = self._existing_folders()
                    preferred = [name for name in saved if name in existing]
                    if folder and folder in existing and folder not in preferred:
                        preferred.append(folder)
                    next_order = self._merge_folder_order(preferred, existing)
                    if next_order != saved:
                        self._replace_folder_order(next_order)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

    def rename_folder(self, old, new):
        if not old or not new or old == new:
            return
        self.db.execute("BEGIN")
        try:
            has_saved, saved = self._read_folder_order_state()
            before_existing = self._existing_folders() if has_saved else set()
            current_before = self.folders() if has_saved else []
            cursor = self.db.execute("UPDATE feeds SET folder = ? WHERE folder = ?", (new, old))
            if cursor.rowcount and has_saved:
                after_existing = self._existing_folders()
                if new in before_existing:
                    preferred = [name for name in current_before if name != old]
                else:
                    preferred = [new if name == old else name for name in current_before]
                next_order = self._merge_folder_order(preferred, after_existing)
                if next_order != saved:
                    self._replace_folder_order(next_order)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

    def delete_feed(self, feed_id):
        self.db.execute("BEGIN")
        try:
            cursor = self.db.execute("DELETE FROM feeds WHERE id = ?", (feed_id,))
            if cursor.rowcount:
                has_saved, saved = self._read_folder_order_state()
                if has_saved:
                    existing = self._existing_folders()
                    next_order = self._merge_folder_order(saved, existing)
                    if next_order != saved:
                        self._replace_folder_order(next_order)
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise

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
