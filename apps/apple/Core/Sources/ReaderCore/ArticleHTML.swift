import Foundation

/// The page the article view loads. Feed markup is untrusted: the policy below
/// blocks every script in the page itself while still letting the embedded
/// video players (which run in their own frames) work.
public enum ArticleHTML {
  static let policy =
    "default-src 'none'; img-src * data: blob:; media-src *; style-src 'unsafe-inline'; "
    + "frame-src https://www.youtube.com https://www.youtube-nocookie.com https://player.vimeo.com; "
    + "font-src \(fontScheme):; form-action 'none'; base-uri http: https:"

  /// The scheme the app serves its font files under.
  public static let fontScheme = "reader-font"

  /// Latin text is set in JetBrains Mono and Chinese in LXGW WenKai, which has
  /// no weight above medium and no italic.
  private static let fontFaces = [
    ("JetBrains Mono", "normal", "normal", "JetBrainsMono-Regular"),
    ("JetBrains Mono", "bold", "normal", "JetBrainsMono-Bold"),
    ("JetBrains Mono", "normal", "italic", "JetBrainsMono-Italic"),
    ("JetBrains Mono", "bold", "italic", "JetBrainsMono-BoldItalic"),
    ("LXGW WenKai", "normal", "normal", "LXGWWenKai-Regular"),
    ("LXGW WenKai", "bold", "normal", "LXGWWenKai-Medium"),
  ].map { family, weight, style, file in
    "@font-face { font-family: \"\(family)\"; font-weight: \(weight); font-style: \(style); "
      + "src: local(\"\(file)\"), url(\"\(fontScheme):///\(file).ttf\"); }"
  }.joined(separator: "\n")

  public static func page(
    entry: Entry, contentHTML: String, dateText: String, locale: Locale = InterfaceLanguage.system.locale()
  ) -> String {
    let title = HTMLText.escape(entry.title)
    let bodyHTML = entry.isSaved ? ReadLaterPlaceholder.displayHTML(contentHTML, locale: locale) : contentHTML
    let heading = entry.url.map { "<a href=\"\(HTMLText.escape($0))\">\(title)</a>" } ?? title
    // The page itself is loaded under the app's own address, so the entry's
    // address is what relative links and images in the feed's markup resolve against.
    let base = entry.webURL.map { "<base href=\"\(HTMLText.escape($0.absoluteString))\">" } ?? ""
    let author = entry.author == entry.feedTitle ? nil : entry.author
    let meta = [entry.feedTitle, author ?? "", dateText]
      .filter { !$0.isEmpty }.map(HTMLText.escape).joined(separator: " · ")
    var video = ""
    if let id = entry.videoID {
      video = """
        <div class="video"><iframe src="https://www.youtube-nocookie.com/embed/\(HTMLText.escape(id))?playsinline=1"
          allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen
          referrerpolicy="strict-origin-when-cross-origin"></iframe></div>
        """
    }
    return """
      <!doctype html>
      <html>
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
      \(base)
      <meta name="referrer" content="no-referrer">
      <meta http-equiv="Content-Security-Policy" content="\(policy)">
      <style>\(fontFaces)\n\(style)</style>
      </head>
      <body>
      <header><h1>\(heading)</h1><p class="meta">\(meta)</p></header>
      \(video)
      <article>\(bodyHTML)</article>
      </body>
      </html>
      """
  }

  private static let style = """
    :root { color-scheme: light dark; --text: #1d1d1f; --muted: #6e6e73; --rule: #d2d2d7; --link: #0a66d8; }
    @media (prefers-color-scheme: dark) {
      :root { --text: #e8e8ed; --muted: #98989d; --rule: #3a3a3c; --link: #5aa9ff; }
    }
    html { -webkit-text-size-adjust: 100%; }
    body {
      margin: 0 auto; padding: 28px 22px 64px; max-width: 720px; color: var(--text);
      font: 16px/1.7 "JetBrains Mono", "LXGW WenKai", -apple-system, system-ui, sans-serif;
      font-synthesis: none; overflow-wrap: break-word;
    }
    header h1 { font-size: 1.6em; line-height: 1.25; margin: 0 0 8px; }
    header h1 a { color: inherit; text-decoration: none; }
    .meta { color: var(--muted); font-size: 0.85em; margin: 0 0 24px; }
    a { color: var(--link); }
    img, video, iframe, table { max-width: 100%; }
    img, video { height: auto; border-radius: 6px; }
    figure { margin: 1.2em 0; }
    figcaption { color: var(--muted); font-size: 0.85em; }
    pre { overflow-x: auto; padding: 12px; border: 1px solid var(--rule); border-radius: 6px; font-size: 0.85em; }
    code, pre, kbd, samp { font-family: inherit; }
    blockquote { margin: 1em 0; padding-left: 14px; border-left: 3px solid var(--rule); color: var(--muted); }
    hr { border: 0; border-top: 1px solid var(--rule); }
    .video { position: relative; aspect-ratio: 16 / 9; margin: 0 0 20px; background: #000; border-radius: 8px;
      overflow: hidden; }
    .video iframe { position: absolute; inset: 0; width: 100%; height: 100%; border: 0; }
    """
}
