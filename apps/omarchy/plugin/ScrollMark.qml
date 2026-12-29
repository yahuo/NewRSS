import QtQuick
import qs.Commons

// Shows how far a list or page is scrolled. A sibling of the view it marks.
Rectangle {
  property Flickable view: null

  x: view.x + view.width - width - 2
  y: view.y + view.visibleArea.yPosition * view.height
  width: 3
  height: view.visibleArea.heightRatio * view.height
  radius: width / 2
  visible: view.visibleArea.heightRatio < 1
  color: Util.alpha(Color.foreground, 0.25)
}
