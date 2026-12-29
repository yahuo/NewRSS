import QtQuick

// Shows how far a list or page is scrolled. A sibling of the view it marks.
Rectangle {
  property Flickable view: null

  x: view.x + view.width - width - 2
  y: view.y + view.visibleArea.yPosition * view.height
  width: 3
  height: view.visibleArea.heightRatio * view.height
  radius: width / 2
  visible: view.visibleArea.heightRatio < 1
  color: Qt.alpha(theme.foreground, 0.25)
}
