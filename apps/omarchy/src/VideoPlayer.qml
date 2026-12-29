import QtQuick
import QtWebEngine

// YouTube's own player for one video, which starts playing once it is loaded.
WebEngineView {
  id: view

  property string video: ""
  property Item reader: null

  // A link in the player, as the one to the video's page on YouTube.
  signal linkActivated(string url)

  backgroundColor: "black"
  settings.playbackRequiresUserGesture: false
  // YouTube refuses to play in a page that has no address, so the page gets one.
  onVideoChanged: loadHtml(
    "<!doctype html><style>"
    + "html, body { height: 100%; margin: 0; overflow: hidden; background: black; }"
    + "iframe { display: block; width: 100%; height: 100%; border: 0; }"
    + "</style><iframe src=\"https://www.youtube-nocookie.com/embed/" + video + "?autoplay=1\""
    + " allow=\"autoplay; encrypted-media; picture-in-picture; fullscreen\""
    + " referrerpolicy=\"strict-origin-when-cross-origin\"></iframe>",
    "http://app.newrss.reader/")
  onFullScreenRequested: function(request) { request.accept() }
  onNewWindowRequested: function(request) { linkActivated(request.requestedUrl.toString()) }
  // A click works the player and leaves the keys with the reader. Without the
  // focus the player would not get the click at all.
  onActiveFocusChanged: if (activeFocus && !isFullScreen) reader.forceActiveFocus()

  // The engine leaves it to the app to end full screen on Escape.
  Shortcut {
    sequence: "Esc"
    enabled: view.isFullScreen
    onActivated: view.triggerWebAction(WebEngineView.ExitFullScreen)
  }
}
