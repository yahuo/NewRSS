"""The reader's backend: one process per open window, speaking JSON lines.

A request is {"id": n, "cmd": name, …} on stdin and is answered by
{"id": n, "ok": true, …} or {"id": n, "ok": false, "error": text} on stdout.
Lines without an id are events: {"event": "changed"} when feeds, entries or
what is saved changed, {"event": "refreshing", "value": bool}, and
{"event": "notice", "text": …} when something started earlier failed.
"""

import argparse
import hashlib
import json
import os
import queue
import subprocess
import sys
import threading
import time
import zlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from urllib.parse import quote, urlsplit

import article
import i18n
import languages
import net
import translation
from feedparse import escape, export_opml, parse_date, valid_video_id
from store import Store


class Failure(Exception):
    """Something to tell the user."""


SUBSCRIPTIONS_SUFFIX = "/subscriptions.opml"


def _has_control(text):
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in text)


def _subscriptions_api(url):
    return url[:-len(SUBSCRIPTIONS_SUFFIX)] + "/api/subscriptions"


def _parse_subscriptions(answer):
    if not isinstance(answer, dict) or answer.get("ok") is not True:
        raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
    items = answer.get("subscriptions")
    if not isinstance(items, list):
        raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
    parsed = []
    seen = set()
    for item in items:
        if not isinstance(item, dict):
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        url, title, folder = item.get("url"), item.get("title"), item.get("folder")
        if (
            not isinstance(url, str)
            or not url
            or url != url.strip()
            or " " in url
            or _has_control(url)
            or not net.is_web(url)
        ):
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        if not isinstance(title, str) or not isinstance(folder, str):
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        if url in seen:
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        seen.add(url)
        parsed.append({"url": url, "title": title, "folder": folder})
    return parsed


def _parse_folders(answer, required=False):
    if "folders" not in answer:
        if required:
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        return None
    raw = answer.get("folders")
    if not isinstance(raw, list):
        raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
    parsed = []
    seen = set()
    for name in raw:
        if not isinstance(name, str) or not name or name != name.strip() or _has_control(name):
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        if name in seen:
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        seen.add(name)
        parsed.append(name)
    return parsed


class Reader:
    def __init__(self, data_dir, cache_dir, opener, emit):
        os.makedirs(data_dir, exist_ok=True)
        self.icon_dir = os.path.join(cache_dir, "icons")
        os.makedirs(self.icon_dir, exist_ok=True)
        self.picture_dir = os.path.join(cache_dir, "pictures")
        os.makedirs(self.picture_dir, exist_ok=True)
        self._forget_pictures()
        self.store = Store(os.path.join(data_dir, "reader.db"))
        self.lock = threading.Lock()  # around every use of the store
        self.refreshing = threading.Lock()
        self.loading_icons = threading.Lock()
        self.syncing = threading.Lock()
        self.sync_wanted = threading.Event()
        self.sync_error = ""
        self.sub_write_lock = threading.Lock()
        self.sub_seq = 0
        self.sub_applied_seq = 0
        self.sub_save_seq = 0
        self.sub_url_epoch = 0
        self.subscriptions_sync_error = ""
        self._move_queue = queue.Queue()
        self._move_worker = None
        self._move_worker_lock = threading.Lock()
        self._move_pending = 0
        self.saving = set()  # addresses the server is fetching for its Read Later
        self.opener = opener
        self.emit = emit

    def _ui_language(self):
        value = self.store.setting("ui.language")
        return value if languages.is_ui_supported(value) else ""

    def _resolved_ui_language(self):
        with self.lock:
            saved = self._ui_language()
        return languages.resolve_ui(saved)

    def _t(self, key, lang=None, **params):
        return i18n.t(self._resolved_ui_language() if lang is None else lang, key, **params)

    def _error_text(self, error, lang=None):
        if isinstance(error, net.FetchError) and error.key:
            return self._t(error.key, lang)
        return str(error)

    def dispatch(self, request):
        """Routes a JSON request: folder moves run strictly FIFO on a dedicated
        worker thread; other network commands run on their own threads;
        everything else answers immediately."""
        cmd = request.get("cmd")
        if cmd == "move_folder":
            with self.lock:
                context = (self.store.setting("subscriptions_url"), self.sub_url_epoch)
                self._move_pending += 1
            self._ensure_move_worker()
            self._move_queue.put((request, context))
        elif cmd in (
            "add", "star", "picture", "models", "translate",
            "subscriptions_url", "rename", "move", "rename_folder", "delete",
        ):
            threading.Thread(target=self.handle, args=(request,), daemon=True).start()
        else:
            self.handle(request)

    def _ensure_move_worker(self):
        with self._move_worker_lock:
            if self._move_worker is not None and self._move_worker.is_alive():
                return
            self._move_worker = threading.Thread(target=self._run_move_queue, daemon=True)
            self._move_worker.start()

    def _run_move_queue(self):
        while True:
            request, context = self._move_queue.get()
            try:
                self.handle(request, _context=context)
            finally:
                with self.lock:
                    self._move_pending = max(0, self._move_pending - 1)
                self._move_queue.task_done()

    def handle(self, request, _context=None):
        reply = {"id": request.get("id"), "ok": True}
        try:
            command = getattr(self, "cmd_" + str(request.get("cmd")), None)
            if command is None:
                raise Failure(self._t("error.unknown_command"))
            if _context is not None and request.get("cmd") == "move_folder":
                result = self.cmd_move_folder(request, _context=_context)
            else:
                result = command(request)
            reply.update(result or {})
        except (Failure, net.FetchError) as error:
            reply = {"id": request.get("id"), "ok": False, "error": self._error_text(error)}
        except Exception as error:  # a broken request must not take the window's backend down
            reply = {"id": request.get("id"), "ok": False, "error": "%s: %s" % (type(error).__name__, error)}
        self.emit(reply)

    # MARK: Browsing

    def cmd_state(self, _):
        with self.lock:
            feeds = self.store.feeds()
            folders = self.store.folders(feeds)
            icons = self.store.icons()
            starred = len(self.store.saved())
            server = self.store.setting("server")
            subscriptions_url = self.store.setting("subscriptions_url")
            subscriptions_sync_error = self.subscriptions_sync_error
            ai = self._ai()
            bilingual = self.store.setting("subtitles.bilingual") == "1"
            subtitle_language = self._subtitle_language()
            ui_language = self._ui_language()
        for feed in feeds:
            feed["icon"] = self._icon_file(icons.get(feed["id"]))
        system_ui_language = languages.system_ui_language()
        return {
            "feeds": feeds, "folders": folders, "starred": starred, "server": server, "sync_error": self.sync_error,
            "subscriptions_url": subscriptions_url, "subscriptions_sync_error": subscriptions_sync_error,
            "ai": ai, "bilingual": bilingual, "subtitle_language": subtitle_language,
            "system_language": languages.system_language(), "subtitle_languages": languages.choices(),
            "ui_language": ui_language, "system_ui_language": system_ui_language,
            "resolved_ui_language": ui_language or system_ui_language, "ui_languages": languages.ui_choices(),
        }

    def _icon_file(self, icon):
        """The window draws logos from files: the stored bytes, written out once."""
        if not icon:
            return ""
        path = os.path.join(self.icon_dir, "%08x-%d" % (zlib.crc32(icon), len(icon)))
        if not os.path.exists(path):
            with open(path + ".part", "wb") as file:
                file.write(icon)
            os.replace(path + ".part", path)
        return path

    def cmd_entries(self, request):
        with self.lock:
            entries = self.store.entries(request.get("scope"), bool(request.get("unread")), request.get("keep") or ())
            saved = self.store.saved()
        for entry in entries:
            entry["starred"] = self._is_saved(entry.pop("url"), saved)
            entry["image"] = entry["image"] if net.is_web(entry["image"]) else ""
        return {"entries": entries}

    def _is_saved(self, url, saved):
        """Whether the server's Read Later has the address, or is fetching it."""
        url = _address(url)
        return url in saved or url in self.saving

    def cmd_article(self, request):
        with self.lock:
            entry = self.store.entry(request.get("entry"))
            saved = self.store.saved()
            server = self.store.setting("server")
            ui_lang = languages.resolve_ui(self._ui_language())
        if entry is None:
            raise Failure(self._t("error.article_not_found", ui_lang))
        content_html = entry.pop("content_html")
        is_fallback = entry["id"] < 0 and content_html == _read_later_fallback(server, -entry["id"])
        display_html = (
            _read_later_fallback(server, -entry["id"], self._t("article.read_on_newrss", ui_lang))
            if is_fallback
            else content_html
        )
        blocks = article.blocks(display_html, entry["url"])
        text = "" if is_fallback else article.plain_text(content_html)
        image = entry["image"] if net.is_web(entry["image"]) else ""
        # The feed's own picture leads the article unless the text already shows pictures.
        if not entry["video"] and any(block["type"] == "image" for block in blocks):
            image = ""
        # The window writes the id into the page that plays the video.
        video = entry["video"] if valid_video_id(entry["video"]) else ""
        entry.update(
            blocks=blocks, text=text, image=image, video=bool(video), video_id=video,
            starred=self._is_saved(entry["url"], saved), url=entry["url"] if net.is_web(entry["url"]) else "",
        )
        return {"article": entry}

    def cmd_read(self, request):
        with self.lock:
            self.store.set_read(request.get("entry"), bool(request.get("read")))

    def cmd_read_all(self, request):
        with self.lock:
            self.store.mark_all_read(request.get("scope"))

    def cmd_open(self, request):
        """Opens an entry's page, or a link in its text, in a web app window."""
        url = request.get("url")
        if url is None:
            with self.lock:
                entry = self.store.entry(request.get("entry")) or {}
            url = entry.get("url")
        if not net.is_web(url):
            raise Failure(self._t("error.no_openable_url"))
        try:
            subprocess.Popen(
                [self.opener, url], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as error:
            raise Failure(self._t("error.open_failed", error=error)) from None

    def cmd_picture(self, request):
        """A picture the window failed to show, as a file it can draw: one it
        has no reader for is converted, one its server refused to the window is
        fetched here."""
        url = request.get("url")
        if not net.is_web(url):
            raise Failure(self._t("error.invalid_url"))
        path = os.path.join(self.picture_dir, hashlib.sha256(url.encode("utf-8")).hexdigest()[:40])
        if os.path.exists(path):
            os.utime(path)
            return {"path": path}
        data = net.drawable(net.get(url, accept="image/*")[2])
        if not data:
            raise Failure(self._t("error.unreadable_image"))
        part = "%s.%d" % (path, threading.get_ident())
        with open(part, "wb") as file:
            file.write(data)
        os.replace(part, path)
        return {"path": path}

    def _forget_pictures(self):
        """Pictures nobody looked at for a month are dropped."""
        for name in os.listdir(self.picture_dir):
            path = os.path.join(self.picture_dir, name)
            try:
                if time.time() - os.path.getmtime(path) > 30 * 86400:
                    os.remove(path)
            except OSError:
                pass

    # MARK: Saved

    # 收藏 is the Read Later list of the user's NewRSS server: saving an entry
    # asks the server to fetch its article, and the list here is a copy of the
    # server's.

    POLL = 2  # seconds between two looks at a job
    PATIENCE = 150  # looks before a job is left to the next sync

    def cmd_star(self, request):
        """Saves an entry to the server's Read Later, or deletes it from there."""
        with self.lock:
            entry = self.store.entry(request.get("entry"))
            server = self.store.setting("server")
            saved = self.store.saved()
        if entry is None:
            raise Failure(self._t("error.article_not_found"))
        if not server:
            raise Failure(self._t("error.no_server"))
        url = _address(entry["url"])
        if not request.get("starred"):
            if url not in saved:
                raise Failure(self._t("error.still_saving" if url in self.saving else "error.not_in_read_later"))
            try:
                net.call("DELETE", "%s/api/read-later/items/%d" % (server, saved[url]))
            except net.FetchError as error:
                if error.status != 404:  # 404: another device deleted it already
                    raise
            with self.lock:
                self.store.forget_saved(saved[url])
            return
        if entry["video"]:
            raise Failure(self._t("error.cannot_star_video"))
        if not net.is_web(url):
            raise Failure(self._t("error.no_star_url"))
        if url in saved or url in self.saving:
            return
        job = net.call("POST", server + "/api/read-later/jobs", {"url": url}).get("jobId")
        if not isinstance(job, str):
            raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
        self.saving.add(url)
        threading.Thread(target=self._await_saved, args=(server, job, url), daemon=True).start()

    def _await_saved(self, server, job, url):
        """Waits until the server fetched the article, then takes over its list."""
        error = ""
        try:
            for _ in range(self.PATIENCE):
                time.sleep(self.POLL)
                answer = net.call("GET", "%s/api/read-later/jobs/%s" % (server, quote(job, safe="")))
                if answer.get("status") == "failed":
                    error = str(answer.get("error") or self._t("error.server_no_reason"))
                if answer.get("status") in ("done", "failed"):
                    break
        except net.FetchError as failure:
            error = self._error_text(failure)
        self.sync()
        self.saving.discard(url)
        if error:
            self.emit({"event": "notice", "text": self._t("error.star_failed", error=error)})
        self.emit({"event": "changed"})

    def cmd_server(self, request):
        """Sets the address of the NewRSS server; empty for none."""
        url = str(request.get("url") or "").strip().rstrip("/")
        if url and "://" not in url:
            url = "http://" + url
        if url and (not net.is_web(url) or " " in url):
            raise Failure(self._t("error.invalid_url"))
        with self.lock:
            if url != self.store.setting("server"):
                self.store.set_setting("server", url)
                self._store_saved([], "", "")  # another server has another list
        self.sync_error = ""
        threading.Thread(target=self.sync, daemon=True).start()
        return {"url": url}

    def sync(self):
        """Takes over the server's Read Later list. A request that arrives
        while one runs makes it run once more."""
        self.sync_wanted.set()
        while self.sync_wanted.is_set() and self.syncing.acquire(blocking=False):
            try:
                self.sync_wanted.clear()
                self._sync()
            finally:
                self.syncing.release()

    def _sync(self):
        with self.lock:
            server = self.store.setting("server")
            feed, etag = self.store.setting("saved_feed"), self.store.setting("saved_etag")
        if not server:
            return
        try:
            changed = self._read_later(server, feed, etag)
            with self.lock:
                if changed and self.store.setting("server") == server:
                    self._store_saved(*changed)
            self.sync_error = ""
        except net.FetchError as error:
            self.sync_error = self._t("error.read_later_sync", error=self._error_text(error))
        self.emit({"event": "changed"})

    def _store_saved(self, items, feed, etag):
        """The ETag goes last: one without its list would hide the list for good."""
        self.store.replace_saved(items)
        self.store.set_setting("saved_feed", feed)
        self.store.set_setting("saved_etag", etag)

    @staticmethod
    def _read_later(server, feed, etag):
        """What the server's Read Later holds, with the address and the ETag of
        its feed, or None when that feed did not change since `etag`. The list
        names every item; their text is in the feed, which carries only the
        newest ones. The feed is read first: what is saved in between changes
        its ETag and is seen the next time."""
        fetched = None
        if feed:
            try:
                fetched = net.refresh(feed, etag, None)
                if fetched is None:
                    return None
            except net.FetchError as error:
                if error.status != 404:  # 404: the feed goes by another name now
                    raise
        if fetched is None:
            feed = ""
            feeds = net.call("GET", server + "/api/feeds").get("feeds")
            for row in feeds if isinstance(feeds, list) else []:
                if isinstance(row, dict) and row.get("isManaged") and isinstance(row.get("name"), str):
                    feed = "%s/feeds/%s.xml" % (server, quote(row["name"], safe=""))
                    fetched = net.refresh(feed, None, None)
                    break
        texts = {item["url"]: item for item in fetched["feed"]["items"]} if fetched else {}
        listed = []
        while True:
            page = net.call("GET", "%s/api/read-later/items?limit=100&offset=%d" % (server, len(listed)))
            items = page.get("items")
            if not isinstance(items, list):
                raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
            listed += items
            if not items or len(listed) >= page.get("total", 0):
                break
        saved = []
        for item in listed:
            if not isinstance(item, dict):
                continue
            number, url, title = item.get("id"), item.get("sourceUrl"), item.get("title")
            if type(number) is not int or number <= 0 or not isinstance(url, str) or not net.is_web(url):
                continue
            text = texts.get(url) or {}
            saved.append(
                {
                    "id": number,
                    "url": url,
                    "site": urlsplit(url).hostname,
                    "title": title if isinstance(title, str) and title else text.get("title") or url,
                    "author": text.get("author"),
                    "summary": text.get("summary") or "",
                    # An item the feed no longer carries is read on the server.
                    "content_html": text.get("content_html") or _read_later_fallback(server, number),
                    "image_url": text.get("image_url"),
                    "published_at": parse_date(str(item.get("sourcePublishedAt") or item.get("refreshedAt") or ""))
                    or time.time(),
                }
            )
        return saved, feed, (fetched["etag"] or "") if fetched else ""

    # MARK: Subtitles

    # A video's subtitles are translated by an OpenAI-compatible service, the
    # one the user names in the settings.

    def _ai(self):
        return {name: self.store.setting("ai." + name.replace("_", "-")) for name in ("base_url", "api_key", "model")}

    def cmd_ai(self, request):
        """Sets the service that translates subtitles; an empty address for none."""
        ai = {name: str(request.get(name) or "").strip() for name in ("base_url", "api_key", "model")}
        ai["base_url"] = ai["base_url"].rstrip("/")
        if ai["base_url"]:
            if not net.is_web(ai["base_url"]) or " " in ai["base_url"]:
                raise Failure(self._t("error.invalid_url"))
            if not ai["model"]:
                raise Failure(self._t("error.no_model"))
        with self.lock:
            for name, value in ai.items():
                self.store.set_setting("ai." + name.replace("_", "-"), value)
        return {"ai": ai}

    def cmd_models(self, request):
        """The models the service at an address offers, for the settings to
        choose one from."""
        base_url = str(request.get("base_url") or "").strip().rstrip("/")
        return {"models": translation.models(base_url, str(request.get("api_key") or "").strip())}

    def _subtitle_language(self):
        value = self.store.setting("subtitles.language")
        return value if languages.is_supported(value) else ""

    def cmd_bilingual(self, request):
        """Whether subtitles show the original line above the translated one."""
        value = bool(request.get("value"))
        with self.lock:
            self.store.set_setting("subtitles.bilingual", "1" if value else "")
        return {"bilingual": value}

    def cmd_subtitle_language(self, request):
        """Sets the target language for translated subtitles; empty follows the system."""
        value = request.get("value")
        if not isinstance(value, str) or (value != "" and not languages.is_supported(value)):
            raise Failure(self._t("error.unsupported_language"))
        with self.lock:
            self.store.set_setting("subtitles.language", value)
        return {"subtitle_language": value}

    def cmd_ui_language(self, request):
        """Sets the interface language; empty follows the system."""
        value = request.get("value")
        if not isinstance(value, str) or (value != "" and not languages.is_ui_supported(value)):
            raise Failure(self._t("error.unsupported_language"))
        with self.lock:
            self.store.set_setting("ui.language", value)
        system_ui_language = languages.system_ui_language()
        return {
            "ui_language": value,
            "system_ui_language": system_ui_language,
            "resolved_ui_language": value or system_ui_language,
        }

    def cmd_translate(self, request):
        """Translations for sentences of a video's subtitles, by their ids."""
        with self.lock:
            ai = self._ai()
            saved = self._subtitle_language()
        if not ai["base_url"]:
            raise Failure(self._t("error.no_ai_model"))
        requested = request.get("language")
        if requested is not None:
            if not languages.is_supported(requested):
                raise Failure(self._t("error.unsupported_language"))
            target = requested
        else:
            target = languages.resolve(saved)
        lines = [{"id": item["id"], "text": item["text"]} for item in request.get("items") or ()]
        return {"translations": translation.translate(ai["base_url"], ai["api_key"], ai["model"], lines, target)}

    # MARK: Subscriptions

    @staticmethod
    def _call_subscriptions(method, sub_url, payload=None, query="", path_suffix="", require_folders=False):
        answer = net.call(
            method, _subscriptions_api(sub_url) + path_suffix + query, payload, expected_status=200, server_error=True
        )
        return answer, _parse_subscriptions(answer), _parse_folders(answer, required=require_folders)

    def _apply_subscriptions(self, sub_url, url_epoch, subscriptions, folders=None, post_sync=None):
        """Commits a server-returned subscription list if the URL did not change mid-flight."""
        stale = False
        with self.lock:
            if self.sub_url_epoch != url_epoch or self.store.setting("subscriptions_url") != sub_url:
                stale = True
            else:
                added_ids = self.store.sync_feeds(subscriptions, folders=folders)
                self.sub_seq += 1
                self.sub_applied_seq = self.sub_seq
                self.subscriptions_sync_error = ""
                extra = post_sync(added_ids) if post_sync else None
        if stale:
            raise Failure(self._t("error.subscriptions_url_changed"))
        return added_ids, extra

    def cmd_subscriptions_url(self, request):
        """Sets the online NewRSS subscription list URL; empty stops syncing and keeps local feeds."""
        url = str(request.get("url") or "").strip()
        if not url:
            with self.lock:
                self.sub_save_seq += 1
                self.sub_url_epoch += 1
                self.sub_seq += 1
                self.sub_applied_seq = self.sub_seq
                self.store.set_setting("subscriptions_url", "")
                self.subscriptions_sync_error = ""
            return {"url": ""}
        if "://" not in url:
            url = "http://" + url
        if not net.is_web(url) or " " in url or _has_control(url):
            raise Failure(self._t("error.invalid_url"))
        parts = urlsplit(url)
        if parts.query or parts.fragment or not parts.path.endswith(SUBSCRIPTIONS_SUFFIX):
            raise Failure(self._t("error.subscriptions_url_unsupported"))
        with self.lock:
            prev_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
            self.sub_save_seq += 1
            save_seq = self.sub_save_seq
            self.sub_seq += 1
            req_seq = self.sub_seq
        try:
            _, subscriptions, folders = self._call_subscriptions("GET", url)
        except net.FetchError as error:
            raise Failure(self._t("error.subscriptions_sync", error=self._error_text(error))) from None
        stale_url = False
        added_ids = []
        if url == prev_url:
            with self.sub_write_lock:
                with self.lock:
                    if self.sub_save_seq != save_seq or self.sub_url_epoch != start_epoch:
                        stale_url = True
                    elif req_seq > self.sub_applied_seq:
                        added_ids = self.store.sync_feeds(subscriptions, subscriptions_url=url, folders=folders)
                        self.sub_applied_seq = req_seq
                        self.subscriptions_sync_error = ""
        else:
            with self.lock:
                if self.sub_save_seq != save_seq:
                    stale_url = True
                else:
                    added_ids = self.store.sync_feeds(subscriptions, subscriptions_url=url, folders=folders)
                    self.sub_url_epoch += 1
                    self.sub_seq += 1
                    self.sub_applied_seq = self.sub_seq
                    self.subscriptions_sync_error = ""
        if stale_url:
            raise Failure(self._t("error.subscriptions_url_changed"))
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()
        return {"url": url}

    def sync_subscriptions(self, notify=False):
        """Syncs local feeds with the configured online subscription list."""
        with self.lock:
            sub_url = self.store.setting("subscriptions_url")
            url_epoch = self.sub_url_epoch
            if not sub_url:
                return False
            self.sub_seq += 1
            req_seq = self.sub_seq
        try:
            _, subscriptions, folders = self._call_subscriptions("GET", sub_url)
        except net.FetchError as error:
            message = self._t("error.subscriptions_sync", error=self._error_text(error))
            with self.lock:
                if (
                    self.sub_url_epoch != url_epoch
                    or self.store.setting("subscriptions_url") != sub_url
                    or req_seq <= self.sub_applied_seq
                ):
                    return False
                self.subscriptions_sync_error = message
            if notify:
                self.emit({"event": "notice", "text": message})
            self.emit({"event": "changed"})
            return False
        with self.sub_write_lock:
            with self.lock:
                if (
                    self.sub_url_epoch != url_epoch
                    or self.store.setting("subscriptions_url") != sub_url
                    or req_seq <= self.sub_applied_seq
                ):
                    return False
                self.store.sync_feeds(subscriptions, folders=folders)
                self.sub_applied_seq = req_seq
                self.subscriptions_sync_error = ""
        self.emit({"event": "changed"})
        return True

    def cmd_add(self, request):
        """Subscribes to one feed, or to every feed of an OPML list."""
        folder = str(request.get("folder") or "").strip()
        with self.lock:
            start_sub_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
        result = net.subscribe(str(request.get("input") or ""))
        if "feed" in result:
            fetched = result["feed"]
            feed = fetched["feed"]
            url = fetched["url"]
            title = feed["title"] or urlsplit(url).hostname or url
            with self.sub_write_lock:
                with self.lock:
                    sub_url = self.store.setting("subscriptions_url")
                    url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    raise Failure(self._t("error.subscriptions_url_changed"))
                if not sub_url:
                    with self.lock:
                        feed_id = self.store.insert_feed(url, title, feed["site_url"], folder)
                        if feed_id is not None:
                            self._store(fetched, feed_id)
                    if feed_id is None:
                        raise Failure(self._t("error.already_subscribed"))
                    threading.Thread(target=self._load_icons, daemon=True).start()
                    return {"feed": feed_id}
                answer, subscriptions, folders = self._call_subscriptions(
                    "POST", sub_url, {"subscriptions": [{"url": url, "title": title, "folder": folder}]}
                )
                added_count = answer.get("added")
                if type(added_count) is not int:
                    raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")

                def store_fetched(added_ids):
                    row = self.store.feed_by_url(url)
                    feed_id = row["id"] if row else None
                    if feed_id is not None and (feed_id in added_ids or added_count > 0):
                        self._store(fetched, feed_id)
                    return feed_id

                added_ids, feed_id = self._apply_subscriptions(
                    sub_url, url_epoch, subscriptions, folders=folders, post_sync=store_fetched
                )
            other_added = [item for item in added_ids if item != feed_id]
            if other_added:
                threading.Thread(
                    target=self.refresh, kwargs={"feed_ids": other_added, "wait": True}, daemon=True
                ).start()
            if feed_id is not None and (feed_id in added_ids or added_count > 0):
                threading.Thread(target=self._load_icons, daemon=True).start()
            if added_count == 0:
                self.emit({"event": "changed"})
                raise Failure(self._t("error.already_subscribed"))
            return {"feed": feed_id}
        items = []
        for feed in result["list"]:
            try:
                url = net.normalize(feed["url"])
            except net.FetchError:
                continue
            if _has_control(url):
                continue
            items.append({
                "url": url,
                "title": (feed.get("title") or "").strip() or urlsplit(url).hostname or url,
                "folder": (feed.get("folder") or "").strip() or folder,
            })
        with self.sub_write_lock:
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
            if url_epoch != start_epoch or sub_url != start_sub_url:
                raise Failure(self._t("error.subscriptions_url_changed"))
            if not sub_url:
                added = 0
                with self.lock:
                    for item in items:
                        if self.store.insert_feed(item["url"], item["title"], None, item["folder"]) is not None:
                            added += 1
                if not added:
                    raise Failure(self._t("error.already_subscribed"))
                # The new feeds have no entries until they are fetched.
                threading.Thread(target=self.refresh, kwargs={"older_than": 0, "wait": True}, daemon=True).start()
                return {"added": added}
            if not items:
                raise Failure(self._t("error.already_subscribed"))
            answer, subscriptions, folders = self._call_subscriptions("POST", sub_url, {"subscriptions": items})
            added_count = answer.get("added")
            if type(added_count) is not int:
                raise net.FetchError(i18n.t("en", "error.invalid_response"), key="error.invalid_response")
            added_ids, _ = self._apply_subscriptions(sub_url, url_epoch, subscriptions, folders=folders)
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()
        if added_count == 0:
            self.emit({"event": "changed"})
            raise Failure(self._t("error.already_subscribed"))
        return {"added": added_count}

    def cmd_rename(self, request):
        title = str(request.get("title") or "").strip()
        if not title:
            return
        with self.lock:
            start_sub_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
        with self.sub_write_lock:
            stale = False
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    stale = True
                elif not sub_url:
                    self.store.rename_feed(request.get("feed"), title)
                    return
                else:
                    feed = self.store.feed(request.get("feed"))
            if stale:
                raise Failure(self._t("error.subscriptions_url_changed"))
            if feed is None:
                return
            _, subscriptions, folders = self._call_subscriptions(
                "PUT", sub_url, {"subscriptions": [{"url": feed["url"], "title": title, "folder": feed["folder"]}]}
            )
            added_ids, _ = self._apply_subscriptions(sub_url, url_epoch, subscriptions, folders=folders)
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()

    def cmd_move(self, request):
        folder = str(request.get("folder") or "").strip()
        with self.lock:
            start_sub_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
        with self.sub_write_lock:
            stale = False
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    stale = True
                elif not sub_url:
                    self.store.move_feed(request.get("feed"), folder)
                    return
                else:
                    feed = self.store.feed(request.get("feed"))
            if stale:
                raise Failure(self._t("error.subscriptions_url_changed"))
            if feed is None:
                return
            _, subscriptions, folders = self._call_subscriptions(
                "PUT", sub_url, {"subscriptions": [{"url": feed["url"], "title": feed["title"], "folder": folder}]}
            )
            added_ids, _ = self._apply_subscriptions(sub_url, url_epoch, subscriptions, folders=folders)
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()

    def cmd_rename_folder(self, request):
        name = str(request.get("name") or "").strip()
        if not name:
            return
        with self.lock:
            start_sub_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
        with self.sub_write_lock:
            stale = False
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    stale = True
                elif not sub_url:
                    self.store.rename_folder(request.get("folder"), name)
                    return
                else:
                    targets = self.store.feeds_in_folder(request.get("folder"))
            if stale:
                raise Failure(self._t("error.subscriptions_url_changed"))
            if not targets:
                return
            payload = [{"url": feed["url"], "title": feed["title"], "folder": name} for feed in targets]
            _, subscriptions, folders = self._call_subscriptions("PUT", sub_url, {"subscriptions": payload})
            added_ids, _ = self._apply_subscriptions(sub_url, url_epoch, subscriptions, folders=folders)
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()

    def cmd_move_folder(self, request, _context=None):
        """Moves a folder one step up (delta=-1) or down (delta=1)."""
        folder = request.get("folder")
        delta = request.get("delta")
        if not isinstance(folder, str) or not folder or type(delta) is not int or delta not in (-1, 1):
            return {"moved": False}
        if _context is not None:
            start_sub_url, start_epoch = _context
        else:
            with self.lock:
                start_sub_url = self.store.setting("subscriptions_url")
                start_epoch = self.sub_url_epoch
        with self.sub_write_lock:
            stale = False
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    stale = True
                else:
                    current = self.store.folders()
                    try:
                        index = current.index(folder)
                    except ValueError:
                        return {"moved": False, "folders": current}
                    target_index = index + delta
                    if target_index < 0 or target_index >= len(current):
                        return {"moved": False, "folders": current}
                    target = list(current)
                    target[index], target[target_index] = target[target_index], target[index]
                    if not sub_url:
                        saved = self.store.set_folder_order(target)
                        return {"moved": True, "folders": saved}
            if stale:
                raise Failure(self._t("error.subscriptions_url_changed"))
            _, subscriptions, folders = self._call_subscriptions(
                "PUT", sub_url, {"folders": target}, path_suffix="/folders", require_folders=True
            )
            added_ids, saved_folders = self._apply_subscriptions(
                sub_url, url_epoch, subscriptions, folders=folders, post_sync=lambda _: self.store.folders()
            )
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()
        return {"moved": True, "folders": saved_folders}

    def cmd_delete(self, request):
        with self.lock:
            start_sub_url = self.store.setting("subscriptions_url")
            start_epoch = self.sub_url_epoch
        with self.sub_write_lock:
            stale = False
            with self.lock:
                sub_url = self.store.setting("subscriptions_url")
                url_epoch = self.sub_url_epoch
                if url_epoch != start_epoch or sub_url != start_sub_url:
                    stale = True
                elif not sub_url:
                    self.store.delete_feed(request.get("feed"))
                    return
                else:
                    feed = self.store.feed(request.get("feed"))
            if stale:
                raise Failure(self._t("error.subscriptions_url_changed"))
            if feed is None:
                return
            _, subscriptions, folders = self._call_subscriptions(
                "DELETE", sub_url, query="?url=" + quote(feed["url"], safe="")
            )
            added_ids, _ = self._apply_subscriptions(sub_url, url_epoch, subscriptions, folders=folders)
        if added_ids:
            threading.Thread(target=self.refresh, kwargs={"feed_ids": added_ids, "wait": True}, daemon=True).start()

    def cmd_export(self, _):
        """Writes the subscriptions as OPML into the downloads folder."""
        with self.lock:
            feeds = self.store.feeds()
            folders = self.store.folders(feeds)
        folder = os.path.expanduser("~/Downloads")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "NewRSS.opml")
        with open(path, "w", encoding="utf-8") as file:
            file.write(export_opml(feeds, folders))
        return {"path": path}

    # MARK: Refresh

    def cmd_refresh(self, request):
        """Starts fetching one feed, all of them, or those not fetched for `older_than` seconds."""
        threading.Thread(target=self.sync, daemon=True).start()
        threading.Thread(
            target=self.refresh, kwargs={"feed_id": request.get("feed"), "older_than": request.get("older_than")},
            daemon=True,
        ).start()

    def refresh(self, feed_id=None, older_than=None, wait=False, feed_ids=None):
        if not self.refreshing.acquire(blocking=wait):
            return
        started = False
        try:
            if feed_id is None and feed_ids is None:
                with self.lock:
                    has_sub_url = bool(self.store.setting("subscriptions_url"))
                if has_sub_url:
                    self.emit({"event": "refreshing", "value": True})
                    started = True
                    self.sync_subscriptions(notify=True)
            with self.lock:
                states = self.store.fetch_states(feed_id, older_than, feed_ids)
            if not states:
                return
            if not started:
                self.emit({"event": "refreshing", "value": True})
                started = True
            told = time.monotonic()
            with ThreadPoolExecutor(6) as pool:
                for done in as_completed([pool.submit(self._fetch, state) for state in states]):
                    state, result = done.result()
                    error_text = (self._error_text(result) or type(result).__name__) if isinstance(result, Exception) else None
                    with self.lock:
                        current = self.store.feed(state["id"])
                        if current is None or current["url"] != state["url"]:
                            continue
                        if error_text is not None:
                            self.store.record_error(state["id"], error_text)
                        elif result is None:
                            self.store.record_not_modified(state["id"])
                        else:
                            self._store(result, state["id"])
                    # Show what arrived without waiting for the slowest feed.
                    if time.monotonic() - told > 1.5:
                        told = time.monotonic()
                        self.emit({"event": "changed"})
            self.emit({"event": "changed"})
        finally:
            if started:
                self.emit({"event": "refreshing", "value": False})
            self.refreshing.release()
        self._load_icons()

    @staticmethod
    def _fetch(state):
        try:
            return state, net.refresh(state["url"], state["etag"], state["last_modified"])
        except Exception as error:
            return state, error

    def _store(self, fetched, feed_id):
        self.store.upsert(fetched["feed"]["items"], feed_id)
        self.store.record_fetch(feed_id, fetched["etag"], fetched["modified"], fetched["feed"]["site_url"])

    def _load_icons(self):
        """Looks up logos for feeds that have none yet. A feed whose site cannot
        be reached stays without one and is tried again after the next refresh."""
        if not self.loading_icons.acquire(blocking=False):
            return
        try:
            with self.lock:
                missing = self.store.feeds_without_icon()
            if not missing:
                return
            with ThreadPoolExecutor(6) as pool:
                icons = pool.map(self._icon, missing)
                for feed, icon in zip(missing, icons):
                    if icon is not None:
                        with self.lock:
                            current = self.store.feed(feed["id"])
                            if current is not None and current["url"] == feed["url"]:
                                self.store.set_icon(feed["id"], icon)
            self.emit({"event": "changed"})
        finally:
            self.loading_icons.release()

    @staticmethod
    def _icon(feed):
        try:
            return net.icon(feed["url"], feed["site_url"])
        except Exception:
            return None


def _read_later_fallback(server, number, label="在 NewRSS 上阅读全文"):
    return '<p><a href="%s/articles/%d">%s</a></p>' % (escape(server), number, escape(label))


def _address(url):
    """An address as the server keeps it: without its fragment."""
    return (url or "").partition("#")[0]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opener", default="omarchy-launch-webapp", help="command that opens a web address")
    options = parser.parse_args()
    home = os.path.expanduser("~")
    data_dir = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local/share"), "newrss-reader")
    cache_dir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(home, ".cache"), "newrss-reader")
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    writing = threading.Lock()

    def emit(message):
        with writing:
            sys.stdout.write(json.dumps(message, ensure_ascii=False) + "\n")
            sys.stdout.flush()

    reader = Reader(data_dir, cache_dir, options.opener, emit)
    for line in sys.stdin:
        try:
            request = json.loads(line)
        except ValueError:
            continue
        if not isinstance(request, dict):
            continue
        reader.dispatch(request)
    # The window closed. Fetches still under way are not worth waiting for.
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
