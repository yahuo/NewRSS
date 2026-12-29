import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "plugin", "backend"))

import article  # noqa: E402

BASE = "https://site.example/post/1"
SPAN = "<span style=\"font-family:'LXGW WenKai'\">%s</span>"


def html(markup):
    return "".join(block["html"] for block in article.blocks(markup, BASE) if block["type"] == "html")


class SanitizerTests(unittest.TestCase):
    def test_scripts_and_attributes_are_dropped(self):
        markup = '<p onclick="x()" style="color:red">Hi<script>alert(1)</script><style>p{}</style></p><iframe src="https://e.example"></iframe>'
        self.assertEqual(html(markup), "<p>Hi</p>")

    def test_links(self):
        self.assertEqual(html('<a href="/rel?a=1&amp;b=2" target="_blank">x</a>'), '<a href="https://site.example/rel?a=1&amp;b=2">x</a>')
        for address in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", ""]:
            self.assertEqual(html('<a href="%s">x</a>' % address), "<a>x</a>", address)
        self.assertEqual(html('<a href=\'https://e.example/"><b>\'>x</a>'), '<a href="https://e.example/&quot;&gt;&lt;b&gt;">x</a>')

    def test_pictures_become_their_own_blocks(self):
        blocks = article.blocks(
            '<p>before</p><figure><img src="/a.png"><figcaption>cap</figcaption></figure><p>after <img data-src="https://cdn.example/b.jpg" src="data:image/gif;base64,R0"></p>',
            BASE,
        )
        self.assertEqual(
            blocks,
            [
                {"type": "html", "html": "<p>before</p>"},
                {"type": "image", "url": "https://site.example/a.png"},
                {"type": "html", "html": "<div><div>cap</div></div><p>after </p>"},
                {"type": "image", "url": "https://cdn.example/b.jpg"},
            ],
        )

    def test_pictures_that_are_not_shown(self):
        self.assertEqual(article.blocks('<img src="file:///etc/passwd"><img src="https://t.example/p.gif" width="1" height="1">', BASE), [])

    def test_srcset(self):
        blocks = article.blocks('<img srcset="https://e.example/small.jpg 480w, https://e.example/big.jpg 1200w">', BASE)
        self.assertEqual(blocks, [{"type": "image", "url": "https://e.example/small.jpg"}])

    def test_lists_close_their_items(self):
        self.assertEqual(html("<ul><li>one<li>two</ul>"), "<ul><li>one</li><li>two</li></ul>")
        self.assertEqual(html("<p>one<p>two"), "<p>one</p><p>two</p>")

    def test_chinese_runs_get_the_chinese_font(self):
        self.assertEqual(html("<p>Hello 世界，你好 &amp; bye</p>"), "<p>Hello %s &amp; bye</p>" % (SPAN % "世界，你好"))
        self.assertEqual(article.mixed("a<b>&中"), "a&lt;b&gt;&amp;" + SPAN % "中")

    def test_text_is_escaped(self):
        self.assertEqual(html("<p>1 &lt; 2 &amp;&amp; <unknown-tag>x</unknown-tag></p>"), "<p>1 &lt; 2 &amp;&amp; x</p>")

    def test_renamed_and_structural_tags(self):
        self.assertEqual(html("<section><strike>a</strike><kbd>b</kbd></section>"), "<div><s>a</s><code>b</code></div>")

    def test_empty(self):
        self.assertEqual(article.blocks("", BASE), [])
        self.assertEqual(article.blocks("   \n ", BASE), [])


if __name__ == "__main__":
    unittest.main()
