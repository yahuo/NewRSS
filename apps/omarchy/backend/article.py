"""Feed markup as blocks the window can draw.

The window has no web view: text goes to Qt's rich text, which knows a small
subset of HTML, and each picture becomes an item of its own. Nothing but that
subset gets through, and every address that does is a web address.
"""

import re
from html import escape
from html.parser import HTMLParser
from urllib.parse import urljoin

from net import is_web

CJK_FONT = "LXGW WenKai"
# Chinese, Japanese and Korean text and its punctuation, drawn in the Chinese
# font; everything else stays in the window's Latin font.
_CJK = re.compile("[\u2e80-\u9fff\uf900-\ufaff\ufe30-\ufe4f\uff00-\uffef]+")

_KEPT = {
    "p", "br", "hr", "a", "b", "strong", "i", "em", "u", "s", "del", "code", "pre", "blockquote",
    "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "table", "thead", "tbody", "tr", "td", "th",
    "sub", "sup", "div",
}
# Blocks the subset has no name for keep their line break.
_AS_DIV = {"section", "article", "figure", "figcaption", "header", "footer", "main", "aside", "details", "summary", "dl", "dt", "dd", "center", "address"}
_RENAMED = {"strike": "s", "ins": "u", "tt": "code", "kbd": "code", "samp": "code", "cite": "i", "dfn": "i", "var": "i"}
# Dropped together with what is inside them.
_SKIPPED = {
    "script", "style", "iframe", "svg", "noscript", "template", "head", "title", "object", "embed", "video",
    "audio", "canvas", "form", "button", "select", "textarea", "math",
}
_VOID = {"br", "hr"}
_PARAGRAPH = {
    "p", "div", "blockquote", "pre", "ul", "ol", "table", "hr",
    "h1", "h2", "h3", "h4", "h5", "h6",
}
_LINE = {"li", "tr"}
_CELL = {"td", "th"}
_SPACE = re.compile(r"\s+")


def mixed(text):
    """Escaped text with the Chinese runs wrapped in the Chinese font."""
    return _CJK.sub(lambda run: "<span style=\"font-family:'%s'\">%s</span>" % (CJK_FONT, run.group(0)), escape(text, quote=False))


class _Blocks(HTMLParser):
    def __init__(self, base):
        super().__init__(convert_charrefs=True)
        self.base = base
        self.blocks = []
        self.markup = []
        self.has_text = False
        self.open = []  # start tags still open in the current markup, as (name, markup)
        self.skipping = None
        self.skip_depth = 0

    def _address(self, value):
        value = (value or "").strip()
        url = urljoin(self.base or "", value) if value else ""
        return url if is_web(url) else None

    def _flush(self):
        """Ends the current markup as a block and starts the next one inside the same open tags."""
        # Tags opened right before a picture hold nothing yet: they open in the next block instead.
        empty = 0
        while empty < len(self.open) and empty < len(self.markup) and self.markup[-1 - empty] is self.open[-1 - empty][1]:
            empty += 1
        if self.has_text:
            body = self.markup[: len(self.markup) - empty]
            closing = ["</%s>" % name for name, _ in reversed(self.open[: len(self.open) - empty])]
            self.blocks.append({"type": "html", "html": "".join(body + closing)})
        self.markup = [markup for _, markup in self.open]
        self.has_text = False

    def _close(self, name):
        """Closes `name` and whatever was left open inside it."""
        while self.open:
            opened, _ = self.open.pop()
            self.markup.append("</%s>" % opened)
            if opened == name:
                break

    def _nearest(self, names):
        return next((name for name, _ in reversed(self.open) if name in names), None)

    def handle_starttag(self, tag, attrs):
        if self.skipping:
            self.skip_depth += tag == self.skipping
            return
        if tag in _SKIPPED:
            self.skipping, self.skip_depth = tag, 1
            return
        attrs = dict(attrs)
        if tag == "img":
            # A page that loads its pictures late keeps the real address beside a placeholder `src`.
            sources = (
                attrs.get("data-src"), attrs.get("data-original"), attrs.get("src"),
                (attrs.get("srcset") or "").split(",")[0].strip().split(" ")[0],
            )
            url = next(filter(None, map(self._address, sources)), None)
            # A one pixel picture is a tracker, not an illustration.
            if url and attrs.get("width") not in ("0", "1") and attrs.get("height") not in ("0", "1"):
                self._flush()
                self.blocks.append({"type": "image", "url": url})
            return
        name = "div" if tag in _AS_DIV else _RENAMED.get(tag, tag)
        if name not in _KEPT:
            return
        # A new paragraph, list item or cell ends the one before it.
        if name == "p" and self._nearest(("p",)):
            self._close("p")
        elif name == "li" and self._nearest(("li", "ul", "ol")) == "li":
            self._close("li")
        elif name == "tr" and self._nearest(("tr", "table")) == "tr":
            self._close("tr")
        elif name in ("td", "th") and self._nearest(("td", "th", "tr")) in ("td", "th"):
            self._close(self._nearest(("td", "th")))
        markup = "<%s>" % name
        if name == "a":
            url = self._address(attrs.get("href"))
            markup = '<a href="%s">' % escape(url) if url else "<a>"
        self.markup.append(markup)
        if name == "hr":
            self.has_text = True
        if name not in _VOID:
            self.open.append((name, markup))

    def handle_endtag(self, tag):
        if self.skipping:
            self.skip_depth -= tag == self.skipping
            if not self.skip_depth:
                self.skipping = None
            return
        name = "div" if tag in _AS_DIV else _RENAMED.get(tag, tag)
        if name not in _VOID and self._nearest((name,)):
            self._close(name)

    def handle_data(self, data):
        if self.skipping:
            return
        if data.strip():
            self.has_text = True
        self.markup.append(mixed(data))


def blocks(markup, base):
    """`markup` as a list of {"type": "html", "html": …} and {"type": "image", "url": …}.

    Links and pictures are resolved against `base`, the entry's own address.
    """
    parser = _Blocks(base)
    parser.feed(markup)
    parser.close()
    parser._flush()
    return parser.blocks


class _PlainText(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.started = False
        self.pending_break = 0
        self.pending_tab = False
        self.row_has_cell = False
        self.pre_depth = 0
        self.pre_buf = []
        self.skipping = None
        self.skip_depth = 0

    def _break(self, count):
        if count > self.pending_break:
            self.pending_break = count
        self.pending_tab = False

    def _emit_separator(self):
        if not self.started:
            self.pending_break = 0
            self.pending_tab = False
            return
        if self.pending_break:
            if self.parts and self.parts[-1].endswith(" "):
                self.parts[-1] = self.parts[-1].rstrip(" ")
            self.parts.append("\n" * self.pending_break)
        elif self.pending_tab:
            if self.parts and self.parts[-1].endswith(" "):
                self.parts[-1] = self.parts[-1].rstrip(" ")
            self.parts.append("\t")
        self.pending_break = 0
        self.pending_tab = False

    def _flush_pre(self):
        text = "".join(self.pre_buf).replace("\r\n", "\n").replace("\r", "\n").strip("\n")
        self.pre_buf = []
        if text.strip():
            self._emit_separator()
            self.parts.append(text)
            self.started = True

    def handle_starttag(self, tag, attrs):
        if self.skipping:
            self.skip_depth += tag == self.skipping
            return
        if tag in _SKIPPED:
            self.skipping, self.skip_depth = tag, 1
            return
        if tag == "img":
            attrs = dict(attrs)
            if attrs.get("width") not in ("0", "1") and attrs.get("height") not in ("0", "1"):
                self._break(2)
            return
        name = "div" if tag in _AS_DIV else _RENAMED.get(tag, tag)
        if name == "pre":
            if not self.pre_depth:
                self._break(2)
            self.pre_depth += 1
            return
        if self.pre_depth:
            if name == "br":
                self.pre_buf.append("\n")
            return
        if name == "br":
            self._break(1)
        elif name in _PARAGRAPH:
            self._break(2)
        elif name in _LINE:
            self._break(1)
            if name == "tr":
                self.row_has_cell = False
        elif name in _CELL:
            if self.row_has_cell and not self.pending_break:
                self.pending_tab = True
            self.row_has_cell = True

    def handle_endtag(self, tag):
        if self.skipping:
            self.skip_depth -= tag == self.skipping
            if not self.skip_depth:
                self.skipping = None
            return
        name = "div" if tag in _AS_DIV else _RENAMED.get(tag, tag)
        if name == "pre" and self.pre_depth:
            self.pre_depth -= 1
            if not self.pre_depth:
                self._flush_pre()
                self._break(2)
            return
        if self.pre_depth:
            return
        if name in _PARAGRAPH:
            self._break(2)
        elif name in _LINE:
            self._break(1)
            if name == "tr":
                self.row_has_cell = False

    def handle_data(self, data):
        if self.skipping:
            return
        if self.pre_depth:
            self.pre_buf.append(data)
            return
        text = _SPACE.sub(" ", data)
        if text == " " and (
            not self.started or self.pending_break or self.pending_tab
            or (self.parts and self.parts[-1].endswith(" "))
        ):
            return
        self._emit_separator()
        if not self.parts or self.parts[-1].endswith(("\n", "\t", " ")):
            text = text.lstrip(" ")
        if text:
            self.parts.append(text)
            self.started = True


def plain_text(markup):
    """`markup` as plain text, with paragraphs separated by blank lines and no images or tags."""
    parser = _PlainText()
    parser.feed(markup or "")
    parser.close()
    if parser.pre_depth:
        parser._flush_pre()
    return "".join(parser.parts).rstrip(" \n\t")
