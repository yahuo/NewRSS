import QtQuick

// A button of the toolbars: a Nerd Font glyph or a short word.
Rectangle {
  id: root

  property string text: ""
  property string icon: ""
  property bool spinning: false
  // Framed at rest too, for a button that stands alone.
  property bool outlined: false
  property color foreground: theme.foreground
  property string fontFamily: "JetBrainsMono Nerd Font"

  signal clicked()

  implicitWidth: label.implicitWidth + 22
  implicitHeight: label.implicitHeight + 14
  radius: theme.radius
  color: mouse.pressed ? Qt.alpha(theme.foreground, 0.22) : mouse.containsMouse ? Qt.alpha(theme.foreground, 0.08) : "transparent"
  border.width: outlined || mouse.containsMouse ? 1 : 0
  border.color: Qt.alpha(theme.foreground, 0.25)
  scale: mouse.pressed ? 0.97 : 1

  Text {
    id: label
    anchors.centerIn: parent
    text: root.icon || root.text
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: root.icon ? Sizes.title : Sizes.body
    rotation: 0

    RotationAnimation on rotation {
      from: 0
      to: 360
      duration: 900
      loops: Animation.Infinite
      running: root.spinning
      onStopped: label.rotation = 0
    }
  }

  MouseArea {
    id: mouse
    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    onClicked: root.clicked()
  }
}
