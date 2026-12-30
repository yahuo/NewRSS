import QtQuick

// A one-line text field.
TextInput {
  id: root

  property string placeholder: ""

  leftPadding: 11
  rightPadding: 11
  topPadding: 8
  bottomPadding: 8
  clip: true
  color: theme.foreground
  selectionColor: Qt.alpha(theme.accent, 0.4)
  selectedTextColor: theme.foreground
  selectByMouse: true

  Text {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    anchors.leftMargin: parent.leftPadding
    anchors.rightMargin: parent.rightPadding
    visible: root.placeholder !== "" && root.text === "" && !root.preeditText
    text: root.placeholder
    font: root.font
    color: Qt.darker(theme.foreground, 1.4)
    elide: Text.ElideRight
  }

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
