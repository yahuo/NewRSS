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
import subprocess
import sys
import threading
import time
import zlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from urllib.parse import quote, urlsplit

import article
import languages
import net
import translation
from feedparse import escape, export_opml, parse_date, valid_video_id
from store import Store


class Failure(Exception):
    """Something to tell the user."""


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
        self.saving = set()  # addresses the server is fetching for its Read Later
        self.opener = opener
        self.emit = emit

    def handle(self, request):
        reply = {"id": request.get("id"), "ok": True}
        try:
            command = getattr(self, "cmd_" + str(request.get("cmd")), None)
            if command is None:
                raise Failure("未知命令")
            reply.update(command(request) or {})
        except (Failure, net.FetchError) as error:
            reply = {"id": request.get("id"), "ok": False, "error": str(error)}
        except Exception as error:  # a broken request must not take the window's backend down
            reply = {"id": request.get("id"), "ok": False, "error": "%s: %s" % (type(error).__name__, error)}
        self.emit(reply)

    # MARK: Browsing

    def cmd_state(self, _):
        with self.lock:
            feeds = self.store.feeds()
            icons = self.store.icons()
            starred = len(self.store.saved())
            server = self.store.setting("server")
            ai = self._ai()
            bilingual = self.store.setting("subtitles.bilingual") == "1"
            subtitle_language = self._subtitle_language()
        for feed in feeds:
            feed["icon"] = self._icon_file(icons.get(feed["id"]))
        return {
            "feeds": feeds, "starred": starred, "server": server, "sync_error": self.sync_error, "ai": ai,
            "bilingual": bilingual, "subtitle_language": subtitle_language,
            "system_language": languages.system_language(), "subtitle_languages": languages.choices(),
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
        if entry is None:
            raise Failure("文章不存在")
        content_html = entry.pop("content_html")
        blocks = article.blocks(content_html, entry["url"])
        text = "" if entry["id"] < 0 and content_html == _read_later_fallback(server, -entry["id"]) else article.plain_text(content_html)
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
            raise Failure("没有可以打开的地址")
        try:
            subprocess.Popen(
                [self.opener, url], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as error:
            raise Failure("无法打开：%s" % error) from None

    def cmd_picture(self, request):
        """A picture the window failed to show, as a file it can draw: one it
        has no reader for is converted, one its server refused to the window is
        fetched here."""
        url = request.get("url")
        if not net.is_web(url):
            raise Failure("地址无效")
        path = os.path.join(self.picture_dir, hashlib.sha256(url.encode("utf-8")).hexdigest()[:40])
        if os.path.exists(path):
            os.utime(path)
            return {"path": path}
        data = net.drawable(net.get(url, accept="image/*")[2])
        if not data:
            raise Failure("无法显示这张图片")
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
            raise Failure("文章不存在")
        if not server:
            raise Failure("先在设置里填写 NewRSS 服务器地址")
        url = _address(entry["url"])
        if not request.get("starred"):
            if url not in saved:
                raise Failure("还在收藏中，稍后再试" if url in self.saving else "这篇文章不在 Read Later 里")
            try:
                net.call("DELETE", "%s/api/read-later/items/%d" % (server, saved[url]))
            except net.FetchError as error:
                if error.status != 404:  # 404: another device deleted it already
                    raise
            with self.lock:
                self.store.forget_saved(saved[url])
            return
        if entry["video"]:
            raise Failure("Read Later 存不了视频")
        if not net.is_web(url):
            raise Failure("这篇文章没有可以收藏的地址")
        if url in saved or url in self.saving:
            return
        job = net.call("POST", server + "/api/read-later/jobs", {"url": url}).get("jobId")
        if not isinstance(job, str):
            raise net.FetchError("服务器的回复无效")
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
                    error = str(answer.get("error") or "服务器没有说明原因")
                if answer.get("status") in ("done", "failed"):
                    break
        except net.FetchError as failure:
            error = str(failure)
        self.sync()
        self.saving.discard(url)
        if error:
            self.emit({"event": "notice", "text": "收藏失败：%s" % error})
        self.emit({"event": "changed"})

    def cmd_server(self, request):
        """Sets the address of the NewRSS server; empty for none."""
        url = str(request.get("url") or "").strip().rstrip("/")
        if url and "://" not in url:
            url = "http://" + url
        if url and (not net.is_web(url) or " " in url):
            raise Failure("地址无效")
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
            self.sync_error = "读不到 Read Later：%s" % error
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
                raise net.FetchError("服务器的回复无效")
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
                raise Failure("地址无效")
            if not ai["model"]:
                raise Failure("还没有填写模型名")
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
            raise Failure("不支持的语言")
        with self.lock:
            self.store.set_setting("subtitles.language", value)
        return {"subtitle_language": value}

    def cmd_translate(self, request):
        """Translations for sentences of a video's subtitles, by their ids."""
        with self.lock:
            ai = self._ai()
            saved = self._subtitle_language()
        if not ai["base_url"]:
            raise Failure("还没有设置 AI 模型")
        requested = request.get("language")
        if requested is not None:
            if not languages.is_supported(requested):
                raise Failure("不支持的语言")
            target = requested
        else:
            target = languages.resolve(saved)
        lines = [{"id": item["id"], "text": item["text"]} for item in request.get("items") or ()]
        return {"translations": translation.translate(ai["base_url"], ai["api_key"], ai["model"], lines, target)}

    # MARK: Subscriptions

    def cmd_add(self, request):
        """Subscribes to one feed, or to every feed of an OPML list."""
        folder = str(request.get("folder") or "").strip()
        result = net.subscribe(str(request.get("input") or ""))
        if "feed" in result:
            fetched = result["feed"]
            feed = fetched["feed"]
            with self.lock:
                feed_id = self.store.insert_feed(
                    fetched["url"], feed["title"] or urlsplit(fetched["url"]).hostname, feed["site_url"], folder
                )
                if feed_id is None:
                    raise Failure("已经订阅过了")
                self._store(fetched, feed_id)
            threading.Thread(target=self._load_icons, daemon=True).start()
            return {"feed": feed_id}
        added = 0
        with self.lock:
            for feed in result["list"]:
                try:
                    url = net.normalize(feed["url"])
                except net.FetchError:
                    continue
                if self.store.insert_feed(url, feed["title"], None, feed["folder"] or folder) is not None:
                    added += 1
        if not added:
            raise Failure("已经订阅过了")
        # The new feeds have no entries until they are fetched.
        threading.Thread(target=self.refresh, kwargs={"older_than": 0, "wait": True}, daemon=True).start()
        return {"added": added}

    def cmd_rename(self, request):
        title = str(request.get("title") or "").strip()
        if title:
            with self.lock:
                self.store.rename_feed(request.get("feed"), title)

    def cmd_move(self, request):
        with self.lock:
            self.store.move_feed(request.get("feed"), str(request.get("folder") or "").strip())

    def cmd_rename_folder(self, request):
        name = str(request.get("name") or "").strip()
        if name:
            with self.lock:
                self.store.rename_folder(request.get("folder"), name)

    def cmd_delete(self, request):
        with self.lock:
            self.store.delete_feed(request.get("feed"))

    def cmd_export(self, _):
        """Writes the subscriptions as OPML into the downloads folder."""
        with self.lock:
            feeds = self.store.feeds()
        folder = os.path.expanduser("~/Downloads")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "NewRSS.opml")
        with open(path, "w", encoding="utf-8") as file:
            file.write(export_opml(feeds))
        return {"path": path}

    # MARK: Refresh

    def cmd_refresh(self, request):
        """Starts fetching one feed, all of them, or those not fetched for `older_than` seconds."""
        threading.Thread(target=self.sync, daemon=True).start()
        threading.Thread(
            target=self.refresh, kwargs={"feed_id": request.get("feed"), "older_than": request.get("older_than")},
            daemon=True,
        ).start()

    def refresh(self, feed_id=None, older_than=None, wait=False):
        if not self.refreshing.acquire(blocking=wait):
            return
        try:
            with self.lock:
                states = self.store.fetch_states(feed_id, older_than)
            if not states:
                return
            self.emit({"event": "refreshing", "value": True})
            told = time.monotonic()
            with ThreadPoolExecutor(6) as pool:
                for done in as_completed([pool.submit(self._fetch, state) for state in states]):
                    state, result = done.result()
                    with self.lock:
                        if isinstance(result, Exception):
                            self.store.record_error(state["id"], str(result) or type(result).__name__)
                        elif result is None:
                            self.store.record_not_modified(state["id"])
                        else:
                            self._store(result, state["id"])
                    # Show what arrived without waiting for the slowest feed.
                    if time.monotonic() - told > 1.5:
                        told = time.monotonic()
                        self.emit({"event": "changed"})
            self.emit({"event": "changed"})
            self.emit({"event": "refreshing", "value": False})
        finally:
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


def _read_later_fallback(server, number):
    return '<p><a href="%s/articles/%d">在 NewRSS 上阅读全文</a></p>' % (escape(server), number)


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
        # Subscribing, saving, converting a picture, listing models and translating wait for the network;
        # everything else answers at once.
        if request.get("cmd") in ("add", "star", "picture", "models", "translate"):
            threading.Thread(target=reader.handle, args=(request,), daemon=True).start()
        else:
            reader.handle(request)
    # The window closed. Fetches still under way are not worth waiting for.
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    main()
