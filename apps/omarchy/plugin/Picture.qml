import QtQuick

// A picture from the web. The shell draws WebP and AVIF only where Qt's extra
// image formats are installed, so a picture that fails is asked for once more
// from the backend, which converts it.
Image {
  id: root

  property string url: ""
  // The panel: convertPicture(url) answers with pictureReady(url, file).
  property var reader: null
  property bool converted: false

  asynchronous: true
  source: url
  onUrlChanged: {
    converted = false
    source = url
  }
  onStatusChanged: {
    if (status !== Image.Error || converted || !reader || url === "") return
    converted = true
    reader.convertPicture(url)
  }

  Connections {
    target: root.reader
    function onPictureReady(url, file) {
      if (url === root.url && root.converted) root.source = file
    }
  }
}
