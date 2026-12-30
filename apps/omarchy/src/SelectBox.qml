import QtQuick

// A single-line dropdown selector rendered in the reader's style.
// Collapsed: one line with the current label and a chevron.
// Expanded: floating list rendered in `overlay` so it is never clipped by its
// settings page, with keyboard navigation (↑/↓, j/k, Enter, Esc) and mouse support.
Item {
  id: root

  // [{ code: string, label: string }]
  property var options: []
  property string currentCode: ""
  // Full-window overlay inside the settings modal so the popup is never clipped.
  property Item overlay: null
  property Item prevItem: null
  property Item nextItem: null
  property bool expanded: false
  property int cursor: 0

  signal selected(string code)

  readonly property string latin: "JetBrainsMono Nerd Font"
  readonly property color dim: Qt.darker(theme.foreground, 1.4)
  readonly property string currentLabel: {
    for (var i = 0; i < options.length; i++) {
      if (options[i].code === currentCode) return options[i].label
    }
    return options.length > 0 ? options[0].label : ""
  }

  implicitHeight: Sizes.row + 6
  height: implicitHeight

  function indexOfCode(code) {
    for (var i = 0; i < options.length; i++) {
      if (options[i].code === code) return i
    }
    return 0
  }

  function open() {
    if (options.length === 0) return
    cursor = indexOfCode(currentCode)
    expanded = true
    popupList.positionViewAtIndex(cursor, ListView.Contain)
    Qt.callLater(function() {
      if (expanded) popupList.positionViewAtIndex(cursor, ListView.Contain)
    })
  }

  function close() {
    expanded = false
  }

  function toggle() {
    if (expanded) close()
    else open()
  }

  function move(delta) {
    if (options.length === 0) return
    cursor = Math.max(0, Math.min(options.length - 1, cursor + delta))
    popupList.positionViewAtIndex(cursor, ListView.Contain)
  }

  function confirm(index) {
    if (index < 0 || index >= options.length) return
    var code = options[index].code
    close()
    if (code !== currentCode) selected(code)
  }

  onVisibleChanged: if (!visible) close()
  onFocusChanged: if (!focus && expanded) close()
  onOptionsChanged: {
    if (cursor >= options.length) cursor = Math.max(0, options.length - 1)
  }

  Keys.onPressed: function(event) {
    if (expanded) {
      event.accepted = true
      switch (event.key) {
      case Qt.Key_Escape: close(); return
      case Qt.Key_Down: move(1); return
      case Qt.Key_Up: move(-1); return
      case Qt.Key_Return:
      case Qt.Key_Enter: confirm(cursor); return
      case Qt.Key_Tab:
      case Qt.Key_Backtab: return
      }
      if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
      if (event.text === "j") move(1)
      else if (event.text === "k") move(-1)
      return
    }
    switch (event.key) {
    case Qt.Key_Return:
    case Qt.Key_Enter:
    case Qt.Key_Space:
      open()
      event.accepted = true
      return
    case Qt.Key_Down:
      if (nextItem) nextItem.forceActiveFocus()
      event.accepted = true
      return
    case Qt.Key_Up:
      if (prevItem) prevItem.forceActiveFocus()
      event.accepted = true
      return
    case Qt.Key_Tab:
      if (nextItem) { nextItem.forceActiveFocus(); event.accepted = true }
      return
    case Qt.Key_Backtab:
      if (prevItem) { prevItem.forceActiveFocus(); event.accepted = true }
      return
    }
    if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
    if (event.text === "j") {
      if (nextItem) nextItem.forceActiveFocus()
      event.accepted = true
    } else if (event.text === "k") {
      if (prevItem) prevItem.forceActiveFocus()
      event.accepted = true
    }
  }

  Rectangle {
    id: trigger
    anchors.fill: parent
    radius: theme.radius
    color: triggerMouse.containsMouse ? Qt.alpha(theme.foreground, 0.05) : "transparent"
    border.width: 1
    border.color: (root.activeFocus || root.expanded) ? theme.accent : Qt.alpha(theme.foreground, 0.25)

    FontText {
      anchors.left: parent.left
      anchors.leftMargin: 11
      anchors.right: chevron.left
      anchors.rightMargin: 8
      anchors.verticalCenter: parent.verticalCenter
      height: implicitHeight
      value: root.currentLabel
      font.pixelSize: Sizes.subtitle
    }

    Text {
      id: chevron
      anchors.right: parent.right
      anchors.rightMargin: 11
      anchors.verticalCenter: parent.verticalCenter
      text: root.expanded ? "\uf077" : "\uf078"
      color: (root.activeFocus || root.expanded) ? theme.accent : root.dim
      font.family: root.latin
      font.pixelSize: Sizes.bodySmall
    }

    MouseArea {
      id: triggerMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        root.forceActiveFocus()
        root.toggle()
      }
    }
  }

  Item {
    id: popupLayer
    parent: root.overlay ? root.overlay : root
    width: parent ? parent.width : 0
    height: parent ? parent.height : 0
    visible: root.expanded
    z: 10

    readonly property point origin: {
      if (!root.expanded || !root.overlay) return Qt.point(0, 0)
      void(root.x); void(root.y); void(root.width); void(root.height)
      void(root.overlay.width); void(root.overlay.height)
      return root.mapToItem(root.overlay, 0, 0)
    }

    // Any click outside the popup list closes the dropdown without dismissing settings.
    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.AllButtons
      onClicked: root.close()
      onWheel: function(wheel) {}
    }

    Rectangle {
      id: popupBox
      readonly property int itemStep: Sizes.row + popupList.spacing
      readonly property int naturalHeight: popupList.count > 0
        ? popupList.count * itemStep - popupList.spacing + 2
        : 0
      readonly property real spaceBelow: root.overlay
        ? Math.max(Sizes.row + 2, root.overlay.height - (popupLayer.origin.y + root.height + 4) - 12)
        : naturalHeight
      readonly property real spaceAbove: root.overlay
        ? Math.max(Sizes.row + 2, popupLayer.origin.y - 4 - 12)
        : naturalHeight
      readonly property bool openBelow: spaceBelow >= Math.min(naturalHeight, 5 * Sizes.row + 6) || spaceBelow >= spaceAbove
      readonly property int maxHeight: Math.floor(openBelow ? spaceBelow : spaceAbove)

      x: root.overlay ? popupLayer.origin.x : 0
      y: root.overlay
        ? (openBelow ? popupLayer.origin.y + root.height + 4 : popupLayer.origin.y - 4 - height)
        : root.height + 4
      width: root.width
      height: Math.min(naturalHeight, maxHeight)
      radius: theme.radius
      color: theme.background
      border.width: 1
      border.color: theme.accent

      MouseArea {
        anchors.fill: parent
      }

      ListView {
        id: popupList
        x: 1
        y: 1
        width: parent.width - (popupScroll.visible ? 10 : 2)
        height: Math.max(0, parent.height - 2)
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        spacing: 1
        model: root.options
        currentIndex: root.cursor

        delegate: RowSurface {
          id: option
          required property int index
          required property var modelData
          readonly property bool isCurrent: option.modelData.code === root.currentCode

          width: popupList.width
          height: Sizes.row
          hasCursor: index === root.cursor
          current: isCurrent

          FontText {
            anchors.left: parent.left
            anchors.leftMargin: 10
            anchors.right: checkMark.visible ? checkMark.left : parent.right
            anchors.rightMargin: checkMark.visible ? 8 : 10
            anchors.verticalCenter: parent.verticalCenter
            height: implicitHeight
            value: option.modelData.label
            font.pixelSize: Sizes.subtitle
          }

          Text {
            id: checkMark
            anchors.right: parent.right
            anchors.rightMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            visible: option.isCurrent
            text: "\uf00c"
            color: theme.accent
            font.family: root.latin
            font.pixelSize: Sizes.bodySmall
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: {
              root.forceActiveFocus()
              root.confirm(option.index)
            }
          }
        }
      }

      ScrollMark {
        id: popupScroll
        view: popupList
        x: parent.width - width - 3
      }
    }
  }
}
