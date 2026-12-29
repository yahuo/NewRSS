import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons

// The NewRSS reader: subscriptions on the left, the entries of what is chosen
// there in the middle, the article on the right. A Python process next to
// this file keeps the data and does the fetching; the panel draws what it is
// told and has one cursor, moved by the keys and by the pointer alike.
Item {
  id: root

  // Set by the shell once the panel is loaded.
  property var shell: null
  property var manifest: null
  property bool closingFromHost: false

  readonly property string panelId: "newrss.reader"
  readonly property string latin: "JetBrainsMono Nerd Font"
  readonly property color dim: Qt.darker(Color.foreground, 1.4)
  readonly property color rule: Util.alpha(Color.foreground, 0.12)
  readonly property int headHeight: Style.space(42)
  readonly property string backendPath: decodeURIComponent(Qt.resolvedUrl("backend/main.py").toString().replace(/^file:\/\//, ""))

  // What the backend last told.
  property int starredCount: 0
  property string server: ""
  property string syncError: ""
  property bool refreshing: false

  // What is shown.
  property var rows: []
  property string rowsText: ""
  property var scope: ({ kind: "all" })
  property bool unreadOnly: true
  property string listKey: ""         // the scope and filter the list was loaded for
  property var article: null
  property int shown: 0               // id of the entry in the article pane
  property bool shownStarred: false
  property real now: Date.now() / 1000

  // Where the keys go: 0 the sidebar, 1 the list, 2 the article.
  property int pane: 0
  property int sidebarCursor: 0
  property int listCursor: -1

  property string notice: ""
  property bool noticeIsError: false
  property var prompt: null           // { title, field, done }
  property bool settingsOpen: false
  readonly property bool modal: prompt !== null || settingsOpen
  property bool viaReturn: false

  readonly property var shortcuts: [
    { title: "通用", keys: [
      ["h / l", "换到左边 / 右边一栏"], ["Tab", "下一栏"], ["j / k", "上下移动"], ["r", "刷新"],
      ["a", "添加订阅"], [",", "设置"], ["Esc", "关闭"]] },
    { title: "订阅", keys: [
      ["Enter", "看它的文章"], ["R", "重命名"], ["f", "移到文件夹"], ["x", "退订"], ["e", "导出 OPML"]] },
    { title: "文章列表", keys: [
      ["Enter", "阅读"], ["m", "已读 / 未读"], ["A", "全部标为已读"], ["u", "只看未读 / 看全部"],
      ["s", "收藏 / 取消收藏"], ["o", "打开原文"], ["v", "播放视频"]] },
    { title: "文章", keys: [
      ["j / k", "滚动"], ["空格", "翻页"], ["Enter", "打开原文 / 播放视频"], ["s", "收藏 / 取消收藏"],
      ["y", "复制链接"], ["h", "回到列表"]] }
  ]

  property int lastRequest: 0
  property var waiting: ({})

  signal pictureReady(string url, string file)

  // MARK: The shell's side

  function open(payloadJson) {
    closingFromHost = false
    window.visible = true
    Qt.callLater(function() { keys.forceActiveFocus() })
  }

  function close() {
    closingFromHost = true
    window.visible = false
    closingFromHost = false
  }

  function requestClose() {
    if (shell && typeof shell.hide === "function") shell.hide(panelId)
    else window.visible = false
  }

  // MARK: The backend

  function ask(command, values, done, failed) {
    if (!backend.running) return
    lastRequest += 1
    var request = { id: lastRequest, cmd: command }
    for (var name in values) request[name] = values[name]
    waiting[lastRequest] = { done: done, failed: failed }
    backend.write(JSON.stringify(request) + "\n")
  }

  function received(line) {
    var message
    try { message = JSON.parse(line) } catch (error) { return }
    if (message.event === "changed") { reload(); return }
    if (message.event === "refreshing") { refreshing = message.value; return }
    if (message.event === "notice") { say(message.text, true); return }
    var asked = waiting[message.id]
    if (!asked) return
    delete waiting[message.id]
    if (message.ok) {
      if (asked.done) asked.done(message)
    } else if (asked.failed) {
      asked.failed(message.error)
    } else {
      say(message.error, true)
    }
  }

  function say(text, isError) {
    notice = text
    noticeIsError = !!isError
    noticeTimer.restart()
  }

  function convertPicture(url) {
    ask("picture", { url: url }, function(reply) {
      pictureReady(url, "file://" + encodeURI(reply.path))
    }, function() {})
  }

  // MARK: Subscriptions

  function reload() {
    loadState()
    loadEntries()
  }

  function loadState() {
    ask("state", {}, function(reply) {
      var error = reply.sync_error || ""
      if (error && error !== syncError) say(error, true)
      syncError = error
      starredCount = reply.starred
      server = reply.server || ""
      showFeeds(reply.feeds)
    })
  }

  function keyOf(row) {
    return row.kind + ":" + (row.value === undefined ? "" : row.value)
  }

  function indexOfRow(key) {
    for (var i = 0; i < rows.length; i++) {
      if (keyOf(rows[i]) === key) return i
    }
    return -1
  }

  function feedRow(feed, nested) {
    return {
      kind: "feed", value: feed.id, title: feed.title, count: feed.unread, icon: feed.icon,
      error: feed.error || "", nested: nested, folder: feed.folder || ""
    }
  }

  function showFeeds(feeds) {
    var folders = {}, names = [], loose = [], total = 0, i, f
    for (i = 0; i < feeds.length; i++) {
      var feed = feeds[i]
      total += feed.unread
      if (!feed.folder) { loose.push(feed); continue }
      if (!folders[feed.folder]) { folders[feed.folder] = []; names.push(feed.folder) }
      folders[feed.folder].push(feed)
    }
    names.sort(function(a, b) { return a.localeCompare(b) })
    var list = [
      { kind: "all", title: "全部", count: total },
      { kind: "starred", title: "收藏", count: starredCount }
    ]
    for (var n = 0; n < names.length; n++) {
      var inside = folders[names[n]], unread = 0
      for (f = 0; f < inside.length; f++) unread += inside[f].unread
      list.push({ kind: "folder", value: names[n], title: names[n], count: unread })
      for (f = 0; f < inside.length; f++) list.push(feedRow(inside[f], true))
    }
    for (i = 0; i < loose.length; i++) list.push(feedRow(loose[i], false))

    var text = JSON.stringify(list)
    if (text === rowsText) return
    var cursor = rows[sidebarCursor] ? keyOf(rows[sidebarCursor]) : keyOf(scope)
    var y = sidebar.contentY
    rowsText = text
    rows = list
    sidebar.contentY = y
    pointerGate.reset()
    if (indexOfRow(keyOf(scope)) < 0) {
      // What was shown is gone.
      scope = { kind: "all" }
      loadEntries()
    }
    var at = indexOfRow(cursor)
    sidebarCursor = at < 0 ? indexOfRow(keyOf(scope)) : at
  }

  function choose(index) {
    if (index < 0 || index >= rows.length) return
    sidebarCursor = index
    sidebar.positionViewAtIndex(index, ListView.Contain)
    var row = rows[index]
    if (keyOf(row) === keyOf(scope)) return
    scope = { kind: row.kind, value: row.value }
    article = null
    shown = 0
    loadEntries()
  }

  function scopeTitle() {
    var at = indexOfRow(keyOf(scope))
    return at < 0 ? "" : rows[at].title
  }

  function managed(kind) {
    var row = rows[sidebarCursor]
    return pane === 0 && row && (row.kind === "feed" || row.kind === kind) ? row : null
  }

  function add() {
    askFor("添加订阅：网址、YouTube 频道或 OPML 地址", "", function(text) {
      if (!text.trim()) return
      say("正在添加…")
      ask("add", { input: text, folder: scope.kind === "folder" ? scope.value : "" }, function(reply) {
        say(reply.added ? "已添加 " + reply.added + " 个订阅" : "已添加")
        reload()
      })
    })
  }

  function rename() {
    var row = managed("folder")
    if (!row) return
    if (row.kind === "feed") {
      askFor("重命名订阅", row.title, function(text) { ask("rename", { feed: row.value, title: text }, reload) })
      return
    }
    askFor("重命名文件夹", row.title, function(text) {
      var name = text.trim()
      if (!name) return
      ask("rename_folder", { folder: row.value, name: name }, function() {
        if (scope.kind === "folder" && scope.value === row.value) scope = { kind: "folder", value: name }
        reload()
      })
    })
  }

  function moveToFolder() {
    var row = managed("feed")
    if (!row) return
    askFor("移到文件夹（留空则移出文件夹）", row.folder, function(text) {
      ask("move", { feed: row.value, folder: text }, reload)
    })
  }

  function unsubscribe() {
    var row = managed("feed")
    if (!row) return
    confirm("取消订阅「" + row.title + "」？", function() { ask("delete", { feed: row.value }, reload) })
  }

  // MARK: Entries

  function loadEntries() {
    var key = keyOf(scope) + (unreadOnly ? "?" : "")
    var keep = []
    // Entries read here stay in an unread-only list until another is chosen.
    if (unreadOnly && key === listKey) {
      for (var i = 0; i < entryModel.count; i++) keep.push(entryModel.get(i).eid)
    }
    ask("entries", { scope: scope, unread: unreadOnly, keep: keep }, function(reply) { showEntries(reply.entries, key) })
  }

  function showEntries(list, key) {
    var same = key === listKey
    var cursorId = same && listCursor >= 0 && listCursor < entryModel.count ? entryModel.get(listCursor).eid : 0
    var before = listCursor, y = entryList.contentY, at = -1
    listKey = key
    entryModel.clear()
    for (var i = 0; i < list.length; i++) {
      var entry = list[i]
      if (entry.id === cursorId) at = i
      entryModel.append({
        eid: entry.id, feed: entry.feed || "", title: entry.title || "", summary: entry.summary || "",
        image: entry.image || "", video: !!entry.video, time: entry.time || 0, read: !!entry.read,
        starred: !!entry.starred
      })
    }
    pointerGate.reset()
    var reading = indexOfEntry(shown)
    if (reading >= 0) shownStarred = entryModel.get(reading).starred
    if (!same) {
      listCursor = -1
      entryList.contentY = 0
      return
    }
    // Entries that arrived above the cursor must not move it on the screen.
    listCursor = at >= 0 ? at : Math.min(before, entryModel.count - 1)
    var bottom = Math.max(0, entryModel.count * entryList.rowHeight - entryList.height)
    entryList.contentY = Math.max(0, Math.min(bottom, y + (at >= 0 ? (at - before) * entryList.rowHeight : 0)))
  }

  function indexOfEntry(id) {
    for (var i = 0; i < entryModel.count; i++) {
      if (entryModel.get(i).eid === id) return i
    }
    return -1
  }

  function showEntry(index) {
    if (index < 0 || index >= entryModel.count) return
    listCursor = index
    entryList.positionViewAtIndex(index, ListView.Contain)
    var entry = entryModel.get(index)
    var id = entry.eid
    if (id !== shown) {
      shown = id
      ask("article", { entry: id }, function(reply) {
        if (reply.article.id !== shown) return
        article = reply.article
        shownStarred = reply.article.starred
        articlePane.toTop()
      })
    }
    if (!entry.read && id > 0) {
      entryModel.setProperty(index, "read", true)
      ask("read", { entry: id, read: true }, loadState)
    }
  }

  // The entry the keys act on: the one under the cursor, or the one being read.
  function target() {
    return pane === 2 || listCursor < 0 || listCursor >= entryModel.count ? shown : entryModel.get(listCursor).eid
  }

  function toggleRead() {
    if (listCursor < 0 || listCursor >= entryModel.count) return
    var entry = entryModel.get(listCursor)
    var id = entry.eid, read = !entry.read
    if (id <= 0) return
    entryModel.setProperty(listCursor, "read", read)
    ask("read", { entry: id, read: read }, loadState)
  }

  function markAllRead() {
    if (scope.kind === "starred") return
    confirm("把「" + scopeTitle() + "」里的文章全部标为已读？", function() { ask("read_all", { scope: scope }, reload) })
  }

  // 收藏 is the Read Later of the NewRSS server: starring an entry saves its
  // article there, taking the star off deletes it there for every device.
  function toggleStar(id) {
    if (!id) return
    var index = indexOfEntry(id)
    if (!(index >= 0 ? entryModel.get(index).starred : shownStarred)) {
      ask("star", { entry: id, starred: true }, function() {
        say("正在存入 Read Later…")
        reload()
      }, function(error) {
        say(error, true)
        if (!server) openSettings()
      })
      return
    }
    confirm("从 Read Later 里删除这篇文章？", function() {
      ask("star", { entry: id, starred: false }, function() {
        say("已从 Read Later 删除")
        if (id < 0 && id === shown) {
          // It was read from there.
          article = null
          shown = 0
          if (pane === 2) pane = 1
        }
        reload()
      })
    })
  }

  function openOriginal(id) {
    if (id) ask("open", { entry: id })
  }

  function play(id) {
    if (id) ask("open", { entry: id, video: true })
  }

  function copyLink() {
    if (!article || !article.url) return
    Quickshell.execDetached(["wl-copy", "--", article.url])
    say("已复制链接")
  }

  function ago(time, from) {
    if (!time) return ""
    var seconds = from - time
    if (seconds < 3600) return Math.max(1, Math.floor(seconds / 60)) + " 分钟前"
    if (seconds < 86400) return Math.floor(seconds / 3600) + " 小时前"
    if (seconds < 86400 * 7) return Math.floor(seconds / 86400) + " 天前"
    var date = new Date(time * 1000)
    return Qt.formatDate(date, date.getFullYear() === new Date(from * 1000).getFullYear() ? "M月d日" : "yyyy年M月d日")
  }

  // MARK: Prompts

  function askFor(title, text, done) {
    prompt = { title: title, field: true, done: done }
    field.text = text
    field.forceActiveFocus()
    field.selectAll()
  }

  function confirm(title, done) {
    prompt = { title: title, field: false, done: done }
  }

  function answer(text) {
    var done = prompt.done
    cancel()
    done(text)
  }

  function cancel() {
    prompt = null
    keys.forceActiveFocus()
  }

  // MARK: Settings

  function openSettings() {
    if (prompt) return
    settingsOpen = true
    serverField.text = server
    serverField.forceActiveFocus()
    serverField.selectAll()
  }

  function closeSettings() {
    settingsOpen = false
    keys.forceActiveFocus()
  }

  function saveServer(text) {
    ask("server", { url: text }, function(reply) {
      server = reply.url
      serverField.text = reply.url
      say(reply.url ? "已保存，正在读取 Read Later…" : "已清除服务器地址")
    })
  }

  // MARK: Keys and pointer

  function toPane(next) {
    next = Math.max(0, Math.min(2, next))
    if (next === 2 && !article) return
    if (next === 1 && listCursor < 0) showEntry(0)
    pane = next
    pointerGate.reset()
  }

  function move(dx, dy) {
    if (modal) return
    pointerGate.reset()
    if (dx !== 0) toPane(pane + dx)
    else if (pane === 0) choose(Math.max(0, Math.min(rows.length - 1, sidebarCursor + dy)))
    else if (pane === 1) showEntry(Math.max(0, Math.min(entryModel.count - 1, listCursor + dy)))
    else articlePane.scrollBy(dy * Style.space(80))
  }

  function activate(enter) {
    if (prompt) {
      if (enter) answer("")
      return
    }
    if (pane === 0) toPane(1)
    else if (!enter) articlePane.scrollBy(articlePane.height * 0.85)
    else if (pane === 1 && target() !== shown) showEntry(listCursor)
    else if (pane === 1) toPane(2)
    else if (article && article.video) play(shown)
    else openOriginal(shown)
  }

  function key(text) {
    if (modal) return
    if (text === "r") ask("refresh", {})
    else if (text === "a") add()
    else if (text === "u") { unreadOnly = !unreadOnly; loadEntries() }
    else if (text === "m") toggleRead()
    else if (text === "A") markAllRead()
    else if (text === "s") toggleStar(target())
    else if (text === "y") copyLink()
    else if (text === "o") openOriginal(target())
    else if (text === "v") play(target())
    else if (text === ",") openSettings()
    else if (text === "R") rename()
    else if (text === "f") moveToFolder()
    else if (text === "e") ask("export", {}, function(reply) { say("已导出到 " + reply.path) })
  }

  function pointerAt(where, index, item, mouse) {
    if (modal || !pointerGate.moved(item, mouse)) return
    pane = where
    if (where === 0) sidebarCursor = index
    else if (where === 1) listCursor = index
  }

  FontLoader { source: Qt.resolvedUrl("fonts/LXGWWenKai-Regular.ttf") }
  FontLoader { source: Qt.resolvedUrl("fonts/LXGWWenKai-Medium.ttf") }

  ListModel { id: entryModel }

  PointerMoveGate {
    id: pointerGate
    referenceItem: content
  }

  Timer {
    id: noticeTimer
    interval: 6000
    onTriggered: root.notice = ""
  }

  // Feeds are fetched while the panel is open: when it opens, then every quarter of an hour.
  Timer {
    interval: 900000
    repeat: true
    running: window.visible
    onTriggered: root.ask("refresh", { older_than: 900 })
  }

  Timer {
    interval: 60000
    repeat: true
    running: window.visible
    onTriggered: root.now = Date.now() / 1000
  }

  Process {
    id: backend
    // -B: bytecode written next to the sources would make the shell reload the plugin.
    command: ["python3", "-B", root.backendPath]
    running: window.visible
    stdinEnabled: true
    stdout: SplitParser {
      onRead: function(line) { root.received(line) }
    }
    onStarted: {
      root.waiting = ({})
      root.reload()
      root.ask("refresh", { older_than: 900 })
    }
  }

  FloatingWindow {
    id: window
    visible: false
    title: "NewRSS"
    color: Color.background
    implicitWidth: 1280
    implicitHeight: 800
    minimumSize: Qt.size(900, 560)

    onVisibleChanged: {
      if (!visible && !root.closingFromHost && root.shell && typeof root.shell.hide === "function") root.shell.hide(root.panelId)
    }

    FocusScope {
      anchors.fill: parent
      focus: true
      Keys.priority: Keys.AfterItem
      Keys.onPressed: function(event) {
        if (event.key !== Qt.Key_PageDown && event.key !== Qt.Key_PageUp) return
        articlePane.scrollBy(articlePane.height * (event.key === Qt.Key_PageDown ? 0.85 : -0.85))
        event.accepted = true
      }

      PanelKeyCatcher {
        id: keys
        anchors.fill: parent
        blocked: root.settingsOpen || (root.prompt !== null && root.prompt.field)
        onMoveRequested: function(dx, dy) { root.move(dx, dy) }
        onReturnRequested: root.viaReturn = true
        onActivateRequested: {
          var enter = root.viaReturn
          root.viaReturn = false
          root.activate(enter)
        }
        onCloseRequested: root.prompt ? root.cancel() : root.requestClose()
        onDeleteRequested: if (!root.modal) root.unsubscribe()
        onTabRequested: function(direction) { if (!root.modal) root.toPane((root.pane + direction + 3) % 3) }
        onTextKey: function(text) { root.key(text) }

        Item {
          id: content
          anchors.fill: parent

          // MARK: Sidebar

          Item {
            id: sidebarPane
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: Style.space(250)

            Text {
              x: Style.space(16)
              height: root.headHeight
              verticalAlignment: Text.AlignVCenter
              text: "NewRSS"
              color: Color.foreground
              font.family: root.latin
              font.pixelSize: Style.font.heading
              font.bold: true
            }

            Row {
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              height: root.headHeight
              spacing: Style.space(2)

              Button {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\uf021"
                iconSpinning: root.refreshing
                fontFamily: root.latin
                onClicked: root.ask("refresh", {})
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\uf067"
                fontFamily: root.latin
                onClicked: root.add()
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\uf013"
                fontFamily: root.latin
                foreground: root.syncError ? Color.urgent : Color.foreground
                onClicked: root.openSettings()
              }
            }

            ListView {
              id: sidebar
              anchors.fill: parent
              anchors.topMargin: root.headHeight
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              anchors.bottomMargin: Style.space(8)
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              spacing: Style.space(1)
              model: root.rows

              delegate: SidebarRow {
                required property int index
                required property var modelData

                width: sidebar.width
                row: modelData
                hasCursor: root.pane === 0 && index === root.sidebarCursor
                current: root.keyOf(modelData) === root.keyOf(root.scope)
                onPressed: {
                  root.pane = 0
                  root.choose(index)
                }
                onPointerMoved: function(item, mouse) { root.pointerAt(0, index, item, mouse) }
              }
            }

            ScrollMark { view: sidebar }
          }

          Rectangle {
            id: sidebarRule
            anchors.left: sidebarPane.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 1
            color: root.rule
          }

          // MARK: List

          Item {
            id: listPane
            anchors.left: sidebarRule.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: Style.space(370)

            FontText {
              anchors.left: parent.left
              anchors.leftMargin: Style.space(16)
              anchors.right: listTools.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: listTools.verticalCenter
              value: root.scopeTitle()
              font.pixelSize: Style.font.title
              font.bold: true
            }

            Row {
              id: listTools
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              height: root.headHeight
              spacing: Style.space(2)

              Button {
                anchors.verticalCenter: parent.verticalCenter
                visible: root.scope.kind !== "starred"
                text: root.unreadOnly ? "未读" : "全部"
                fontFamily: "LXGW WenKai"
                onClicked: root.key("u")
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                visible: root.scope.kind !== "starred"
                iconText: "\uf00c"
                fontFamily: root.latin
                onClicked: root.markAllRead()
              }
            }

            ListView {
              id: entryList
              readonly property int rowHeight: probe.height + spacing

              anchors.fill: parent
              anchors.topMargin: root.headHeight
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              anchors.bottomMargin: Style.space(8)
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              spacing: Style.space(1)
              model: entryModel

              delegate: EntryRow {
                required property int index
                required property var model

                width: entryList.width
                entry: model
                reader: root
                when: root.ago(model.time, root.now)
                hasCursor: root.pane === 1 && index === root.listCursor
                current: model.eid === root.shown
                onPressed: {
                  root.pane = 1
                  root.showEntry(index)
                }
                onPointerMoved: function(item, mouse) { root.pointerAt(1, index, item, mouse) }
              }
            }

            // Every row is as high as this one, which is never shown.
            EntryRow {
              id: probe
              visible: false
              entry: ({ read: true, starred: false, video: false, title: "", summary: "", feed: "", image: "" })
            }

            ScrollMark { view: entryList }

            FontText {
              anchors.centerIn: entryList
              width: entryList.width - Style.space(32)
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.Wrap
              visible: entryModel.count === 0
              value: root.scope.kind !== "starred" ? (root.rows.length <= 2 ? "还没有订阅，按 a 添加"
                  : root.unreadOnly ? "没有未读文章，按 u 看全部" : "这里没有文章")
                : !root.server ? "收藏存在 NewRSS 的 Read Later 里：按 , 在设置里填写服务器地址"
                : root.syncError ? root.syncError
                : "Read Later 里还没有文章，按 s 收藏"
              font.pixelSize: Style.font.subtitle
              color: root.dim
            }
          }

          Rectangle {
            id: listRule
            anchors.left: listPane.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 1
            color: root.rule
          }

          // MARK: Article

          Item {
            id: readPane
            anchors.left: listRule.right
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom

            HoverHandler {
              onPointChanged: {
                if (root.article && !root.modal && pointerGate.moved(readPane, point.position)) root.pane = 2
              }
            }

            Row {
              id: readTools
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              height: root.headHeight
              spacing: Style.space(2)
              visible: root.article !== null

              Button {
                anchors.verticalCenter: parent.verticalCenter
                visible: root.article !== null && root.article.video
                iconText: "\uf04b"
                fontFamily: root.latin
                onClicked: root.play(root.shown)
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                // Read Later holds articles, not videos.
                visible: root.article !== null && !root.article.video
                iconText: root.shownStarred ? "\uf005" : "\uf006"
                foreground: root.shownStarred ? Color.accent : Color.foreground
                fontFamily: root.latin
                onClicked: root.toggleStar(root.shown)
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\uf0c1"
                fontFamily: root.latin
                onClicked: root.copyLink()
              }

              Button {
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\uf08e"
                fontFamily: root.latin
                onClicked: root.openOriginal(root.shown)
              }
            }

            ArticlePane {
              id: articlePane
              anchors.fill: parent
              anchors.topMargin: root.headHeight
              article: root.article
              reader: root
              onLinkActivated: function(url) { root.ask("open", { url: url }) }
              onPlayRequested: root.play(root.shown)
            }

            FontText {
              anchors.centerIn: parent
              visible: root.article === null
              value: "选一篇文章"
              font.pixelSize: Style.font.subtitle
              color: root.dim
            }
          }
        }

        // MARK: Notice

        Rectangle {
          id: toast
          readonly property real room: parent.width - Style.space(80)

          anchors.horizontalCenter: parent.horizontalCenter
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Style.space(20)
          z: 1
          visible: root.notice !== ""
          width: noticeText.width + Style.space(32)
          height: noticeText.height + Style.space(18)
          radius: Style.cornerRadius
          color: Color.popups.background
          border.color: root.noticeIsError ? Color.urgent : Color.popups.border
          border.width: Math.max(1, Style.normalBorderWidth)

          FontText {
            id: noticeText
            x: Style.space(16)
            y: Style.space(9)
            width: Math.min(implicitWidth, toast.room - Style.space(32))
            wrapMode: Text.Wrap
            value: root.notice
            font.pixelSize: Style.font.subtitle
            color: Color.popups.text
          }
        }

        // MARK: Settings

        Rectangle {
          anchors.fill: parent
          visible: root.settingsOpen
          color: Util.alpha(Color.background, 0.7)

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.AllButtons
            onClicked: root.closeSettings()
            onWheel: function(wheel) {}
          }

          Rectangle {
            anchors.centerIn: parent
            width: Math.min(parent.width - Style.space(80), Style.space(660))
            height: settings.height + Style.space(44)
            radius: Style.cornerRadius
            color: Color.popups.background
            border.color: Color.popups.border
            border.width: Math.max(1, Style.normalBorderWidth)

            // A click on the card is not a click beside it, and the keys stay with the field.
            MouseArea {
              anchors.fill: parent
              onClicked: serverField.forceActiveFocus()
            }

            Column {
              id: settings
              x: Style.space(22)
              y: Style.space(22)
              width: parent.width - Style.space(44)
              spacing: Style.space(10)

              FontText {
                value: "设置"
                font.pixelSize: Style.font.heading
                font.bold: true
                color: Color.popups.text
              }

              FontText {
                topPadding: Style.space(6)
                value: "NewRSS 服务器地址"
                font.pixelSize: Style.font.subtitle
                color: Color.popups.text
              }

              TextField {
                id: serverField
                width: parent.width
                font.family: root.latin
                font.pixelSize: Style.font.subtitle
                onAccepted: root.saveServer(text)
                Keys.onEscapePressed: root.closeSettings()
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: !root.server ? "收藏的文章存进这台 NewRSS 的 Read Later，所有设备看到的是同一份。填好后按 Enter 保存。"
                  : root.syncError ? root.syncError
                  : "已连接，Read Later 里有 " + root.starredCount + " 篇。改动后按 Enter 保存。"
                font.pixelSize: Style.font.bodySmall
                color: root.server && root.syncError ? Color.urgent : root.dim
              }

              Rectangle {
                width: parent.width
                height: Style.space(13)
                color: "transparent"

                Rectangle {
                  anchors.bottom: parent.bottom
                  width: parent.width
                  height: 1
                  color: root.rule
                }
              }

              FontText {
                value: "快捷键"
                font.pixelSize: Style.font.subtitle
                color: Color.popups.text
              }

              Grid {
                columns: 2
                columnSpacing: Style.space(28)
                rowSpacing: Style.space(16)

                Repeater {
                  model: root.shortcuts

                  Column {
                    id: group
                    required property var modelData

                    width: (settings.width - Style.space(28)) / 2
                    spacing: Style.space(4)

                    FontText {
                      value: group.modelData.title
                      font.pixelSize: Style.font.bodySmall
                      color: root.dim
                    }

                    Repeater {
                      model: group.modelData.keys

                      Item {
                        id: shortcut
                        required property var modelData

                        width: group.width
                        height: what.height

                        FontText {
                          value: shortcut.modelData[0]
                          font.pixelSize: Style.font.body
                          color: Color.accent
                        }

                        FontText {
                          id: what
                          x: Style.space(84)
                          width: parent.width - x
                          value: shortcut.modelData[1]
                          font.pixelSize: Style.font.body
                          color: Color.popups.text
                        }
                      }
                    }
                  }
                }
              }

              FontText {
                topPadding: Style.space(4)
                value: "Esc 关闭"
                font.pixelSize: Style.font.caption
                color: root.dim
              }
            }
          }
        }

        // MARK: Prompt

        Rectangle {
          anchors.fill: parent
          visible: root.prompt !== null
          color: Util.alpha(Color.background, 0.7)

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.AllButtons
            onClicked: root.cancel()
            onWheel: function(wheel) {}
          }

          Rectangle {
            anchors.centerIn: parent
            width: Math.min(parent.width - Style.space(80), Style.space(540))
            height: card.height + Style.space(36)
            radius: Style.cornerRadius
            color: Color.popups.background
            border.color: Color.popups.border
            border.width: Math.max(1, Style.normalBorderWidth)

            // A click on the card is not a click beside it.
            MouseArea { anchors.fill: parent }

            Column {
              id: card
              x: Style.space(18)
              y: Style.space(18)
              width: parent.width - Style.space(36)
              spacing: Style.space(12)

              FontText {
                width: parent.width
                value: root.prompt ? root.prompt.title : ""
                wrapMode: Text.Wrap
                font.pixelSize: Style.font.subtitle
                color: Color.popups.text
              }

              TextField {
                id: field
                width: parent.width
                visible: root.prompt !== null && root.prompt.field
                font.family: root.latin
                font.pixelSize: Style.font.subtitle
                onAccepted: root.answer(text)
                Keys.onEscapePressed: root.cancel()
              }

              FontText {
                value: "Enter 确认 · Esc 取消"
                font.pixelSize: Style.font.caption
                color: root.dim
              }
            }
          }
        }
      }
    }
  }
}
