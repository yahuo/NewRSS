import Foundation

enum Fixtures {
  static let rss = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"
      xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:atom="http://www.w3.org/2005/Atom">
      <channel>
        <title>Example &amp; Blog</title>
        <link>https://example.com/</link>
        <atom:link href="https://example.com/feed.xml" rel="self" type="application/rss+xml"/>
        <image><title>Logo</title><link>https://example.com/logo</link></image>
        <item>
          <title>First &lt;b&gt;post&lt;/b&gt;</title>
          <link>https://example.com/first</link>
          <guid isPermaLink="false">post-1</guid>
          <dc:creator>Ada</dc:creator>
          <pubDate>Mon, 21 Dec 2026 08:30:00 +0800</pubDate>
          <description>Short &amp; sweet</description>
          <content:encoded><![CDATA[<p>Full <em>text</em></p><img src="https://example.com/a.png" alt="">]]></content:encoded>
        </item>
        <item>
          <title>Second</title>
          <guid>https://example.com/second</guid>
          <pubDate>Sun, 20 Dec 2026 10:00:00 GMT</pubDate>
          <description><![CDATA[<p>Only a description</p>]]></description>
          <enclosure url="https://example.com/cover.jpg" type="image/jpeg" length="1"/>
        </item>
      </channel>
    </rss>
    """

  static let atom = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom Site</title>
      <link rel="self" href="https://atom.example/feed"/>
      <link href="https://atom.example/"/>
      <author><name>Site Author</name></author>
      <entry>
        <title type="html">Hello &amp;amp; welcome</title>
        <id>tag:atom.example,2026:1</id>
        <link rel="alternate" href="https://atom.example/hello"/>
        <updated>2026-12-22T09:00:00Z</updated>
        <published>2026-12-21T09:00:00.500+08:00</published>
        <author><name>Grace</name></author>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Line one<br/>Line &lt;two&gt;</p></div></content>
      </entry>
      <entry>
        <title>Summary only</title>
        <id>tag:atom.example,2026:2</id>
        <link href="https://atom.example/two"/>
        <updated>2026-12-20T09:00:00Z</updated>
        <summary>Plain summary</summary>
      </entry>
    </feed>
    """

  static let youtube = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
     <link rel="self" href="http://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv"/>
     <id>yt:channel:abcdefghijklmnopqrstuv</id>
     <yt:channelId>abcdefghijklmnopqrstuv</yt:channelId>
     <title>Some Channel</title>
     <link rel="alternate" href="https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv"/>
     <author>
      <name>Some Channel</name>
      <uri>https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv</uri>
     </author>
     <published>2012-01-01T00:00:00+00:00</published>
     <entry>
      <id>yt:video:dQw4w9WgXcQ</id>
      <yt:videoId>dQw4w9WgXcQ</yt:videoId>
      <yt:channelId>UCabcdefghijklmnopqrstuv</yt:channelId>
      <title>A video title</title>
      <link rel="alternate" href="https://www.youtube.com/watch?v=dQw4w9WgXcQ"/>
      <author>
       <name>Some Channel</name>
       <uri>https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv</uri>
      </author>
      <published>2026-12-20T15:00:07+00:00</published>
      <updated>2026-12-21T02:11:45+00:00</updated>
      <media:group>
       <media:title>A video title</media:title>
       <media:content url="https://www.youtube.com/v/dQw4w9WgXcQ?version=3" type="application/x-shockwave-flash" width="640" height="390"/>
       <media:thumbnail url="https://i1.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg" width="480" height="360"/>
       <media:description>First line
    More at https://example.com/x &amp; elsewhere</media:description>
       <media:community>
        <media:starRating count="10" average="5.00" min="1" max="5"/>
        <media:statistics views="100"/>
       </media:community>
      </media:group>
     </entry>
     <entry>
      <id>yt:video:short000001</id>
      <title>A short</title>
      <link rel="alternate" href="https://www.youtube.com/shorts/short000001"/>
      <published>2026-12-19T15:00:07+00:00</published>
     </entry>
    </feed>
    """

  static let rdf = """
    <?xml version="1.0"?>
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/"
      xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel rdf:about="https://rdf.example/">
        <title>RDF Site</title>
        <link>https://rdf.example/</link>
      </channel>
      <item rdf:about="https://rdf.example/a">
        <title>RDF item</title>
        <link>https://rdf.example/a</link>
        <dc:date>2026-12-18T00:00:00Z</dc:date>
        <description>RDF text</description>
      </item>
    </rdf:RDF>
    """

  static let opml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <opml version="2.0">
      <head><title>Subscriptions</title></head>
      <body>
        <outline text="Top" title="Top" type="rss" xmlUrl="https://top.example/feed" htmlUrl="https://top.example/"/>
        <outline text="Tech &amp; News">
          <outline text="Inner" type="rss" xmlUrl="https://inner.example/rss"/>
          <outline text="Videos">
            <outline text="Channel" type="rss" xmlUrl="https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv"/>
          </outline>
        </outline>
      </body>
    </opml>
    """

  static let channelPage = """
    <html><head><title>Some Channel - YouTube</title>
    <link rel="canonical" href="https://www.youtube.com/channel/UCabcdefghijklmnopqrstuv">
    <link rel="alternate" type="application/rss+xml" title="RSS" href="https://www.youtube.com/feeds/videos.xml?channel_id=UCabcdefghijklmnopqrstuv">
    </head><body><script>var x = {"channelId":"UCzzzzzzzzzzzzzzzzzzzzzz","externalId":"UCabcdefghijklmnopqrstuv"}</script></body></html>
    """
}
