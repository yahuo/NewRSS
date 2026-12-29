import QtQuick
import qs.Ui
import qs.Commons

// One entry of the list: unread dot, title, the start of its text, where it
// is from and when, and its picture. `entry` is a row of the panel's model.
CursorSurface {
  id: root

  property var entry
  property var reader: null
  property string when: ""

  readonly property int titleLine: Math.round(Style.font.title * 1.45)
  readonly property int summaryLine: Math.round(Style.font.bodySmall * 1.5)
  readonly property int pad: Style.space(10)
  readonly property color dim: Qt.darker(Color.foreground, 1.4)

  signal pressed()
  signal pointerMoved(var item, var mouse)

  // Two lines of title and one of text, or one and two; then the source.
  height: pad * 2 + titleLine * 2 + summaryLine * 2 + Style.space(4)

  Rectangle {
    x: Style.space(8)
    y: root.pad + (root.titleLine - height) / 2
    width: Style.space(7)
    height: width
    radius: width / 2
    color: Color.accent
    visible: !root.entry.read
  }

  Item {
    id: words
    anchors.left: parent.left
    anchors.leftMargin: Style.space(22)
    anchors.right: picture.visible ? picture.left : parent.right
    anchors.rightMargin: root.pad
    y: root.pad
    height: root.titleLine * 2 + root.summaryLine

    FontText {
      id: title
      width: parent.width
      height: Math.min(implicitHeight, root.titleLine * 2)
      value: root.entry.title
      wrapMode: Text.Wrap
      lineHeight: root.titleLine
      lineHeightMode: Text.FixedHeight
      font.pixelSize: Style.font.title
      font.bold: !root.entry.read
      opacity: root.entry.read ? 0.6 : 1
    }

    FontText {
      anchors.top: title.bottom
      width: parent.width
      height: Math.floor((parent.height - title.height) / root.summaryLine) * root.summaryLine
      value: root.entry.summary
      wrapMode: Text.Wrap
      lineHeight: root.summaryLine
      lineHeightMode: Text.FixedHeight
      font.pixelSize: Style.font.bodySmall
      color: root.dim
      opacity: root.entry.read ? 0.7 : 1
    }
  }

  Row {
    anchors.left: words.left
    anchors.right: words.right
    anchors.top: words.bottom
    anchors.topMargin: Style.space(4)
    height: root.summaryLine
    spacing: Style.space(6)
    clip: true

    Text {
      visible: root.entry.starred
      text: "\uf005"
      color: Color.accent
      font.family: "JetBrainsMono Nerd Font"
      font.pixelSize: Style.font.caption
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      visible: root.entry.video
      text: "\uf04b"
      color: root.dim
      font.family: "JetBrainsMono Nerd Font"
      font.pixelSize: Style.font.caption
      anchors.verticalCenter: parent.verticalCenter
    }

    FontText {
      value: root.entry.feed + (root.when ? " · " + root.when : "")
      font.pixelSize: Style.font.caption
      color: root.dim
      anchors.verticalCenter: parent.verticalCenter
    }
  }

  Picture {
    id: picture
    anchors.right: parent.right
    anchors.rightMargin: root.pad
    y: root.pad
    width: Style.space(64)
    height: width
    url: root.entry.image
    reader: root.reader
    sourceSize: Qt.size(192, 192)
    fillMode: Image.PreserveAspectCrop
    clip: true
    visible: status === Image.Ready
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    onPositionChanged: function(mouse) { root.pointerMoved(root, mouse) }
    onClicked: root.pressed()
  }
}
