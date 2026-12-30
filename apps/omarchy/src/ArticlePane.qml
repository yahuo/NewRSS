import QtQuick

// The article the backend prepared: its title, where it is from, the video
// or the feed's picture, then text and pictures in the order they came.
Item {
  id: root

  property var article: null
  property var reader: null
  // Whether a video's subtitles are translated, whether the original line is
  // shown above the translated one, and the resolved target language code.
  property bool subtitles: false
  property bool bilingual: false
  property string subtitleLanguage: "zh-Hans"
  // The entry whose video plays in place of its picture, until another article is shown.
  property int playingId: 0
  readonly property bool playing: article !== null && article.video && article.id === playingId
  // The player's own button makes the video fill the screen.
  readonly property bool full: player.item !== null && player.item.isFullScreen
  // What the window was before that.
  property int windowed: Window.Windowed
  // The title or body block that currently owns a text selection.
  property TextEdit selectionOwner: null
  readonly property color dim: Qt.darker(theme.foreground, 1.4)
  // On Wayland fractional scaling, Screen.devicePixelRatio reports the integer
  // output scale while Window.devicePixelRatio carries the actual buffer scale.
  readonly property real pixelRatio: root.Window.window && root.Window.window.devicePixelRatio > 0
    ? root.Window.window.devicePixelRatio : 1
  // Smallest logical pixel step that lands on whole physical pixels (e.g. 4 at 1.25x).
  readonly property int pixelStep: {
    for (let step = 1; step <= 12; step++) {
      if (Math.abs(step * pixelRatio - Math.round(step * pixelRatio)) < 0.001) return step
    }
    return 1
  }
  readonly property int margin: 28
  // What rich text has no property for. The line height is a share of the
  // font's own line, which is already a third more than its size.
  readonly property string sheet: "<style>"
    + "p, li, div, blockquote, td, th { line-height: 125%; }"
    + "pre, code { font-family: 'JetBrainsMono Nerd Font'; }"
    + "pre { white-space: pre-wrap; }"
    + "a { color: " + theme.accent + "; }"
    + "</style>"

  signal linkActivated(string url)
  signal playRequested()

  onArticleChanged: {
    clearSelection()
    if (!article || article.id !== playingId) playingId = 0
  }
  // Full screen, the keys are the player's, as they are in a browser.
  onFullChanged: {
    var window = Window.window
    if (full) {
      windowed = window.visibility
      window.visibility = Window.FullScreen
      player.item.forceActiveFocus()
    } else {
      window.visibility = windowed
      reader.forceActiveFocus()
    }
  }

  function mixed(text) {
    return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(
      /[\u2e80-\u9fff\uf900-\ufaff\ufe30-\ufe4f\uff00-\uffef]+/g,
      function(run) { return "<span style=\"font-family:'LXGW WenKai'\">" + run + "</span>" })
  }

  function claimSelection(item) {
    if (selectionOwner && selectionOwner !== item) selectionOwner.deselect()
    selectionOwner = item
  }

  function clearSelection() {
    if (selectionOwner) {
      selectionOwner.deselect()
      selectionOwner = null
    }
  }

  function selectedText() {
    if (!selectionOwner || selectionOwner.selectionStart === selectionOwner.selectionEnd) return ""
    return selectionOwner.selectedText.replace(/\u2029/g, "\n").replace(/\u2028/g, "\n")
  }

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
    // Dragging selects text rather than flicking the page; wheel and touchpad scroll it.
    interactive: false
    contentWidth: width
    contentHeight: column.height + root.margin * 2
    boundsBehavior: Flickable.StopAtBounds

    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: function(event) {
        var delta = event.pixelDelta.y !== 0
          ? event.pixelDelta.y
          : event.angleDelta.y / 120 * Qt.styleHints.wheelScrollLines * 24
        root.scrollBy(-delta)
      }
    }

    MouseArea {
      width: page.width
      height: Math.max(page.height, page.contentHeight)
      z: -1
      onPressed: root.clearSelection()
    }

    Column {
      id: column
      x: Math.round((page.width - width) / 2)
      y: root.margin
      width: Math.min(page.width - root.margin * 2, 760)
      spacing: 14
      visible: root.article !== null

      TextEdit {
        id: titleText
        width: parent.width
        textFormat: TextEdit.RichText
        text: root.article ? root.mixed(root.article.title) : ""
        wrapMode: TextEdit.Wrap
        color: theme.foreground
        selectionColor: Qt.alpha(theme.accent, 0.4)
        selectedTextColor: theme.foreground
        font.family: "JetBrainsMono Nerd Font"
        font.pixelSize: Sizes.display
        font.bold: true
        readOnly: true
        selectByMouse: true
        persistentSelection: true
        activeFocusOnPress: false
        cursorVisible: false
        onSelectionStartChanged: if (selectionStart !== selectionEnd) root.claimSelection(titleText)
        onSelectionEndChanged: if (selectionStart !== selectionEnd) root.claimSelection(titleText)

        TapHandler {
          acceptedButtons: Qt.LeftButton
          onPressedChanged: if (pressed) root.claimSelection(titleText)
        }

        HoverHandler {
          cursorShape: Qt.IBeamCursor
        }
      }

      FontText {
        width: parent.width
        value: root.article ? root.line() : ""
        wrapMode: Text.Wrap
        font.pixelSize: Sizes.body
        color: root.dim
      }

      Rectangle {
        id: frame
        visible: root.article !== null && root.article.video
        x: Math.round((parent.width - width) / 2)
        width: parent.width > 0
          ? Math.max(root.pixelStep, Math.floor(parent.width / root.pixelStep) * root.pixelStep) : 0
        height: width > 0
          ? Math.max(root.pixelStep, Math.round(width * 9 / 16 / root.pixelStep) * root.pixelStep) : 0
        // Avoid a half-pixel sliver of the cover showing beside the snapped player.
        opacity: root.playing ? 0 : 1
        radius: theme.radius
        color: Qt.alpha(theme.foreground, 0.06)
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
          width: 64
          height: width
          radius: width / 2
          color: Qt.alpha(theme.background, 0.8)

          Text {
            anchors.centerIn: parent
            anchors.horizontalCenterOffset: 2
            text: "\uf04b"
            color: theme.foreground
            font.family: "JetBrainsMono Nerd Font"
            font.pixelSize: Sizes.display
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

          TextEdit {
            id: words
            visible: !block.isPicture
            width: parent.width
            textFormat: TextEdit.RichText
            text: block.isPicture ? "" : root.sheet + block.modelData.html
            wrapMode: TextEdit.Wrap
            color: theme.foreground
            selectionColor: Qt.alpha(theme.accent, 0.4)
            selectedTextColor: theme.foreground
            font.family: "JetBrainsMono Nerd Font"
            font.pixelSize: Sizes.heading
            readOnly: true
            selectByMouse: true
            persistentSelection: true
            activeFocusOnPress: false
            cursorVisible: false
            onLinkActivated: function(link) { root.linkActivated(link) }
            onSelectionStartChanged: if (selectionStart !== selectionEnd) root.claimSelection(words)
            onSelectionEndChanged: if (selectionStart !== selectionEnd) root.claimSelection(words)
            Component.onDestruction: if (root.selectionOwner === words) root.selectionOwner = null

            TapHandler {
              acceptedButtons: Qt.LeftButton
              onPressedChanged: if (pressed) root.claimSelection(words)
            }

            HoverHandler {
              cursorShape: words.hoveredLink ? Qt.PointingHandCursor : Qt.IBeamCursor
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
        font.pixelSize: Sizes.subtitle
        color: root.dim
      }
    }
  }

  // The player lies over the video's picture and not in the page, which would
  // take a drag on the player's controls for a scroll.
  Item {
    id: screen
    anchors.fill: parent
    clip: true

    Loader {
      id: player
      // Keep the web view on whole physical pixels so Qt Quick does not resample its texture.
      readonly property point origin: {
        void(root.x); void(root.y); void(root.width); void(root.height)
        if (root.parent) { void(root.parent.x); void(root.parent.y) }
        if (root.Window.window) { void(root.Window.window.width); void(root.Window.window.height) }
        return screen.mapToItem(null, 0, 0)
      }
      function snap(value) { return Math.round(value * root.pixelRatio) / root.pixelRatio }
      parent: root.full ? root.Window.contentItem : screen
      x: root.full ? 0 : snap(origin.x + column.x + frame.x) - origin.x
      y: root.full ? 0 : snap(origin.y + column.y + frame.y - page.contentY) - origin.y
      width: root.full ? parent.width : frame.width
      height: root.full ? parent.height : frame.height
      active: root.playing
      source: "VideoPlayer.qml"
      onLoaded: {
        item.reader = root.reader
        // Turning the translation on or off, or changing how it is shown,
        // loads a playing video again.
        item.subtitles = Qt.binding(function() { return root.subtitles })
        item.bilingual = Qt.binding(function() { return root.bilingual })
        item.subtitleLanguage = Qt.binding(function() { return root.subtitleLanguage })
        item.linkActivated.connect(root.linkActivated)
        item.video = root.article.video_id
      }
    }

    // The wheel scrolls the article over the player too.
    Item {
      x: player.x
      y: player.y
      width: player.width
      height: player.height
      visible: root.playing && !root.full

      WheelHandler {
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        // As far as the page itself goes: a wheel by lines, a touchpad by its own distance.
        onWheel: function(event) {
          var wheel = event.phase === Qt.NoScrollPhase
          root.scrollBy(wheel ? -event.angleDelta.y / 120 * Qt.styleHints.wheelScrollLines * 24 : -event.pixelDelta.y)
        }
      }
    }
  }

  ScrollMark { view: page }
}
