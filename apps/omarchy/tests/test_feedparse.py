import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "backend"))

import feedparse  # noqa: E402

RSS = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/">
<channel>
  <title>示例 &amp; Blog</title>
  <link>https://example.com/</link>
  <image><title>Logo</title><link>https://example.com/logo</link></image>
  <item>
    <title>第一篇</title>
    <link>https://example.com/1</link>
    <guid isPermaLink="false">post-1</guid>
    <dc:creator>作者</dc:creator>
    <pubDate>Tue, 14 Nov 2023 22:13:20 +0000</pubDate>
    <description>Short &lt;b&gt;summary&lt;/b&gt;</description>
    <content:encoded><![CDATA[<p>Full <img src="https://example.com/p.jpg"> text</p>]]></content:encoded>
  </item>
  <item>
    <title>Second</title>
    <link>https://example.com/2</link>
    <pubDate>2023-11-15T00:00:00Z</pubDate>
    <enclosure url="https://example.com/cover.png" type="image/png"/>
    <description>Only a description&nbsp;here</description>
  </item>
</channel>
</rss>"""

ATOM = """<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:yt="http://www.youtube.com/xml/schemas/2015"
  xmlns:media="http://search.yahoo.com/mrss/">
  <title>Channel</title>
  <link rel="self" href="https://www.youtube.com/feeds/videos.xml?channel_id=UCBJycsmduvYEL83R_U4JriQ"/>
  <link rel="alternate" href="https://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ"/>
  <entry>
    <id>yt:video:dQw4w9WgXcQ</id>
    <yt:videoId>dQw4w9WgXcQ</yt:videoId>
    <title>A video</title>
    <link rel="alternate" href="https://www.youtube.com/watch?v=dQw4w9WgXcQ"/>
    <author><name>Someone</name><uri>https://www.youtube.com/channel/x</uri></author>
    <published>2024-01-02T03:04:05+00:00</published>
    <updated>2024-02-02T03:04:05+00:00</updated>
    <media:group>
      <media:title>A video</media:title>
      <media:thumbnail url="https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg" width="480" height="360"/>
      <media:description>Line one
https://example.com/link</media:description>
    </media:group>
  </entry>
  <entry>
    <id>urn:x:2</id>
    <title type="html">An &amp;amp; article</title>
    <link href="https://example.com/post"/>
    <updated>2024-03-01T00:00:00Z</updated>
    <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Hi <br/>there</p></div></content>
  </entry>
</feed>"""


class ParsingTests(unittest.TestCase):
    def test_rss(self):
        feed = feedparse.parse_feed(RSS.encode())
        self.assertEqual(feed["title"], "示例 & Blog")
        self.assertEqual(feed["site_url"], "https://example.com/")
        first, second = feed["items"]
        self.assertEqual(first["guid"], "post-1")
        self.assertEqual(first["title"], "第一篇")
        self.assertEqual(first["url"], "https://example.com/1")
        self.assertEqual(first["author"], "作者")
        self.assertEqual(first["summary"], "Short summary")
        self.assertIn("<p>Full", first["content_html"])
        self.assertEqual(first["image_url"], "https://example.com/p.jpg")
        self.assertEqual(first["published_at"], 1700000000.0)
        self.assertEqual(second["guid"], "https://example.com/2")
        self.assertEqual(second["image_url"], "https://example.com/cover.png")
        self.assertEqual(second["published_at"], 1700006400.0)
        self.assertEqual(second["summary"], "Only a description\u00a0here".replace("\u00a0", " "))

    def test_newrss_names_the_original_in_source(self):
        item = """<item><title>T</title><link>http://reader.example/articles/7</link>
          <guid isPermaLink="false">read-later:abc</guid><source%s>%s</source></item>"""
        feed = lambda *source: feedparse.parse_feed(  # noqa: E731
            ('<rss version="2.0"><channel><title>F</title>%s</channel></rss>' % (item % source)).encode()
        )
        self.assertEqual(feed("", "https://example.com/a?b=1&amp;c=2")["items"][0]["url"], "https://example.com/a?b=1&c=2")
        # The RSS meaning of the element, a feed's name with its address in an attribute, is no address to open.
        self.assertEqual(feed(' url="https://other.example/feed"', "Other Feed")["items"][0]["url"], "http://reader.example/articles/7")
        self.assertEqual(feed("", "javascript:alert(1)")["items"][0]["url"], "http://reader.example/articles/7")

    def test_atom_and_youtube(self):
        feed = feedparse.parse_feed(ATOM.encode())
        self.assertEqual(feed["title"], "Channel")
        self.assertEqual(feed["site_url"], "https://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ")
        video, post = feed["items"]
        self.assertEqual(video["guid"], "yt:video:dQw4w9WgXcQ")
        self.assertEqual(video["video_id"], "dQw4w9WgXcQ")
        self.assertEqual(video["author"], "Someone")
        self.assertEqual(video["image_url"], "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
        self.assertEqual(video["published_at"], 1704164645.0)
        self.assertIn('<a href="https://example.com/link">', video["content_html"])
        self.assertEqual(post["title"], "An & article")
        self.assertEqual(post["url"], "https://example.com/post")
        self.assertEqual(post["content_html"], "<div><p>Hi <br>there</p></div>")
        self.assertEqual(post["published_at"], 1709251200.0)

    def test_not_a_feed(self):
        with self.assertRaises(feedparse.NotAFeed):
            feedparse.parse_feed(b"<!doctype html><html><head><title>x</title></head><body></body></html>")
        with self.assertRaises(feedparse.NotAFeed):
            feedparse.parse_feed(b"")

    def test_feed_that_breaks_off_keeps_earlier_items(self):
        cut = RSS[: RSS.index("<item>", RSS.index("</item>"))] + "<item><title>half"
        self.assertEqual([item["guid"] for item in feedparse.parse_feed(cut.encode())["items"]], ["post-1"])

    def test_declared_encoding(self):
        data = '<?xml version="1.0" encoding="GBK"?><rss><channel><title>中文</title></channel></rss>'.encode("gbk")
        self.assertEqual(feedparse.parse_feed(data)["title"], "中文")

    def test_dates(self):
        for text, expected in [
            ("Tue, 14 Nov 2023 22:13:20 GMT", 1700000000.0),
            ("Wed, 15 Nov 2023 06:13:20 +0800", 1700000000.0),
            ("2023-11-14T22:13:20Z", 1700000000.0),
            ("2023-11-14T22:13:20.500+00:00", 1700000000.0),
            ("2023-11-15T06:13:20+08:00", 1700000000.0),
            ("2023-11-14 22:13:20", 1700000000.0),
            ("2023-11-14", 1699920000.0),
        ]:
            self.assertEqual(feedparse.parse_date(text), expected, text)
        self.assertIsNone(feedparse.parse_date("yesterday"))
        self.assertIsNone(feedparse.parse_date(""))


class YouTubeTests(unittest.TestCase):
    def test_addresses_that_map_to_a_feed(self):
        feed = "https://www.youtube.com/feeds/videos.xml?"
        self.assertEqual(
            feedparse.youtube_feed_url("https://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ/videos"),
            feed + "channel_id=UCBJycsmduvYEL83R_U4JriQ",
        )
        self.assertEqual(
            feedparse.youtube_feed_url("https://youtube.com/playlist?list=PLabcDEF123_-x"),
            feed + "playlist_id=PLabcDEF123_-x",
        )
        self.assertIsNone(feedparse.youtube_feed_url("https://www.youtube.com/@mkbhd"))
        self.assertIsNone(feedparse.youtube_feed_url("https://example.com/channel/UCBJycsmduvYEL83R_U4JriQ"))

    def test_channel_id_in_a_page(self):
        page = '<link rel="canonical" href="https://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ">'
        self.assertEqual(
            feedparse.youtube_channel_feed(page),
            "https://www.youtube.com/feeds/videos.xml?channel_id=UCBJycsmduvYEL83R_U4JriQ",
        )
        # A recommended channel elsewhere in the page is not the page's own.
        self.assertIsNone(feedparse.youtube_channel_feed('{"channelId":"UCBJycsmduvYEL83R_U4JriQ"}'))

    def test_video_ids(self):
        for url in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=3",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ",
            "https://www.youtube.com/live/dQw4w9WgXcQ?x=1",
        ]:
            self.assertEqual(feedparse.video_id(url), "dQw4w9WgXcQ", url)
        self.assertIsNone(feedparse.video_id("https://example.com/watch?v=dQw4w9WgXcQ"))
        self.assertIsNone(feedparse.video_id("https://www.youtube.com/watch?v=short"))
        self.assertFalse(feedparse.valid_video_id('dQw4w9WgXc"'))


OPML = """<?xml version="1.0"?>
<opml version="2.0"><head><title>x</title></head><body>
  <outline text="Top" xmlUrl="https://a.example/feed" htmlUrl="https://a.example/"/>
  <outline text="TECH">
    <outline title="B &amp; C" text="ignored" type="rss" xmlUrl="https://b.example/rss"/>
    <outline text="Inner">
      <outline text="D" xmlUrl="https://d.example/atom"/>
    </outline>
  </outline>
</body></opml>"""


class OPMLTests(unittest.TestCase):
    def test_parse(self):
        self.assertEqual(
            feedparse.parse_opml(OPML.encode()),
            [
                {"url": "https://a.example/feed", "title": "Top", "folder": ""},
                {"url": "https://b.example/rss", "title": "B & C", "folder": "TECH"},
                {"url": "https://d.example/atom", "title": "D", "folder": "Inner"},
            ],
        )
        self.assertEqual(feedparse.parse_opml(RSS.encode()), [])

    def test_round_trip(self):
        feeds = [
            {"url": "https://b.example/rss", "title": 'B & "C"', "site_url": "https://b.example/", "folder": "TECH"},
            {"url": "https://a.example/feed", "title": "Top", "site_url": None, "folder": ""},
            {"url": "https://c.example/feed", "title": "中文", "site_url": None, "folder": "AI"},
        ]
        parsed = feedparse.parse_opml(feedparse.export_opml(feeds).encode())
        self.assertEqual(
            parsed,
            [
                {"url": "https://a.example/feed", "title": "Top", "folder": ""},
                {"url": "https://c.example/feed", "title": "中文", "folder": "AI"},
                {"url": "https://b.example/rss", "title": 'B & "C"', "folder": "TECH"},
            ],
        )

    def test_export_opml_respects_custom_folder_order(self):
        feeds = [
            {"url": "https://b.example/rss", "title": "B", "site_url": None, "folder": "TECH"},
            {"url": "https://a.example/feed", "title": "Top", "site_url": None, "folder": ""},
            {"url": "https://c.example/feed", "title": "C", "site_url": None, "folder": "AI"},
            {"url": "https://d.example/feed", "title": "D", "site_url": None, "folder": "News"},
        ]
        parsed = feedparse.parse_opml(feedparse.export_opml(feeds, folders=["TECH", "News", "AI"]).encode())
        self.assertEqual(
            [item["folder"] for item in parsed],
            ["", "TECH", "News", "AI"],
        )


if __name__ == "__main__":
    unittest.main()
