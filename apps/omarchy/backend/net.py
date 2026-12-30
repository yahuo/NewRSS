"""Fetching feeds, finding the feed behind an address and finding site logos."""

import http.client
import json
import os
import re
import subprocess
import urllib.error
import urllib.request
from urllib.parse import urljoin, urlsplit

import i18n
from feedparse import (
    NotAFeed,
    attribute,
    is_youtube,
    parse_feed,
    parse_opml,
    youtube_channel_feed,
    youtube_feed_url,
    youtube_page,
)

USER_AGENT = "NewRSS/1.0"
ACCEPT = "application/atom+xml, application/rss+xml, application/xml;q=0.9, text/html;q=0.8, */*;q=0.5"
TIMEOUT = 30
LIMIT = 32 * 1024 * 1024
ICON_LIMIT = 1024 * 1024


class FetchError(Exception):
    """`status` is set when the server answered, as opposed to not being reached."""

    def __init__(self, message, status=None, key=None):
        super().__init__(message)
        self.status = status
        self.key = key


def _error(key):
    return FetchError(i18n.t("en", key), key=key)


# Only web addresses: the stock opener would also follow a redirect to ftp:
# and open file: addresses.
_opener = urllib.request.OpenerDirector()
for _handler in (
    urllib.request.ProxyHandler,
    urllib.request.UnknownHandler,
    urllib.request.HTTPHandler,
    urllib.request.HTTPSHandler,
    urllib.request.HTTPRedirectHandler,
    urllib.request.HTTPDefaultErrorHandler,
    urllib.request.HTTPErrorProcessor,
):
    _opener.add_handler(_handler())


def is_web(url):
    try:
        parts = urlsplit(url or "")
    except ValueError:
        return False
    return parts.scheme in ("http", "https") and bool(parts.hostname)


def normalize(text):
    """The address a user typed, as a web address."""
    text = text.strip()
    lowered = text.lower()
    if text.startswith("@"):
        text = "https://www.youtube.com/" + text
    elif lowered.startswith("feed://"):
        text = "http://" + text[7:]
    elif lowered.startswith("feed:"):
        text = text[5:]
    if "://" not in text:
        text = "https://" + text
    if not is_web(text) or " " in text:
        raise _error("error.invalid_url")
    return text


def get(url, etag=None, modified=None, accept=ACCEPT, limit=LIMIT):
    """(final address, headers, body), or None when the server says nothing changed."""
    if not is_web(url):
        raise _error("error.invalid_url")
    headers = {"User-Agent": USER_AGENT, "Accept": accept}
    if etag:
        headers["If-None-Match"] = etag
    if modified:
        headers["If-Modified-Since"] = modified
    try:
        with _opener.open(urllib.request.Request(url, headers=headers), timeout=TIMEOUT) as response:
            return response.geturl(), response.headers, response.read(limit)
    except urllib.error.HTTPError as error:
        if error.code == 304:
            return None
        raise FetchError("HTTP %d" % error.code, error.code) from None
    except (OSError, ValueError, http.client.HTTPException) as error:
        reason = str(getattr(error, "reason", None) or error)
        raise (FetchError(reason) if reason else _error("error.network")) from None


def call(method, url, payload=None, token=None, timeout=TIMEOUT, expected_status=None, server_error=False):
    """A JSON request, to the NewRSS server or to the service that translates:
    its answer. `token` is sent as the bearer of the request, and not again
    to an address the server redirects to."""
    if not is_web(url):
        raise _error("error.invalid_url")
    headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    try:
        request = urllib.request.Request(url, data=data, headers=headers, method=method)
        if token:
            request.add_unredirected_header("Authorization", "Bearer " + token)
        with _opener.open(request, timeout=timeout) as response:
            if expected_status is not None and response.status != expected_status:
                raise FetchError("HTTP %d" % response.status, response.status)
            body = response.read(LIMIT)
    except urllib.error.HTTPError as error:
        message = "HTTP %d" % error.code
        try:
            if server_error:
                try:
                    detail = json.loads(error.read(LIMIT))
                except (OSError, ValueError, http.client.HTTPException):
                    detail = None
                if isinstance(detail, dict) and isinstance(detail.get("error"), str) and detail["error"].strip():
                    message = detail["error"].strip()
        finally:
            error.close()
        raise FetchError(message, error.code) from None
    except (OSError, http.client.HTTPException) as error:
        reason = str(getattr(error, "reason", None) or error)
        raise (FetchError(reason) if reason else _error("error.network")) from None
    except ValueError:
        # Not in the error's own words: they quote a header that cannot be sent, the token in it.
        raise _error("error.invalid_api_key" if token else "error.invalid_url") from None
    try:
        answer = json.loads(body)
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        raise _error("error.invalid_response")
    return answer


def _fetched(url, response):
    _, headers, body = response
    return {"url": url, "feed": parse_feed(body), "etag": headers.get("ETag"), "modified": headers.get("Last-Modified")}


def refresh(url, etag, modified):
    """The feed as it is now, or None when it did not change."""
    response = get(url, etag, modified)
    if response is None:
        return None
    try:
        return _fetched(url, response)
    except NotAFeed:
        raise _error("error.invalid_feed") from None


def discover(page_url, page):
    """The feed a web page points to."""
    if is_youtube(urlsplit(page_url).hostname):
        return youtube_channel_feed(page)
    for tag in re.findall(r"<link\b[^>]*>", page, re.I):
        rel = (attribute("rel", tag) or "").lower().split()
        kind = (attribute("type", tag) or "").lower()
        href = attribute("href", tag)
        if href and "alternate" in rel and ("rss" in kind or "atom" in kind):
            found = urljoin(page_url, href.strip())
            if is_web(found):
                return found
    return None


def subscribe(text):
    """What an address leads to: {"feed": …} for one feed, {"list": […]} for an OPML list.

    Takes a feed address, a site, a YouTube channel (`@handle` too) or playlist,
    the address of an OPML list, or the path of an OPML file.
    """
    path = os.path.expanduser(text.strip())
    if path.startswith("/") and os.path.isfile(path):
        with open(path, "rb") as file:
            feeds = parse_opml(file.read(LIMIT))
        if not feeds:
            raise _error("error.invalid_opml")
        return {"list": feeds}
    url = normalize(text)
    url = youtube_feed_url(url) or url
    response = get(url)
    try:
        return {"feed": _fetched(url, response)}
    except NotAFeed:
        pass
    final, _, body = response
    feeds = parse_opml(body)
    if feeds:
        return {"list": feeds}
    found = discover(final, body.decode("utf-8", "replace"))
    if not found:
        raise _error("error.feed_not_found")
    try:
        return {"feed": _fetched(found, get(found))}
    except NotAFeed:
        raise _error("error.feed_not_found") from None


# MARK: Site logos


def _origin(url):
    if not is_web(url):
        return None
    parts = urlsplit(url)
    return "%s://%s/" % (parts.scheme, parts.netloc)


def icon_page(feed_url, site_url):
    """The page whose icon stands for the feed: the channel or playlist page on
    YouTube, otherwise the front page of the site the feed belongs to."""
    return youtube_page(feed_url) or _origin(site_url) or _origin(feed_url)


def icon_candidates(page_url, page):
    """Icon addresses to try, best first."""
    if is_youtube(urlsplit(page_url).hostname):
        # The channel picture: the site icon would be the same for every channel.
        for tag in re.findall(r"<meta\b[^>]*>", page, re.I):
            if attribute("property", tag) == "og:image" and is_web(attribute("content", tag)):
                return [attribute("content", tag)]
        return []
    declared = []
    for tag in re.findall(r"<link\b[^>]*>", page, re.I):
        rel = (attribute("rel", tag) or "").lower().split()
        href = attribute("href", tag)
        touch = any(token.startswith("apple-touch-icon") for token in rel)
        if not href or not (touch or "icon" in rel):
            continue
        url = urljoin(page_url, href.strip())
        if not is_web(url) or urlsplit(url).path.lower().endswith(".svg"):
            continue
        size = re.match(r"\d+", attribute("sizes", tag) or "")
        declared.append((int(size.group(0)) if size else 180 if touch else 32, url))
    declared.sort(key=lambda entry: -entry[0])
    return [url for _, url in declared[:3]] + [urljoin(page_url, "/favicon.ico")]


def is_image(data):
    """A format the window can draw, told by its first bytes."""
    return (
        data.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF87a", b"GIF89a", b"\x00\x00\x01\x00", b"BM"))
        and len(data) > 16
    )


def drawable(data):
    """`data` as a picture the window can draw: as it is, or turned into PNG
    when it is WebP or AVIF, which Qt reads only with a package Omarchy does
    not install. None when it is neither."""
    if is_image(data):
        return data
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        coder = "webp"
    elif data[4:12] in (b"ftypavif", b"ftypavis"):
        coder = "avif"
    else:
        return None
    try:
        # The format is named, so ImageMagick reads the bytes as nothing else.
        return subprocess.run(
            ["magick", coder + ":-[0]", "-resize", "1600x1600>", "png:-"],
            input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None


def icon(feed_url, site_url):
    """Logo of the feed's site: its bytes, b"" when the site has none, or None
    when it could not be reached and is worth another try later."""
    page_url = icon_page(feed_url, site_url)
    if not page_url:
        return b""
    unreachable = False
    page = ""
    try:
        page_url, _, body = get(page_url)
        page = body.decode("utf-8", "replace")
    except FetchError as error:
        # A site that refuses its front page to feed readers may still serve /favicon.ico.
        unreachable = error.status is None
    for candidate in icon_candidates(page_url, page):
        try:
            data = get(candidate, accept="image/*", limit=ICON_LIMIT + 1)[2]
        except FetchError as error:
            unreachable = unreachable or error.status is None
            continue
        data = drawable(data) if len(data) <= ICON_LIMIT else None
        if data:
            return data
    return None if unreachable else b""
