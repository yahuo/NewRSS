import QtQuick

// A one-line text field.
TextInput {
  id: root

  leftPadding: 11
  rightPadding: 11
  topPadding: 8
  bottomPadding: 8
  clip: true
  color: theme.foreground
  selectionColor: Qt.alpha(theme.accent, 0.4)
  selectedTextColor: theme.foreground
  selectByMouse: true

  Rectangle {
    z: -1
    anchors.fill: parent
    radius: theme.radius
    color: "transparent"
    border.width: 1
    border.color: root.activeFocus ? theme.accent : Qt.alpha(theme.foreground, 0.25)
  }

  HoverHandler { cursorShape: Qt.IBeamCursor }
}
