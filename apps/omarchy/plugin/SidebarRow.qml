import QtQuick
import qs.Ui
import qs.Commons

// One line of the sidebar: everything, the starred list, a folder or a feed.
// `row` is { kind, title, count, icon, error, nested }.
CursorSurface {
  id: root

  property var row: ({})
  readonly property string glyph: row.kind === "all" ? "\uf01c"
    : row.kind === "starred" ? "\uf005"
    : row.kind === "folder" ? "\uf07b"
    : "\uf09e"

  signal pressed()
  signal pointerMoved(var item, var mouse)

  height: Style.spacing.controlHeight

  Item {
    id: mark
    x: Style.space(8) + (root.row.nested ? Style.space(14) : 0)
    width: Style.space(16)
    height: width
    anchors.verticalCenter: parent.verticalCenter

    Image {
      id: logo
      anchors.fill: parent
      source: root.row.icon ? "file://" + encodeURI(root.row.icon) : ""
      sourceSize: Qt.size(64, 64)
      fillMode: Image.PreserveAspectFit
      visible: status === Image.Ready
    }

    Text {
      anchors.centerIn: parent
      visible: !logo.visible
      text: root.glyph
      color: root.row.kind === "starred" ? Color.accent : Qt.darker(Color.foreground, 1.4)
      font.family: "JetBrainsMono Nerd Font"
      font.pixelSize: Style.font.body
    }
  }

  FontText {
    anchors.left: mark.right
    anchors.leftMargin: Style.space(8)
    anchors.right: tail.left
    anchors.rightMargin: Style.space(6)
    anchors.verticalCenter: parent.verticalCenter
    height: implicitHeight
    value: root.row.title || ""
    font.pixelSize: Style.font.subtitle
    font.bold: root.row.kind === "folder"
  }

  Row {
    id: tail
    anchors.right: parent.right
    anchors.rightMargin: Style.space(10)
    anchors.verticalCenter: parent.verticalCenter
    spacing: Style.space(6)

    Text {
      visible: !!root.row.error
      text: "\uf071"
      color: Color.urgent
      font.family: "JetBrainsMono Nerd Font"
      font.pixelSize: Style.font.bodySmall
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      visible: root.row.count > 0
      text: root.row.count
      color: Qt.darker(Color.foreground, 1.4)
      font.family: "JetBrainsMono Nerd Font"
      font.pixelSize: Style.font.bodySmall
      anchors.verticalCenter: parent.verticalCenter
    }
  }

  MouseArea {
    anchors.fill: parent
    hoverEnabled: true
    onPositionChanged: function(mouse) { root.pointerMoved(root, mouse) }
    onClicked: root.pressed()
  }
}
