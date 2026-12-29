import QtQuick

// What a row of a list is drawn on. The window has one cursor, moved by the
// keys and by the pointer alike, so a row never colors itself on hover: it
// shows `hasCursor`, and `current` for what the next pane is showing.
Rectangle {
  property bool hasCursor: false
  property bool current: false

  radius: theme.radius
  color: hasCursor ? Qt.alpha(theme.foreground, 0.08) : current ? Qt.alpha(theme.foreground, 0.18) : "transparent"
  border.width: hasCursor ? 1 : 0
  border.color: Qt.alpha(theme.foreground, 0.25)

  Behavior on color {
    ColorAnimation { duration: 60 }
  }
}
