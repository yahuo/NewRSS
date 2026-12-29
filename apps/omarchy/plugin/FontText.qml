import QtQuick
import qs.Commons

// Text in the reader's two typefaces: JetBrains Mono, with the Chinese runs in
// LXGW WenKai. `value` is plain text: markup in it is shown, not interpreted.
// Rich text neither elides nor limits its lines, so a caller that wants a
// fixed number of lines sets the line height and a height, and the rest is
// clipped.
Text {
  id: root

  property string value: ""

  function mixed(text) {
    // The same runs the backend wraps in article text.
    return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(
      /[\u2e80-\u9fff\uf900-\ufaff\ufe30-\ufe4f\uff00-\uffef]+/g,
      function(run) { return "<span style=\"font-family:'LXGW WenKai'\">" + run + "</span>" })
  }

  textFormat: Text.RichText
  text: mixed(value)
  color: Color.foreground
  font.family: "JetBrainsMono Nerd Font"
  font.pixelSize: Style.font.body
  clip: true
}
