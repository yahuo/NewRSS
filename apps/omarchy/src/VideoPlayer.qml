import QtQuick
import QtWebEngine

// YouTube's own player for one video, which starts playing once it is loaded.
WebEngineView {
  id: view

  property string video: ""
  // The window: translateSubtitles(items) answers with subtitlesTranslated.
  property Item reader: null
  // Whether the video's subtitles are translated. Nothing is added to the
  // player when they are not.
  property bool subtitles: false
  // Whether the original line is shown above the translated one.
  property bool bilingual: false
  // The resolved target language code for subtitles.
  property string subtitleLanguage: "zh-Hans"
  // Translations under way: the window's number for one -> the player's.
  property var asked: ({})

  function validLanguage(code) {
    var allowed = ["zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "pt", "ru"]
    return allowed.indexOf(code) >= 0 ? code : "zh-Hans"
  }

  // The scripts the Apple apps use: the hook hands the player's captions
  // over from the page's own world, and the rest runs in a world the page
  // cannot reach. There the player's frame queues what it wants translated and
  // rings; ringing is all a message on the console is taken for.
  function bridge() {
    var lang = validLanguage(subtitleLanguage)
    var failureFormat = I18n.t("subtitles.failure_format")
    return "(() => {"
      + "const waiting = new Map(), queue = [];"
      + "let last = 0;"
      + "globalThis.newrssReader = {"
      + "  take: () => JSON.stringify(queue.splice(0)),"
      + "  done(id, translations, error) {"
      + "    const asked = waiting.get(id);"
      + "    waiting.delete(id);"
      + "    if (error) asked?.reject(new Error(error)); else asked?.resolve(translations);"
      + "  },"
      + "};"
      + "newrssSubtitles.start((items) => new Promise((resolve, reject) => {"
      + "  waiting.set(++last, { resolve, reject });"
      + "  queue.push({ id: last, items });"
      + "  console.log('newrss-subtitles');"
      + "}), " + bilingual + ", " + JSON.stringify(lang) + ", " + JSON.stringify(failureFormat) + ");"
      + "})();"
  }

  // A link in the player, as the one to the video's page on YouTube.
  signal linkActivated(string url)

  function script(name, world, values) {
    values.name = name
    values.worldId = world
    values.injectionPoint = WebEngineScript.DocumentCreation
    values.runsOnSubFrames = true
    return values
  }

  // YouTube refuses to play in a page that has no address, so the page gets one.
  function play() {
    if (!video) return
    var lang = validLanguage(subtitleLanguage)
    asked = ({})
    userScripts.collection = !subtitles ? [] : [
      script("hook-lang", WebEngineScript.MainWorld, { sourceCode: "globalThis.__newrssSubtitleLang=" + JSON.stringify(lang) + ";" }),
      script("hook", WebEngineScript.MainWorld, { sourceUrl: "qrc:/SubtitleHook.js" }),
      script("subtitles", WebEngineScript.ApplicationWorld, { sourceUrl: "qrc:/Subtitles.js" }),
      script("bridge", WebEngineScript.ApplicationWorld, { sourceCode: bridge() }),
    ]
    loadHtml(
      "<!doctype html><style>"
      + "html, body { height: 100%; margin: 0; overflow: hidden; background: black; }"
      + "iframe { display: block; width: 100%; height: 100%; border: 0; }"
      + "</style><iframe name=\"player\" src=\"https://www.youtube-nocookie.com/embed/" + video + "?autoplay=1" + (subtitles ? "&cc_load_policy=1" : "") + "\""
      + " allow=\"autoplay; encrypted-media; picture-in-picture; fullscreen\""
      + " referrerpolicy=\"strict-origin-when-cross-origin\"></iframe>",
      "http://app.newrss.reader/")
  }

  backgroundColor: "black"
  settings.playbackRequiresUserGesture: false
  onVideoChanged: play()
  onSubtitlesChanged: play()
  onBilingualChanged: if (subtitles) play()
  onSubtitleLanguageChanged: if (subtitles) play()
  onJavaScriptConsoleMessage: function(level, message) {
    if (!subtitles || message !== "newrss-subtitles") return
    var lang = validLanguage(subtitleLanguage)
    findFrameByName("player").runJavaScript("newrssReader.take()", WebEngineScript.ApplicationWorld, function(taken) {
      if (validLanguage(view.subtitleLanguage) !== lang) return
      var requests = taken ? JSON.parse(taken) : []
      for (var i = 0; i < requests.length; i++) view.asked[view.reader.translateSubtitles(requests[i].items, lang)] = requests[i].id
    })
  }
  onFullScreenRequested: function(request) { request.accept() }
  onNewWindowRequested: function(request) { linkActivated(request.requestedUrl.toString()) }
  // A click works the player and leaves the keys with the reader. Without the
  // focus the player would not get the click at all.
  onActiveFocusChanged: if (activeFocus && !isFullScreen) reader.forceActiveFocus()

  // A translation that arrives after its player is gone finds nobody waiting.
  Connections {
    target: view.reader

    function onSubtitlesTranslated(request, translations, error) {
      var id = view.asked[request]
      if (id === undefined) return
      delete view.asked[request]
      // Without the function the world would be taken for one, and the call
      // would run in the page's own world.
      view.findFrameByName("player").runJavaScript(
        "newrssReader.done(" + id + "," + JSON.stringify(translations) + "," + JSON.stringify(error) + ")",
        WebEngineScript.ApplicationWorld, function() {})
    }
  }

  // The engine leaves it to the app to end full screen on Escape.
  Shortcut {
    sequence: "Esc"
    enabled: view.isFullScreen
    onActivated: view.triggerWebAction(WebEngineView.ExitFullScreen)
  }
}
