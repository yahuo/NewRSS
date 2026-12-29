import QtQuick
import qs.Commons

// The article the backend prepared: its title, where it is from, the video
// or the feed's picture, then text and pictures in the order they came.
Item {
  id: root

  property var article: null
  property var reader: null
  readonly property color dim: Qt.darker(Color.foreground, 1.4)
  readonly property int margin: Style.space(28)
  // What rich text has no property for. The line height is a share of the
  // font's own line, which is already a third more than its size.
  readonly property string sheet: "<style>"
    + "p, li, div, blockquote, td, th { line-height: 125%; }"
    + "pre, code { font-family: 'JetBrainsMono Nerd Font'; }"
    + "pre { white-space: pre-wrap; }"
    + "a { color: " + Color.accent + "; }"
    + "</style>"

  signal linkActivated(string url)
  signal playRequested()

  function scrollBy(distance) {
    page.contentY = Math.max(0, Math.min(page.contentHeight - page.height, page.contentY + distance))
  }

  function toTop() {
    page.contentY = 0
  }

  function line() {
    var parts = [root.article.feed]
    if (root.article.author) parts.push(root.article.author)
    if (root.article.time) parts.push(Qt.formatDateTime(new Date(root.article.time * 1000), "yyyy-MM-dd HH:mm"))
    return parts.join(" · ")
  }

  Flickable {
    id: page
    anchors.fill: parent
    clip: true
    contentWidth: width
    contentHeight: column.height + root.margin * 2
    boundsBehavior: Flickable.StopAtBounds

    Column {
      id: column
      x: Math.round((page.width - width) / 2)
      y: root.margin
      width: Math.min(page.width - root.margin * 2, Style.space(760))
      spacing: Style.space(14)
      visible: root.article !== null

      FontText {
        width: parent.width
        value: root.article ? root.article.title : ""
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.display
        font.bold: true
      }

      FontText {
        width: parent.width
        value: root.article ? root.line() : ""
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.body
        color: root.dim
      }

      Rectangle {
        visible: root.article !== null && root.article.video
        width: parent.width
        height: Math.round(width * 9 / 16)
        radius: Style.cornerRadius
        color: Util.alpha(Color.foreground, 0.06)
        clip: true

        Picture {
          anchors.fill: parent
          url: parent.visible ? root.article.image : ""
          reader: root.reader
          sourceSize.width: 1600
          fillMode: Image.PreserveAspectCrop
        }

        Rectangle {
          anchors.centerIn: parent
          width: Style.space(64)
          height: width
          radius: width / 2
          color: Util.alpha(Color.background, 0.8)

          Text {
            anchors.centerIn: parent
            anchors.horizontalCenterOffset: Style.space(2)
            text: "\uf04b"
            color: Color.foreground
            font.family: "JetBrainsMono Nerd Font"
            font.pixelSize: Style.font.display
          }
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: root.playRequested()
        }
      }

      Picture {
        id: lead
        url: root.article && !root.article.video ? root.article.image : ""
        reader: root.reader
        sourceSize.width: 1600
        visible: status === Image.Ready
        width: Math.min(parent.width, implicitWidth)
        height: implicitWidth > 0 ? Math.round(width * implicitHeight / implicitWidth) : 0
      }

      Repeater {
        model: root.article ? root.article.blocks : []

        delegate: Item {
          id: block
          required property var modelData
          readonly property bool isPicture: modelData.type === "image"

          width: column.width
          height: isPicture ? picture.height : words.height
          visible: !isPicture || picture.status === Image.Ready

          Text {
            id: words
            visible: !block.isPicture
            width: parent.width
            textFormat: Text.RichText
            text: block.isPicture ? "" : root.sheet + block.modelData.html
            wrapMode: Text.Wrap
            color: Color.foreground
            font.family: "JetBrainsMono Nerd Font"
            font.pixelSize: Style.font.heading
            onLinkActivated: function(link) { root.linkActivated(link) }

            HoverHandler {
              cursorShape: words.hoveredLink ? Qt.PointingHandCursor : Qt.ArrowCursor
            }
          }

          Picture {
            id: picture
            url: block.isPicture ? block.modelData.url : ""
            reader: root.reader
            sourceSize.width: 1600
            width: Math.min(parent.width, implicitWidth)
            height: implicitWidth > 0 ? Math.round(width * implicitHeight / implicitWidth) : 0
          }
        }
      }

      FontText {
        visible: root.article !== null && root.article.blocks.length === 0 && root.article.url !== ""
        width: parent.width
        value: "这里只有标题，按 Enter 打开原文。"
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.subtitle
        color: root.dim
      }
    }
  }

  ScrollMark { view: page }
}
