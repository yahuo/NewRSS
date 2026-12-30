"""RSS, Atom, OPML and YouTube parsing. Follows the Apple app's ReaderCore."""

import calendar
import html
import re
from email.utils import mktime_tz, parsedate_tz
from urllib.parse import parse_qs, quote, urlsplit
from xml.parsers import expat


class NotAFeed(Exception):
    pass


# MARK: HTML text


def escape(text):
    return html.escape(text, quote=True)


def plain_text(markup, limit=None):
    """Tags stripped, entities decoded, whitespace collapsed."""
    text = markup
    if "<" in text:
        text = re.sub(r"(?is)<(script|style)[^>]*>.*?</\1>", " ", text)
        text = re.sub(r"<[^>]+>", " ", text)
    text = " ".join(html.unescape(text).split())
    return text[:limit] if limit else text


def attribute(name, tag):
    """Value of `name` in a single start tag."""
    match = re.search(r"\b%s\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s>]+))" % re.escape(name), tag, re.I)
    if not match:
        return None
    return html.unescape(next(group for group in match.groups() if group is not None))


def first_image(markup):
    match = re.search(r"<img\b[^>]*>", markup, re.I)
    return attribute("src", match.group(0)) if match else None


def html_from_plain(text):
    """Plain text (a YouTube description) as HTML, with bare links made clickable."""
    linked = re.sub(r"https?://[^\s<]+", lambda match: '<a href="%s">%s</a>' % (match.group(0), match.group(0)), escape(text))
    return linked.replace("\n", "<br>")


# MARK: Dates

_ISO_DATE = re.compile(
    r"(\d{4})-(\d\d)-(\d\d)(?:[T ](\d\d):(\d\d)(?::(\d\d)(?:\.\d+)?)?\s*(Z|[+-]\d\d:?\d\d)?)?$", re.I
)


def parse_date(text):
    """Seconds since the epoch, or None. A time without a zone is UTC."""
    text = text.strip()
    match = _ISO_DATE.match(text)
    try:
        if match:
            year, month, day, hour, minute, second, zone = match.groups()
            stamp = calendar.timegm(
                (int(year), int(month), int(day), int(hour or 0), int(minute or 0), int(second or 0))
            )
            if zone and zone.upper() != "Z":
                digits = zone[1:].replace(":", "")
                offset = int(digits[:2]) * 3600 + int(digits[2:]) * 60
                stamp -= -offset if zone[0] == "-" else offset
            return float(stamp)
        parsed = parsedate_tz(text)
        if parsed is None:
            return None
        return float(mktime_tz(parsed[:9] + (parsed[9] or 0,)))
    except (ValueError, OverflowError):
        return None


# MARK: YouTube

YOUTUBE_FEED = "https://www.youtube.com/feeds/videos.xml"

# Where a channel page names its own id. `"channelId"` is not one of them: it
# also appears for every other channel the page links to.
_CHANNEL_ID = (
    r"feeds/videos\.xml\?channel_id=(UC[\w-]{22})",
    r'<link rel="canonical" href="https://www\.youtube\.com/channel/(UC[\w-]{22})"',
    r'"externalId":"(UC[\w-]{22})"',
)


def _split(url):
    try:
        return urlsplit(url or "")
    except ValueError:
        return urlsplit("")


def is_youtube(host):
    host = (host or "").lower()
    return host == "youtube.com" or host.endswith(".youtube.com")


def youtube_feed_url(url):
    """Feed of a channel or playlist address that carries its id."""
    parts = _split(url)
    if not is_youtube(parts.hostname):
        return None
    match = re.match(r"/channel/(UC[\w-]{22})(?:/|$)", parts.path)
    if match:
        return "%s?channel_id=%s" % (YOUTUBE_FEED, match.group(1))
    playlist = parse_qs(parts.query).get("list")
    if parts.path.rstrip("/") == "/playlist" and playlist:
        return "%s?playlist_id=%s" % (YOUTUBE_FEED, quote(playlist[0], safe=""))
    return None


def youtube_channel_feed(page):
    """Feed of the channel a channel page (`/@handle`, `/c/name`) belongs to."""
    for pattern in _CHANNEL_ID:
        match = re.search(pattern, page)
        if match:
            return "%s?channel_id=%s" % (YOUTUBE_FEED, match.group(1))
    return None


def youtube_page(feed_url):
    """The channel or playlist page of a YouTube feed, which carries its picture."""
    parts = _split(feed_url)
    if not is_youtube(parts.hostname) or parts.path != "/feeds/videos.xml":
        return None
    query = parse_qs(parts.query)
    if query.get("channel_id"):
        return "https://www.youtube.com/channel/" + quote(query["channel_id"][0], safe="")
    if query.get("playlist_id"):
        return "https://www.youtube.com/playlist?list=" + quote(query["playlist_id"][0], safe="")
    return None


def valid_video_id(text):
    return bool(re.fullmatch(r"[A-Za-z0-9_-]{11}", text or ""))


def video_id(url):
    parts = _split(url)
    if not is_youtube(parts.hostname):
        return None
    if parts.path == "/watch":
        found = parse_qs(parts.query).get("v", [""])[0]
    else:
        match = re.match(r"/(?:shorts|live)/([^/]+)", parts.path)
        found = match.group(1) if match else ""
    return found if valid_video_id(found) else None


# MARK: Feeds

_VOID = {"br", "img", "hr", "wbr", "source", "col", "area", "embed", "track"}
_ITEM = ("item", "entry")


def _utf8(data):
    """expat reads few encodings; a feed declaring another one (GBK) is transcoded first."""
    data = data.lstrip()
    match = re.match(rb"<\?xml[^>]*?encoding=[\"']([\w.-]+)[\"'][^>]*\?>", data)
    if not match:
        return data
    name = match.group(1).decode("ascii").lower()
    if name in ("utf-8", "utf8", "utf-16", "iso-8859-1", "us-ascii"):
        return data
    try:
        return data[match.end():].decode(name, "replace").encode("utf-8")
    except LookupError:
        return data


def _parser(start, end, chars):
    parser = expat.ParserCreate()
    parser.buffer_text = True
    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.CharacterDataHandler = chars
    # Feeds use HTML entities (&nbsp;) they never declare: read them instead of failing.
    parser.UseForeignDTD(True)
    parser.ExternalEntityRefHandler = lambda *_: 1
    parser.SkippedEntityHandler = lambda name, _: chars(html.unescape("&%s;" % name))
    return parser


class _Feed:
    def __init__(self):
        self.stack = []
        self.text = []
        self.title = ""
        self.site_url = None
        self.items = []
        self.item = None
        # Markup collected inside an Atom `type="xhtml"` element, and how deep in it we are.
        self.xhtml = None
        self.depth = 0

    def start(self, name, attrs):
        if name.startswith("atom:"):
            name = name[5:]
        if self.xhtml is not None:
            self.depth += 1
            kept = "".join(' %s="%s"' % (key, escape(value)) for key, value in attrs.items() if not key.startswith("xmlns"))
            self.xhtml.append("<%s%s>" % (name.rpartition(":")[2], kept))
            return
        if not self.stack and name not in ("rss", "feed", "rdf:RDF"):
            raise NotAFeed()
        parent = self.stack[-1] if self.stack else ""
        self.stack.append(name)
        self.text = []
        item = self.item
        if item is None:
            if name in _ITEM:
                self.item = {}
            elif name == "link" and attrs.get("href") and attrs.get("rel", "alternate") == "alternate":
                if self.stack == ["feed", "link"] and self.site_url is None:
                    self.site_url = attrs["href"]
            return
        kind = attrs.get("type", "")
        if name == "link" and attrs.get("href"):
            rel = attrs.get("rel", "alternate")
            if rel == "alternate" and parent in _ITEM:
                item.setdefault("url", attrs["href"])
            elif rel == "enclosure" and kind.startswith("image/"):
                item.setdefault("image", attrs["href"])
        elif name in ("content", "summary") and kind == "xhtml":
            self.xhtml = []
            self.depth = 0
        elif attrs.get("url") and (
            name == "media:thumbnail"
            or (name == "enclosure" and kind.startswith("image/"))
            or (name == "media:content" and (attrs.get("medium") == "image" or kind.startswith("image/")))
        ):
            item.setdefault("image", attrs["url"])

    def chars(self, data):
        if self.xhtml is not None:
            self.xhtml.append(html.escape(data, quote=False))
        else:
            self.text.append(data)

    def end(self, name):
        if name.startswith("atom:"):
            name = name[5:]
        if self.xhtml is not None and self.depth:
            self.depth -= 1
            name = name.rpartition(":")[2]
            if name not in _VOID:
                self.xhtml.append("</%s>" % name)
            return
        text = "".join(self.xhtml if self.xhtml is not None else self.text).strip()
        self.xhtml = None
        self.text = []
        self.stack.pop()
        parent = self.stack[-1] if self.stack else ""
        item = self.item
        if item is None:
            if text and (parent == "channel" or self.stack == ["feed"]):
                if name == "title":
                    self.title = plain_text(text)
                elif name == "link" and self.site_url is None:
                    self.site_url = text
        elif name in _ITEM:
            self.item = None
            self.finish(item)
        elif not text:
            pass
        elif name == "title" and parent in _ITEM:
            item["title"] = plain_text(text)
        elif name == "link" and parent == "item":
            item.setdefault("url", text)
        elif name == "source" and parent == "item" and re.match(r"https?://", text):
            item["origin"] = text
        elif name == "guid" or (name == "id" and parent == "entry"):
            item["guid"] = text
        elif name == "description":
            item["excerpt"] = text
        elif name == "summary":
            item.setdefault("excerpt", text)
        elif name in ("content", "content:encoded"):
            item["content"] = text
        elif name == "media:description":
            item["media"] = text
        elif name == "yt:videoId":
            item["video"] = text
        elif name == "dc:creator":
            item["author"] = text
        elif (name == "name" and parent == "author") or (name == "author" and parent == "item"):
            item.setdefault("author", text)
        elif name in ("pubDate", "dc:date", "published"):
            item["published"] = parse_date(text)
        elif name == "updated":
            item["updated"] = parse_date(text)

    def finish(self, item):
        # NewRSS republishes an article under an address of its own and names the
        # original in <source>: that is the one to open, share and save.
        url = item.get("origin") or item.get("url")
        guid = item.get("guid", "")
        content, excerpt, media = item.get("content", ""), item.get("excerpt", ""), item.get("media", "")
        body = content or excerpt or html_from_plain(media)
        summary = plain_text(excerpt or content or media, 300)
        published = item.get("published") or item.get("updated")
        if not url and guid.startswith("http"):
            url = guid
        guid = guid or url or "%s|%s" % (item.get("title") or "", published or 0.0)
        title = item.get("title") or summary[:80]
        if not title and not url:
            return
        video = item.get("video") if valid_video_id(item.get("video")) else video_id(url)
        self.items.append(
            {
                "guid": guid,
                "url": url,
                "title": title,
                "author": item.get("author"),
                "summary": summary,
                "content_html": body,
                "image_url": item.get("image") or first_image(body),
                "video_id": video,
                "published_at": published,
            }
        )


def parse_feed(data):
    """Title, site address and items of an RSS, Atom or RDF document."""
    feed = _Feed()
    try:
        _parser(feed.start, feed.end, feed.chars).Parse(_utf8(data), True)
    except expat.ExpatError:
        # A feed that breaks off half way still gives what came before.
        if not feed.items:
            raise NotAFeed() from None
    if not feed.stack and not feed.items and not feed.title:
        raise NotAFeed()
    return {"title": feed.title, "site_url": feed.site_url, "items": feed.items}


# MARK: OPML


def parse_opml(data):
    """Feeds of a subscription list. A feed belongs to the nearest folder around it."""
    feeds = []
    folders = []
    seen = []  # the root element

    def start(name, attrs):
        if not seen:
            seen.append(name)
        if seen[0] != "opml" or name != "outline":
            return
        url = (attrs.get("xmlUrl") or "").strip()
        title = (attrs.get("title") or attrs.get("text") or "").strip()
        if url:
            folder = next((folder for folder in reversed(folders) if folder), "")
            feeds.append({"url": url, "title": title or url, "folder": folder})
        folders.append("" if url else title)

    def end(name):
        if seen[0] == "opml" and name == "outline":
            folders.pop()

    try:
        _parser(start, end, lambda _: None).Parse(_utf8(data), True)
    except expat.ExpatError:
        pass
    return feeds


def export_opml(feeds, folders=None):
    def outline(feed, indent):
        title = escape(feed["title"])
        site = ' htmlUrl="%s"' % escape(feed["site_url"]) if feed.get("site_url") else ""
        return '%s<outline type="rss" text="%s" title="%s" xmlUrl="%s"%s/>' % (indent, title, title, escape(feed["url"]), site)

    lines = ['<?xml version="1.0" encoding="UTF-8"?>', '<opml version="2.0">', "  <head><title>NewRSS</title></head>", "  <body>"]
    lines += [outline(feed, "    ") for feed in feeds if not feed["folder"]]
    existing = {feed["folder"] for feed in feeds if feed["folder"]}
    if folders is None:
        ordered = sorted(existing)
    else:
        ordered = []
        seen = set()
        for folder in folders:
            if folder in existing and folder not in seen:
                seen.add(folder)
                ordered.append(folder)
        for folder in sorted(existing - seen):
            ordered.append(folder)
    for folder in ordered:
        lines.append('    <outline text="%s" title="%s">' % (escape(folder), escape(folder)))
        lines += [outline(feed, "      ") for feed in feeds if feed["folder"] == folder]
        lines.append("    </outline>")
    return "\n".join(lines + ["  </body>", "</opml>", ""])
