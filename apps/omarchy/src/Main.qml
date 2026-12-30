import QtQuick
import QtQuick.Dialogs
import QtQuick.Layouts
import QtQuick.Window
import QtCore
import Qt.labs.platform as Platform

// The NewRSS reader: subscriptions on the left, the entries of what is chosen
// there in the middle, the article on the right. A Python process keeps the
// data and does the fetching; the window draws what it is told and has one
// cursor, moved by the keys and by the pointer alike.
Window {
  id: window

  visible: true
  title: "NewRSS"
  color: theme.background
  width: 1280
  height: 800
  minimumWidth: 900
  minimumHeight: 560

  // For a second start of the app, and for the icon in the tray.
  function bringForward() {
    show()
    raise()
    requestActivate()
  }

  // The icon in the tray of Omarchy's bar. A click brings the window forward,
  // and the menu on its right button opens the settings.
  Platform.SystemTrayIcon {
    visible: true
    icon.name: "newrss-reader"
    tooltip: "NewRSS"
    onActivated: function(reason) {
      if (reason === Platform.SystemTrayIcon.Trigger) window.bringForward()
    }

    menu: Platform.Menu {
      Platform.MenuItem {
        text: I18n.t("tray.settings")
        onTriggered: {
          window.bringForward()
          root.openSettings()
        }
      }
    }
  }

  FileDialog {
    id: opmlDialog
    title: I18n.t("dialog.import_opml")
    nameFilters: ["OPML (*.opml *.xml)"]
    onAccepted: root.importOpml(selectedFile)
  }

  Item {
    id: root

    readonly property string latin: "JetBrainsMono Nerd Font"
    readonly property color dim: Qt.darker(theme.foreground, 1.4)
    readonly property color rule: Qt.alpha(theme.foreground, 0.12)
    readonly property int headHeight: 42

    // What the backend last told.
    property var feeds: []
    property var folderOrder: []
    property int pendingFolderMoves: 0
    property int starredCount: 0
    property string server: ""
    property string syncError: ""
    property string subscriptionsUrl: ""
    property string subscriptionsSyncError: ""
    property bool subscriptionsSaving: false
    property string subscriptionsSaveError: ""
    property int subscriptionsTry: 0
    property bool refreshing: false
    // The service that translates subtitles; none without a base_url.
    property var ai: ({ base_url: "", api_key: "", model: "" })
    // Whether subtitles show the original line above the translated one.
    property bool bilingual: false
    // Saved target language setting (empty follows the system), the resolved
    // system language code, and the supported languages from the backend.
    property string subtitleLanguage: ""
    property string systemLanguage: "en"
    property var subtitleLanguages: []
    readonly property string resolvedSubtitleLanguage: subtitleLanguage || systemLanguage
    readonly property var subtitleLanguageOptions: {
      var list = []
      for (var i = 0; i < subtitleLanguages.length; i++) {
        list.push({ code: subtitleLanguages[i].code, label: subtitleLanguages[i].name })
      }
      return list
    }
    // Saved interface language setting (empty follows the system) and choices from the backend.
    property string uiLanguage: ""
    property string systemUiLanguage: "en"
    property var uiLanguages: []
    readonly property var uiLanguageOptions: {
      var systemLabel = "English"
      var list = []
      for (var i = 0; i < uiLanguages.length; i++) {
        if (uiLanguages[i].code === systemUiLanguage) systemLabel = uiLanguages[i].name
        list.push({ code: uiLanguages[i].code, label: uiLanguages[i].name })
      }
      list.unshift({ code: "", label: I18n.t("lang.follow_system", { language: systemLabel }) })
      return list
    }

    // What is shown.
    property var rows: []
    property string rowsText: ""
    property var allRows: []            // with the feeds of collapsed folders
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

    property string noticeRawText: ""
    property string noticeKey: ""
    property var noticeParams: null
    property int noticeCount: -1
    property bool noticeIsError: false
    readonly property string notice: noticeKey
      ? (noticeCount >= 0 ? I18n.plural(noticeKey, noticeCount, noticeParams) : I18n.t(noticeKey, noticeParams))
      : noticeRawText
    property var prompt: null           // { title, field, choices, done }
    property int promptCursor: 0
    property bool settingsOpen: false
    property int settingsSection: 0
    // How the last try of the translating service went.
    property string aiState: ""         // "", "testing", "ok", "test_failed", "error"
    property string aiError: ""
    readonly property bool aiFailed: aiState === "test_failed" || aiState === "error"
    readonly property string aiStatus: aiState === "testing" ? I18n.t("settings.ai.testing")
      : aiState === "ok" ? I18n.t("settings.ai.test_ok")
      : aiState === "test_failed" ? I18n.t("settings.ai.test_failed", { error: aiError })
      : aiState === "error" ? aiError
      : ""
    property int aiTry: 0
    // The models the service typed into the settings offers, the address and
    // key they were asked with, and the one the keys are on.
    property var aiModels: []
    property string aiModelsOf: ""
    property int aiPick: -1
    readonly property bool modal: prompt !== null || settingsOpen

    // Three columns, or two with the subscriptions put away.
    readonly property bool sidebarShown: saved.sidebar
    readonly property int firstPane: sidebarShown ? 0 : 1

    readonly property var shortcuts: [
      { title: I18n.t("shortcuts.general"), keys: [
        ["h / l", I18n.t("shortcuts.switch_pane")], ["Tab", I18n.t("shortcuts.next_pane")],
        ["j / k", I18n.t("shortcuts.move_vertical")], ["r", I18n.t("shortcuts.refresh")],
        ["a", I18n.t("shortcuts.add_feed")], ["b", I18n.t("shortcuts.toggle_sidebar")],
        [",", I18n.t("shortcuts.settings")], ["Esc", I18n.t("shortcuts.back_pane")]] },
      { title: I18n.t("shortcuts.feeds"), keys: [
        ["Enter", I18n.t("shortcuts.open_feed")], ["z", I18n.t("shortcuts.toggle_folder")],
        ["R", I18n.t("shortcuts.rename")], ["f", I18n.t("shortcuts.move_folder")],
        ["J / K", I18n.t("shortcuts.reorder_folder")],
        ["x", I18n.t("shortcuts.unsubscribe")], ["e", I18n.t("shortcuts.export_opml")]] },
      { title: I18n.t("shortcuts.list"), keys: [
        ["Enter", I18n.t("shortcuts.read")], ["m", I18n.t("shortcuts.toggle_read")],
        ["A", I18n.t("shortcuts.mark_all_read")], ["u", I18n.t("shortcuts.toggle_unread")],
        ["s", I18n.t("shortcuts.toggle_star")], ["o", I18n.t("shortcuts.open_original")],
        ["v", I18n.t("shortcuts.play_video")]] },
      { title: I18n.t("shortcuts.article"), keys: [
        ["j / k", I18n.t("shortcuts.scroll")], [I18n.t("shortcuts.key_space"), I18n.t("shortcuts.page_down")],
        ["Enter", I18n.t("shortcuts.open_or_play")], ["s", I18n.t("shortcuts.toggle_star")],
        ["y", I18n.t("shortcuts.copy_link")], ["Y", I18n.t("shortcuts.copy_article")],
        ["h", I18n.t("shortcuts.back_to_list")]] }
    ]

    property int lastRequest: 0
    property var waiting: ({})

    signal pictureReady(string url, string file)
    signal subtitlesTranslated(int request, var translations, string error)

    anchors.fill: parent
    focus: true

    Keys.onPressed: function(event) {
      // A text field has the keys while it is shown.
      if (prompt !== null && prompt.field) {
        if (event.key === Qt.Key_Escape) cancel()
        event.accepted = true
        return
      }
      if (prompt !== null && prompt.choices) { promptKey(event); return }
      if (settingsOpen) { settingsKey(event); return }
      event.accepted = true
      if (event.matches(StandardKey.Copy)) {
        if (!modal) copySelection()
        return
      }
      var onlyShift = (event.modifiers & (Qt.ShiftModifier | Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) === Qt.ShiftModifier
      switch (event.key) {
      case Qt.Key_Escape: back(); return
      case Qt.Key_Tab: cycle(1); return
      case Qt.Key_Backtab: cycle(-1); return
      case Qt.Key_Down:
        if (onlyShift && !modal && currentSidebarFolder() !== "") moveFolder(1)
        else move(0, 1)
        return
      case Qt.Key_Up:
        if (onlyShift && !modal && currentSidebarFolder() !== "") moveFolder(-1)
        else move(0, -1)
        return
      case Qt.Key_Left: move(-1, 0); return
      case Qt.Key_Right: move(1, 0); return
      case Qt.Key_Return:
      case Qt.Key_Enter: activate(true); return
      case Qt.Key_Space: activate(false); return
      case Qt.Key_PageDown: if (!modal) articlePane.scrollBy(articlePane.height * 0.85); return
      case Qt.Key_PageUp: if (!modal) articlePane.scrollBy(articlePane.height * -0.85); return
      case Qt.Key_Delete: if (!modal) unsubscribe(); return
      }
      var text = event.text
      if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier) || text.length !== 1) event.accepted = false
      else if (text === "j") move(0, 1)
      else if (text === "k") move(0, -1)
      else if (text === "h") move(-1, 0)
      else if (text === "l") move(1, 0)
      else if (text === "x" || text === "X") { if (!modal) unsubscribe() }
      else key(text)
    }

    Component.onCompleted: {
      if (!sidebarShown) pane = 1
      reload()
      ask("refresh", { older_than: 900 })
    }

    // MARK: The backend

    function ask(command, values, done, failed) {
      lastRequest += 1
      var request = { id: lastRequest, cmd: command }
      for (var name in values) request[name] = values[name]
      waiting[lastRequest] = { done: done, failed: failed }
      backend.send(JSON.stringify(request))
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
      noticeKey = ""
      noticeParams = null
      noticeCount = -1
      noticeRawText = text
      noticeIsError = !!isError
      noticeTimer.restart()
    }

    function sayKey(key, params) {
      noticeRawText = ""
      noticeKey = key
      noticeParams = params || null
      noticeCount = -1
      noticeIsError = false
      noticeTimer.restart()
    }

    function sayPlural(key, count) {
      noticeRawText = ""
      noticeKey = key
      noticeParams = null
      noticeCount = count
      noticeIsError = false
      noticeTimer.restart()
    }

    function convertPicture(url) {
      ask("picture", { url: url }, function(reply) {
        pictureReady(url, "file://" + encodeURI(reply.path))
      }, function() {})
    }

    // Sentences of a video's subtitles, for its player: answered by
    // subtitlesTranslated with the number returned here.
    function translateSubtitles(items, language) {
      var request = lastRequest + 1
      var values = language ? { items: items, language: language } : { items: items }
      ask("translate", values, function(reply) {
        subtitlesTranslated(request, reply.translations, "")
      }, function(error) {
        subtitlesTranslated(request, ({}), error)
      })
      return request
    }

    // MARK: Subscriptions

    function reload() {
      loadState()
      loadEntries()
    }

    function loadState(followKey, done) {
      var target = typeof followKey === "string" ? followKey : ""
      var finish = typeof done === "function" ? done : null
      ask("state", {}, function(reply) {
        var error = reply.sync_error || ""
        if (error && error !== syncError) say(error, true)
        syncError = error
        starredCount = reply.starred
        server = reply.server || ""
        subscriptionsUrl = reply.subscriptions_url || ""
        subscriptionsSyncError = reply.subscriptions_sync_error || ""
        ai = reply.ai
        bilingual = reply.bilingual
        subtitleLanguage = reply.subtitle_language || ""
        systemLanguage = reply.system_language || "en"
        subtitleLanguages = reply.subtitle_languages || []
        uiLanguages = reply.ui_languages || []
        applyUiLanguage(
          reply.ui_language || "",
          reply.system_ui_language || "en",
          reply.resolved_ui_language || "en",
          false
        )
        showFeeds(reply.feeds, reply.folders, target)
        if (finish) finish()
      }, finish ? function(error) {
        finish()
        say(error, true)
      } : null)
    }

    function keyOf(row) {
      return row.kind + ":" + (row.value === undefined ? "" : row.value)
    }

    function indexOfRow(key, among) {
      var list = among || rows
      for (var i = 0; i < list.length; i++) {
        if (keyOf(list[i]) === key) return i
      }
      return -1
    }

    // The row that stands for what is shown: its own, or the folder its feed
    // is collapsed into.
    function scopeRow() {
      var key = keyOf(scope)
      if (indexOfRow(key) >= 0) return key
      var at = indexOfRow(key, allRows)
      return at < 0 ? key : "folder:" + allRows[at].folder
    }

    function collapsedFolders() {
      return JSON.parse(saved.collapsed)
    }

    function toggleFolder(name) {
      var names = collapsedFolders(), at = names.indexOf(name)
      if (at < 0) names.push(name)
      else names.splice(at, 1)
      saved.collapsed = JSON.stringify(names)
      showFeeds(feeds)
      sidebar.returnToBounds()
    }

    // The folder under the cursor, or the one its feed is in.
    function toggleCollapsed() {
      var row = rows[sidebarCursor]
      var name = pane === 0 && row ? (row.kind === "folder" ? row.value : row.folder) : ""
      if (!name) return
      toggleFolder(name)
      sidebarCursor = indexOfRow("folder:" + name)
      sidebar.positionViewAtIndex(sidebarCursor, ListView.Contain)
    }

    function feedRow(feed, nested) {
      return {
        kind: "feed", value: feed.id, title: feed.title, count: feed.unread, icon: feed.icon,
        error: feed.error || "", nested: nested, folder: feed.folder || ""
      }
    }

    function showFeeds(told, toldFolders, followKey) {
      var folders = {}, names = [], loose = [], total = 0, i, f
      feeds = told
      for (i = 0; i < feeds.length; i++) {
        var feed = feeds[i]
        total += feed.unread
        if (!feed.folder) { loose.push(feed); continue }
        if (!folders[feed.folder]) folders[feed.folder] = []
        folders[feed.folder].push(feed)
      }
      var provided = toldFolders !== undefined ? toldFolders : folderOrder
      var included = {}
      if (provided && provided.length) {
        for (i = 0; i < provided.length; i++) {
          var folderName = provided[i]
          if (folders[folderName] && !included[folderName]) {
            included[folderName] = true
            names.push(folderName)
          }
        }
      }
      var extra = []
      for (var name in folders) {
        if (!included[name]) extra.push(name)
      }
      if (extra.length) {
        extra.sort(function(a, b) { return a.localeCompare(b) })
        for (i = 0; i < extra.length; i++) names.push(extra[i])
      }
      folderOrder = names
      var all = [
        { kind: "all", title: I18n.t("sidebar.all"), count: total },
        { kind: "starred", title: I18n.t("sidebar.starred"), count: starredCount }
      ]
      var collapsed = collapsedFolders(), hidden = {}
      for (var n = 0; n < names.length; n++) {
        var inside = folders[names[n]], unread = 0, closed = collapsed.indexOf(names[n]) >= 0
        for (f = 0; f < inside.length; f++) unread += inside[f].unread
        all.push({ kind: "folder", value: names[n], title: names[n], count: unread, collapsed: closed })
        for (f = 0; f < inside.length; f++) {
          all.push(feedRow(inside[f], true))
          if (closed) hidden[all.length - 1] = true
        }
      }
      for (i = 0; i < loose.length; i++) all.push(feedRow(loose[i], false))

      var text = JSON.stringify(all)
      if (text === rowsText) {
        if (followKey && rows[sidebarCursor] && keyOf(rows[sidebarCursor]) === followKey) {
          sidebar.positionViewAtIndex(sidebarCursor, ListView.Contain)
        }
        return
      }
      var cursor = rows[sidebarCursor] ? keyOf(rows[sidebarCursor]) : keyOf(scope)
      var y = sidebar.contentY
      rowsText = text
      allRows = all
      rows = all.filter(function(row, at) { return !hidden[at] })
      sidebar.contentY = y
      sidebar.returnToBounds()
      pointerGate.reset()
      if (shown > 0 && article && article.feed_id) {
        var feedAlive = false
        for (i = 0; i < feeds.length; i++) {
          if (feeds[i].id === article.feed_id) { feedAlive = true; break }
        }
        if (!feedAlive) {
          article = null
          shown = 0
          shownStarred = false
          if (pane === 2) pane = firstPane === 0 && rows.length <= 2 ? 0 : 1
        }
      }
      var scopeLost = indexOfRow(keyOf(scope), allRows) < 0
      if (scopeLost) {
        // What was shown is gone.
        scope = { kind: "all" }
        loadEntries()
      }
      var at = indexOfRow(cursor)
      sidebarCursor = Math.max(0, at < 0 ? indexOfRow(scopeRow()) : at)
      var followNow = !!followKey && rows[sidebarCursor] && keyOf(rows[sidebarCursor]) === followKey
      if (scopeLost || at < 0 || followNow) sidebar.positionViewAtIndex(sidebarCursor, ListView.Contain)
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
      var at = indexOfRow(keyOf(scope), allRows)
      return at < 0 ? "" : allRows[at].title
    }

    function managed(kind) {
      var row = rows[sidebarCursor]
      return pane === 0 && row && (row.kind === "feed" || row.kind === kind) ? row : null
    }

    function currentSidebarFolder() {
      var row = rows[sidebarCursor]
      return pane === 0 && row && row.kind === "folder" ? row.value : ""
    }

    function moveFolder(delta) {
      var name = currentSidebarFolder()
      if (!name) return
      if (pendingFolderMoves === 0) {
        var at = folderOrder.indexOf(name)
        if (at < 0 || at + delta < 0 || at + delta >= folderOrder.length) return
      }
      var key = "folder:" + name
      pendingFolderMoves += 1
      ask("move_folder", { folder: name, delta: delta }, function(reply) {
        if (reply.moved) {
          if (reply.folders) showFeeds(feeds, reply.folders, key)
          loadState(key, function() {
            pendingFolderMoves = Math.max(0, pendingFolderMoves - 1)
          })
          loadEntries()
        } else {
          pendingFolderMoves = Math.max(0, pendingFolderMoves - 1)
        }
      }, function(error) {
        pendingFolderMoves = Math.max(0, pendingFolderMoves - 1)
        say(error, true)
      })
    }

    function add() {
      askFor(I18n.t("prompt.add_feed"), "", function(text) {
        if (!text.trim()) return
        sayKey("notice.adding")
        ask("add", { input: text, folder: scope.kind === "folder" ? scope.value : "" }, function(reply) {
          if (reply.added) sayPlural("notice.added_count", reply.added)
          else sayKey("notice.added_one")
          reload()
        })
      })
    }

    function importOpml(file) {
      sayKey("notice.importing")
      ask("add", { input: decodeURIComponent(String(file).replace(/^file:\/\//, "")) }, function(reply) {
        sayPlural("notice.imported_count", reply.added)
        reload()
      })
    }

    function exportOpml() {
      ask("export", {}, function(reply) { sayKey("notice.exported", { path: reply.path }) })
    }

    function rename() {
      var row = managed("folder")
      if (!row) return
      if (row.kind === "feed") {
        askFor(I18n.t("prompt.rename_feed"), row.title, function(text) { ask("rename", { feed: row.value, title: text }, reload) })
        return
      }
      askFor(I18n.t("prompt.rename_folder"), row.title, function(text) {
        var name = text.trim()
        if (!name) return
        ask("rename_folder", { folder: row.value, name: name }, function() {
          if (scope.kind === "folder" && scope.value === row.value) scope = { kind: "folder", value: name }
          if (row.collapsed) {
            saved.collapsed = JSON.stringify(collapsedFolders().filter(function(folder) {
              return folder !== row.value && folder !== name
            }).concat(name))
          }
          reload()
        })
      })
    }

    function moveToFolder() {
      var row = managed("feed")
      if (!row) return
      var feed = row.value, current = row.folder, initial = 0, i, folder
      var choices = [{ kind: "none", label: I18n.t("prompt.no_folder"), value: "", current: current === "" }]
      for (i = 0; i < allRows.length; i++) {
        if (allRows[i].kind !== "folder") continue
        folder = allRows[i].value
        if (folder === current) initial = choices.length
        choices.push({ kind: "folder", label: folder, value: folder, current: folder === current })
      }
      choices.push({ kind: "new", label: I18n.t("prompt.new_folder_option"), value: "", current: false })
      chooseFrom(I18n.t("prompt.move_folder"), choices, initial, function(choice) {
        if (choice.kind === "new") {
          askFor(I18n.t("prompt.new_folder"), "", function(text) {
            var name = text.trim()
            if (!name) return
            ask("move", { feed: feed, folder: name }, reload)
          })
          return
        }
        if (choice.value !== current) ask("move", { feed: feed, folder: choice.value }, reload)
      })
    }

    function unsubscribe() {
      var row = managed("feed")
      if (!row) return
      confirm(I18n.t("confirm.unsubscribe", { title: row.title }), function() { ask("delete", { feed: row.value }, reload) })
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
      confirm(I18n.t("confirm.mark_all_read", { title: scopeTitle() }), function() { ask("read_all", { scope: scope }, reload) })
    }

    // Starred items are the Read Later list of the NewRSS server: starring an entry saves its
    // article there, taking the star off deletes it there for every device.
    function toggleStar(id) {
      if (!id) return
      var index = indexOfEntry(id)
      if (!(index >= 0 ? entryModel.get(index).starred : shownStarred)) {
        ask("star", { entry: id, starred: true }, function() {
          sayKey("notice.saving_read_later")
          reload()
        }, function(error) {
          say(error, true)
          if (!server) openSettings(true)
        })
        return
      }
      confirm(I18n.t("confirm.remove_read_later"), function() {
        ask("star", { entry: id, starred: false }, function() {
          sayKey("notice.removed_read_later")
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

    // Plays the entry's video in its article, or stops it when it is playing.
    function play(id) {
      var index = indexOfEntry(id)
      if (id !== shown && (index < 0 || !entryModel.get(index).video)) return
      articlePane.playingId = articlePane.playingId === id ? 0 : id
      if (id !== shown) showEntry(index)
    }

    function copyLink() {
      if (!article || !article.url) return
      backend.copy(article.url)
      sayKey("notice.copied_link")
    }

    function copyArticle() {
      if (!article) return
      var title = (article.title || "").trim()
      var body = article.text || ""
      var full = title && body ? title + "\n\n" + body : (title || body)
      if (!full) return
      backend.copy(full)
      sayKey("notice.copied_article")
    }

    function copySelection() {
      var text = articlePane.selectedText()
      if (!text) return
      backend.copy(text)
    }

    function ago(time, from) {
      return I18n.ago(time, from)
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

    function chooseFrom(title, choices, initial, done) {
      promptCursor = Math.max(0, Math.min(choices.length - 1, initial))
      var opened = { title: title, field: false, choices: choices, done: done }
      prompt = opened
      choiceList.positionViewAtIndex(promptCursor, ListView.Center)
      Qt.callLater(function() {
        if (prompt === opened) choiceList.positionViewAtIndex(promptCursor, ListView.Center)
      })
    }

    function moveChoice(delta) {
      if (!prompt || !prompt.choices || prompt.choices.length === 0) return
      promptCursor = Math.max(0, Math.min(prompt.choices.length - 1, promptCursor + delta))
      choiceList.positionViewAtIndex(promptCursor, ListView.Contain)
    }

    function pickChoice(index) {
      if (!prompt || !prompt.choices || index < 0 || index >= prompt.choices.length) return
      promptCursor = index
      var choice = prompt.choices[index]
      var done = prompt.done
      cancel()
      done(choice)
    }

    function promptKey(event) {
      event.accepted = true
      switch (event.key) {
      case Qt.Key_Escape: cancel(); return
      case Qt.Key_Down: moveChoice(1); return
      case Qt.Key_Up: moveChoice(-1); return
      case Qt.Key_Return:
      case Qt.Key_Enter: pickChoice(promptCursor); return
      }
      if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
      if (event.text === "j") moveChoice(1)
      else if (event.text === "k") moveChoice(-1)
    }

    function answer(text) {
      if (!prompt) return
      var done = prompt.done
      cancel()
      done(text)
    }

    function cancel() {
      prompt = null
      root.forceActiveFocus()
    }

    // MARK: Settings

    // Opens on the first section (General), or directly in the server's field when `edit` is set.
    function openSettings(edit) {
      if (prompt) return
      uiLanguageBox.close()
      subtitleLanguageBox.close()
      settingsOpen = true
      settingsSection = edit ? 1 : 0
      serverField.text = server
      subscriptionsField.text = subscriptionsUrl
      subscriptionsSaving = false
      subscriptionsSaveError = ""
      aiAddress.text = ai.base_url
      aiKey.text = ai.api_key
      aiModel.text = ai.model
      aiModels = []
      aiModelsOf = ""
      aiState = ""
      aiError = ""
      if (edit) editSection()
    }

    function closeSettings() {
      uiLanguageBox.close()
      subtitleLanguageBox.close()
      settingsOpen = false
      root.forceActiveFocus()
    }

    function toSection(next) {
      uiLanguageBox.close()
      subtitleLanguageBox.close()
      settingsSection = Math.max(0, Math.min(pages.count - 1, next))
      root.forceActiveFocus()
    }

    function editSection() {
      var field = pages.children[settingsSection].field
      if (!field) return
      field.forceActiveFocus()
      if (field.selectAll) field.selectAll()
    }

    // The list of sections has the keys until a section is being typed in.
    function settingsKey(event) {
      if (pageScope.activeFocus) return
      event.accepted = true
      switch (event.key) {
      case Qt.Key_Escape: closeSettings(); return
      case Qt.Key_Down: toSection(settingsSection + 1); return
      case Qt.Key_Up: toSection(settingsSection - 1); return
      case Qt.Key_Right:
      case Qt.Key_Tab:
      case Qt.Key_Return:
      case Qt.Key_Enter: editSection(); return
      }
      if (event.text === "j") toSection(settingsSection + 1)
      else if (event.text === "k") toSection(settingsSection - 1)
      else if (event.text === "l") editSection()
      else if (pages.children[settingsSection] === subscriptions) {
        if (event.text === "i") opmlDialog.open()
        else if (event.text === "e") exportOpml()
      }
    }

    function saveServer(text) {
      ask("server", { url: text }, function(reply) {
        server = reply.url
        serverField.text = reply.url
        if (pageScope.activeFocus) root.forceActiveFocus()
        sayKey(reply.url ? "notice.server_saved" : "notice.server_cleared")
      })
    }

    function saveSubscriptionsUrl(text) {
      subscriptionsTry += 1
      var attempt = subscriptionsTry
      subscriptionsSaving = true
      subscriptionsSaveError = ""
      ask("subscriptions_url", { url: text }, function(reply) {
        if (attempt !== subscriptionsTry) return
        subscriptionsSaving = false
        subscriptionsSaveError = ""
        subscriptionsUrl = reply.url
        subscriptionsField.text = reply.url
        if (pageScope.activeFocus) root.forceActiveFocus()
        sayKey(reply.url ? "notice.subscriptions_url_saved" : "notice.subscriptions_url_cleared")
        reload()
      }, function(error) {
        if (attempt !== subscriptionsTry) return
        subscriptionsSaving = false
        subscriptionsSaveError = error
        say(error, true)
      })
    }

    // Saves the service that translates subtitles and tries it with one
    // sentence. A service that fails now is kept all the same.
    function saveAI() {
      aiTry += 1
      var attempt = aiTry
      aiState = ""
      aiError = ""
      ask("ai", { base_url: aiAddress.text, api_key: aiKey.text, model: aiModel.text }, function(reply) {
        ai = reply.ai
        aiAddress.text = ai.base_url
        aiKey.text = ai.api_key
        aiModel.text = ai.model
        if (pageScope.activeFocus) root.forceActiveFocus()
        if (!ai.base_url) return
        aiState = "testing"
        ask("translate", { items: [{ id: "s1", text: "Hello." }] }, function() {
          if (attempt === aiTry) aiState = "ok"
        }, function(error) {
          if (attempt !== aiTry) return
          aiError = error
          aiState = "test_failed"
        })
      }, function(error) {
        aiError = error
        aiState = "error"
      })
    }

    // The names a model can be chosen from. Asked for when the keys reach the
    // model's field, so the key never goes to an address half typed. A service
    // that lists none leaves the name to be typed.
    function loadModels() {
      var of = aiAddress.text + "\n" + aiKey.text
      if (of === aiModelsOf) return
      aiModelsOf = of
      aiModels = []
      if (!aiAddress.text.trim()) return
      ask("models", { base_url: aiAddress.text, api_key: aiKey.text }, function(reply) {
        if (of === aiModelsOf) aiModels = reply.models
      }, function() {})
    }

    function chooseModel(name) {
      aiPick = -1
      aiModel.text = name
      saveAI()
    }

    function saveBilingual(value) {
      ask("bilingual", { value: value }, function(reply) { bilingual = reply.bilingual })
    }

    function saveSubtitleLanguage(value) {
      ask("subtitle_language", { value: value }, function(reply) { subtitleLanguage = reply.subtitle_language })
    }

    function applyUiLanguage(savedLang, sysLang, resolvedLang, refreshNow) {
      var changed = I18n.lang !== resolvedLang
      uiLanguage = savedLang
      systemUiLanguage = sysLang
      I18n.lang = resolvedLang
      if (refreshNow !== false && changed) {
        showFeeds(feeds)
        if (shown < 0) {
          var currentShown = shown
          ask("article", { entry: currentShown }, function(reply) {
            if (reply.article.id === shown) article = reply.article
          })
        }
      }
    }

    function saveUiLanguage(value) {
      ask("ui_language", { value: value }, function(reply) {
        applyUiLanguage(
          reply.ui_language || "",
          reply.system_ui_language || "en",
          reply.resolved_ui_language || "en",
          true
        )
      })
    }

    // MARK: Keys and pointer

    function toPane(next) {
      next = Math.max(firstPane, Math.min(2, next))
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
      else articlePane.scrollBy(dy * 80)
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
      else if (text === "Y") copyArticle()
      else if (text === "o") openOriginal(target())
      else if (text === "v") play(target())
      else if (text === ",") openSettings()
      else if (text === "b") toggleSidebar()
      else if (text === "R") rename()
      else if (text === "f") moveToFolder()
      else if (text === "J") moveFolder(1)
      else if (text === "K") moveFolder(-1)
      else if (text === "z") toggleCollapsed()
      else if (text === "e") exportOpml()
    }

    function pointerAt(where, index, item, mouse) {
      if (modal || !pointerGate.moved(item, mouse)) return
      pane = where
      if (where === 0) sidebarCursor = index
      else if (where === 1) listCursor = index
    }

    function back() {
      if (prompt) cancel()
      else toPane(pane - 1)
    }

    function cycle(direction) {
      if (modal) return
      var count = 3 - firstPane
      toPane(firstPane + (pane - firstPane + direction + count) % count)
    }

    function toggleSidebar() {
      saved.sidebar = !saved.sidebar
      if (!saved.sidebar && pane === 0) pane = 1
      pointerGate.reset()
    }

    Settings {
      id: saved
      property bool sidebar: true
      property string collapsed: "[]"   // the names of the collapsed folders, as JSON
    }

    Connections {
      target: backend
      function onReceived(line) { root.received(line) }
    }

    ListModel { id: entryModel }

    // The pointer takes the cursor only when it has moved: a list that scrolls
    // under a resting pointer must not, and neither does the first report
    // after the keys moved the cursor.
    QtObject {
      id: pointerGate

      property bool primed: false
      property real lastX: 0
      property real lastY: 0

      function reset() {
        primed = false
      }

      function moved(item, mouse) {
        var at = item.mapToItem(content, mouse.x, mouse.y)
        var far = primed && (Math.abs(at.x - lastX) >= 1 || Math.abs(at.y - lastY) >= 1)
        primed = true
        lastX = at.x
        lastY = at.y
        return far
      }
    }

    Timer {
      id: noticeTimer
      interval: 6000
      onTriggered: {
        root.noticeRawText = ""
        root.noticeKey = ""
        root.noticeParams = null
        root.noticeCount = -1
      }
    }

    // Feeds are fetched when the window opens, then every quarter of an hour.
    Timer {
      interval: 900000
      repeat: true
      running: true
      onTriggered: root.ask("refresh", { older_than: 900 })
    }

    Timer {
      interval: 60000
      repeat: true
      running: true
      onTriggered: root.now = Date.now() / 1000
    }

    Item {
      id: content
      anchors.fill: parent

      // MARK: Sidebar

      Item {
        id: sidebarPane
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: root.sidebarShown ? 250 : 0
        visible: root.sidebarShown

        Text {
          x: 16
          height: root.headHeight
          verticalAlignment: Text.AlignVCenter
          text: "NewRSS"
          color: theme.foreground
          font.family: root.latin
          font.pixelSize: Sizes.heading
          font.bold: true
        }

        Row {
          anchors.right: parent.right
          anchors.rightMargin: 8
          height: root.headHeight
          spacing: 2

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "\uf021"
            spinning: root.refreshing
            onClicked: root.ask("refresh", {})
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "\uf067"
            onClicked: root.add()
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "\uf013"
            foreground: (root.syncError || root.subscriptionsSyncError) ? theme.urgent : theme.foreground
            onClicked: root.openSettings()
          }
        }

        ListView {
          id: sidebar
          anchors.fill: parent
          anchors.topMargin: root.headHeight
          anchors.leftMargin: 8
          anchors.rightMargin: 8
          anchors.bottomMargin: 8
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          spacing: 1
          model: root.rows

          delegate: SidebarRow {
            required property int index
            required property var modelData

            width: sidebar.width
            row: modelData
            hasCursor: root.pane === 0 && index === root.sidebarCursor
            current: root.keyOf(modelData) === root.scopeRow()
            onPressed: {
              root.pane = 0
              root.choose(index)
              if (modelData.kind === "folder") root.toggleFolder(modelData.value)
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
        width: root.sidebarShown ? 1 : 0
        color: root.rule
      }

      // MARK: List

      Item {
        id: listPane
        anchors.left: sidebarRule.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 370

        IconButton {
          id: layoutButton
          x: 8
          anchors.verticalCenter: listTools.verticalCenter
          icon: "\uf0db"
          foreground: root.sidebarShown ? theme.foreground : root.dim
          onClicked: root.toggleSidebar()
        }

        FontText {
          anchors.left: layoutButton.right
          anchors.leftMargin: 6
          anchors.right: listTools.left
          anchors.rightMargin: 8
          anchors.verticalCenter: listTools.verticalCenter
          value: root.scopeTitle()
          font.pixelSize: Sizes.title
          font.bold: true
        }

        Row {
          id: listTools
          anchors.right: parent.right
          anchors.rightMargin: 8
          height: root.headHeight
          spacing: 2

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.scope.kind !== "starred"
            text: root.unreadOnly ? I18n.t("list.unread") : I18n.t("list.all")
            fontFamily: I18n.isZh ? "LXGW WenKai" : root.latin
            onClicked: root.key("u")
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.scope.kind !== "starred"
            icon: "\uf00c"
            onClicked: root.markAllRead()
          }
        }

        ListView {
          id: entryList
          readonly property int rowHeight: probe.height + spacing

          anchors.fill: parent
          anchors.topMargin: root.headHeight
          anchors.leftMargin: 8
          anchors.rightMargin: 8
          anchors.bottomMargin: 8
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          spacing: 1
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
          id: emptyHint
          anchors.centerIn: entryList
          width: entryList.width - 32
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.Wrap
          visible: entryModel.count === 0
          value: root.scope.kind !== "starred" ? (root.rows.length <= 2 ? I18n.t("list.empty_no_feeds")
              : root.unreadOnly ? I18n.t("list.empty_no_unread") : I18n.t("list.empty_no_articles"))
            : !root.server ? I18n.t("list.empty_no_server")
            : root.syncError ? root.syncError
            : I18n.t("list.empty_no_starred")
          font.pixelSize: Sizes.subtitle
          color: root.dim
        }

        IconButton {
          anchors.top: emptyHint.bottom
          anchors.topMargin: 14
          anchors.horizontalCenter: entryList.horizontalCenter
          visible: root.scope.kind !== "starred" && root.rows.length <= 2
          text: I18n.t("list.import_opml")
          fontFamily: I18n.isZh ? "LXGW WenKai" : root.latin
          outlined: true
          onClicked: opmlDialog.open()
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
          anchors.rightMargin: 8
          height: root.headHeight
          spacing: 2
          visible: root.article !== null

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.article !== null && root.article.video
            icon: articlePane.playing ? "\uf04d" : "\uf04b"
            onClicked: root.play(root.shown)
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            // Read Later holds articles, not videos.
            visible: root.article !== null && !root.article.video
            icon: root.shownStarred ? "\uf005" : "\uf006"
            foreground: root.shownStarred ? theme.accent : theme.foreground
            onClicked: root.toggleStar(root.shown)
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "\uf0c1"
            onClicked: root.copyLink()
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "\uf08e"
            onClicked: root.openOriginal(root.shown)
          }
        }

        ArticlePane {
          id: articlePane
          anchors.fill: parent
          anchors.topMargin: root.headHeight
          article: root.article
          reader: root
          subtitles: root.ai.base_url !== ""
          bilingual: root.bilingual
          subtitleLanguage: root.resolvedSubtitleLanguage
          onLinkActivated: function(url) { root.ask("open", { url: url }) }
          onPlayRequested: root.play(root.shown)
        }

        FontText {
          anchors.centerIn: parent
          visible: root.article === null
          value: I18n.t("article.empty_pick")
          font.pixelSize: Sizes.subtitle
          color: root.dim
        }
      }
    }

    // MARK: Notice

    Rectangle {
      id: toast
      readonly property real room: parent.width - 80

      anchors.horizontalCenter: parent.horizontalCenter
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 20
      z: 1
      visible: root.notice !== ""
      width: noticeText.width + 32
      height: noticeText.height + 18
      radius: theme.radius
      color: theme.background
      border.color: root.noticeIsError ? theme.urgent : theme.accent
      border.width: 1

      FontText {
        id: noticeText
        x: 16
        y: 9
        width: Math.min(implicitWidth, toast.room - 32)
        wrapMode: Text.Wrap
        value: root.notice
        font.pixelSize: Sizes.subtitle
        color: theme.foreground
      }
    }

    // MARK: Settings

    Rectangle {
      anchors.fill: parent
      visible: root.settingsOpen
      color: Qt.alpha(theme.background, 0.7)

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.AllButtons
        onClicked: root.closeSettings()
        onWheel: function(wheel) {}
      }

      Rectangle {
        anchors.centerIn: parent
        width: Math.min(parent.width - 80, 820)
        height: Math.max(pages.implicitHeight, sections.height + settingsHint.height + 24) + 44
        radius: theme.radius
        color: theme.background
        border.color: theme.accent
        border.width: 1

        // A click on the card is not a click beside it.
        MouseArea {
          anchors.fill: parent
        }

        // The sections, one row for each page on the right.
        Column {
          id: sections
          x: 22
          y: 22
          width: 150
          spacing: 2

          FontText {
            bottomPadding: 10
            value: I18n.t("settings.title")
            font.pixelSize: Sizes.heading
            font.bold: true
            color: theme.foreground
          }

          Repeater {
            model: pages.count

            RowSurface {
              id: section
              required property int index

              width: sections.width
              height: Sizes.row
              hasCursor: index === root.settingsSection && !pageScope.activeFocus
              current: index === root.settingsSection && pageScope.activeFocus

              FontText {
                x: 10
                anchors.verticalCenter: parent.verticalCenter
                value: pages.children[section.index].title
                font.pixelSize: Sizes.subtitle
              }

              MouseArea {
                anchors.fill: parent
                onClicked: root.toSection(section.index)
              }
            }
          }
        }

        FontText {
          id: settingsHint
          x: 22
          width: sections.width
          wrapMode: Text.Wrap
          anchors.bottom: parent.bottom
          anchors.bottomMargin: 22
          value: (uiLanguageBox.expanded || subtitleLanguageBox.expanded) ? I18n.t("settings.hint_dropdown_open")
            : pageScope.activeFocus ? I18n.t("settings.hint_editing")
            : pages.children[root.settingsSection] === subscriptions ? I18n.t("settings.hint_subscriptions")
            : pages.children[root.settingsSection].field ? I18n.t("settings.hint_edit")
            : I18n.t("settings.hint_close")
          font.pixelSize: Sizes.caption
          color: root.dim
        }

        Rectangle {
          x: sections.x + sections.width + 16
          y: 22
          width: 1
          height: parent.height - 44
          color: root.rule
        }

        // The chosen section. While the focus is in here its field has the
        // keys; Esc and Tab give them back to the list of sections.
        FocusScope {
          id: pageScope
          x: sections.x + sections.width + 39
          y: 22
          width: parent.width - x - 22
          height: pages.implicitHeight

          Keys.onEscapePressed: root.forceActiveFocus()
          Keys.onTabPressed: root.forceActiveFocus()

          // As tall as its tallest page, so the card keeps its size from one
          // section to the next. A new section is one more page in here.
          StackLayout {
            id: pages
            width: parent.width
            currentIndex: root.settingsSection

            SettingsPage {
              title: I18n.t("settings.general.title")
              field: uiLanguageBox

              FontText {
                value: I18n.t("settings.general.language")
                font.pixelSize: Sizes.subtitle
              }

              SelectBox {
                id: uiLanguageBox
                width: parent.width
                overlay: settingsDropdownOverlay
                options: root.uiLanguageOptions
                currentCode: root.uiLanguage
                onSelected: function(code) { root.saveUiLanguage(code) }
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: I18n.t("settings.general.hint")
                font.pixelSize: Sizes.bodySmall
                color: root.dim
              }
            }

            SettingsPage {
              title: I18n.t("settings.server.title")
              field: serverField

              FontText {
                value: I18n.t("settings.server.label")
                font.pixelSize: Sizes.subtitle
              }

              InputField {
                id: serverField
                width: parent.width
                font.family: root.latin
                font.pixelSize: Sizes.subtitle
                onAccepted: root.saveServer(text)
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: !root.server ? I18n.t("settings.server.hint_empty")
                  : root.syncError ? root.syncError
                  : I18n.plural("settings.server.hint_connected", root.starredCount)
                font.pixelSize: Sizes.bodySmall
                color: root.server && root.syncError ? theme.urgent : root.dim
              }
            }

            SettingsPage {
              id: subscriptions
              title: I18n.t("settings.subscriptions.title")
              field: subscriptionsField

              FontText {
                value: I18n.t("settings.subscriptions.url_label")
                font.pixelSize: Sizes.subtitle
              }

              InputField {
                id: subscriptionsField
                width: parent.width
                font.family: root.latin
                font.pixelSize: Sizes.subtitle
                placeholder: "http://192.168.1.10:8787/subscriptions.opml"
                onTextEdited: root.subscriptionsSaveError = ""
                onAccepted: root.saveSubscriptionsUrl(text)
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: I18n.t("settings.subscriptions.url_hint")
                font.pixelSize: Sizes.bodySmall
                color: root.dim
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                visible: value !== ""
                value: root.subscriptionsSaving ? I18n.t("settings.subscriptions.url_saving")
                  : root.subscriptionsSaveError ? root.subscriptionsSaveError
                  : root.subscriptionsUrl && root.subscriptionsSyncError ? root.subscriptionsSyncError
                  : root.subscriptionsUrl ? I18n.plural("settings.subscriptions.url_connected", root.feeds.length)
                  : ""
                font.pixelSize: Sizes.bodySmall
                color: (root.subscriptionsSaveError || (root.subscriptionsUrl && root.subscriptionsSyncError)) ? theme.urgent : root.dim
              }

              Rectangle {
                width: parent.width
                height: 1
                color: root.rule
              }

              Row {
                spacing: 10

                IconButton {
                  text: I18n.t("settings.subscriptions.import")
                  fontFamily: I18n.isZh ? "LXGW WenKai" : root.latin
                  outlined: true
                  onClicked: opmlDialog.open()
                }

                IconButton {
                  text: I18n.t("settings.subscriptions.export")
                  fontFamily: I18n.isZh ? "LXGW WenKai" : root.latin
                  outlined: true
                  onClicked: root.exportOpml()
                }
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: I18n.t("settings.subscriptions.hint")
                font.pixelSize: Sizes.bodySmall
                color: root.dim
              }
            }

            SettingsPage {
              title: I18n.t("settings.ai.title")
              field: aiAddress

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: I18n.t("settings.ai.base_url")
                font.pixelSize: Sizes.subtitle
              }

              InputField {
                id: aiAddress
                width: parent.width
                font.family: root.latin
                font.pixelSize: Sizes.subtitle
                KeyNavigation.tab: aiKey
                KeyNavigation.down: aiKey
                // The saved key and model belong to the saved address: no other may get the key.
                onTextEdited: {
                  if (text === root.ai.base_url) return
                  if (aiKey.text === root.ai.api_key) aiKey.text = ""
                  if (aiModel.text === root.ai.model) aiModel.text = ""
                }
                onAccepted: root.saveAI()
              }

              FontText {
                value: I18n.t("settings.ai.api_key")
                font.pixelSize: Sizes.subtitle
              }

              InputField {
                id: aiKey
                width: parent.width
                font.family: root.latin
                font.pixelSize: Sizes.subtitle
                echoMode: TextInput.Password
                KeyNavigation.tab: aiModel
                KeyNavigation.down: aiModel
                KeyNavigation.up: aiAddress
                onAccepted: root.saveAI()
              }

              FontText {
                value: I18n.t("settings.ai.model")
                font.pixelSize: Sizes.subtitle
              }

              // The models to choose from lie over what is below the field.
              Item {
                z: 1
                width: parent.width
                height: aiModel.height

                InputField {
                  id: aiModel

                  // What the service offers, narrowed to what is typed.
                  readonly property var offered: {
                    var typed = text.trim().toLowerCase()
                    if (!typed || root.aiModels.indexOf(text.trim()) >= 0) return root.aiModels
                    return root.aiModels.filter(function(name) { return name.toLowerCase().indexOf(typed) >= 0 })
                  }

                  width: parent.width
                  font.family: root.latin
                  font.pixelSize: Sizes.subtitle
                  Keys.onUpPressed: if (root.aiPick < 0) aiKey.forceActiveFocus(); else root.aiPick -= 1
                  Keys.onDownPressed: if (root.aiPick < offered.length - 1) root.aiPick += 1
                  onActiveFocusChanged: if (activeFocus) root.loadModels()
                  onOfferedChanged: root.aiPick = -1
                  onAccepted: if (root.aiPick < 0) root.saveAI(); else root.chooseModel(offered[root.aiPick])
                }

                Rectangle {
                  y: aiModel.height + 4
                  width: parent.width
                  height: modelList.height + 2
                  visible: aiModel.activeFocus && aiModel.offered.length > 0
                  radius: theme.radius
                  color: theme.background
                  border.width: 1
                  border.color: Qt.alpha(theme.foreground, 0.25)

                  ListView {
                    id: modelList
                    x: 1
                    y: 1
                    width: parent.width - (modelScroll.visible ? 10 : 2)
                    height: Math.min(count, 5) * Sizes.row
                    clip: true
                    model: aiModel.offered
                    currentIndex: root.aiPick

                    delegate: RowSurface {
                      id: offer
                      required property int index
                      required property string modelData

                      width: modelList.width
                      height: Sizes.row
                      hasCursor: index === root.aiPick

                      FontText {
                        x: 10
                        anchors.verticalCenter: parent.verticalCenter
                        value: offer.modelData
                        font.pixelSize: Sizes.subtitle
                      }

                      MouseArea {
                        anchors.fill: parent
                        onClicked: root.chooseModel(offer.modelData)
                      }
                    }
                  }

                  ScrollMark {
                    id: modelScroll
                    view: modelList
                    x: parent.width - width - 3
                  }
                }
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: root.aiStatus ? root.aiStatus
                  : !root.ai.base_url ? I18n.t("settings.ai.hint_empty")
                  : I18n.t("settings.ai.hint_saved")
                font.pixelSize: Sizes.bodySmall
                color: root.aiFailed ? theme.urgent : root.dim
              }
            }

            SettingsPage {
              title: I18n.t("settings.subtitles.title")
              field: subtitleLanguageBox

              FontText {
                value: I18n.t("settings.subtitles.language")
                font.pixelSize: Sizes.subtitle
              }

              SelectBox {
                id: subtitleLanguageBox
                width: parent.width
                overlay: settingsDropdownOverlay
                options: root.subtitleLanguageOptions
                currentCode: root.resolvedSubtitleLanguage
                nextItem: subtitleStyle
                onSelected: function(code) { root.saveSubtitleLanguage(code) }
              }

              FontText {
                value: I18n.t("settings.subtitles.style")
                font.pixelSize: Sizes.subtitle
              }

              // Saved as it is chosen.
              Row {
                id: subtitleStyle
                spacing: 6
                Keys.onLeftPressed: root.saveBilingual(false)
                Keys.onRightPressed: root.saveBilingual(true)
                Keys.onSpacePressed: root.saveBilingual(!root.bilingual)
                Keys.onPressed: function(event) {
                  if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
                  if (event.text === "h") { root.saveBilingual(false); event.accepted = true }
                  else if (event.text === "l") { root.saveBilingual(true); event.accepted = true }
                  else if (event.text === "k") { subtitleLanguageBox.forceActiveFocus(); event.accepted = true }
                }
                KeyNavigation.up: subtitleLanguageBox
                KeyNavigation.backtab: subtitleLanguageBox

                Repeater {
                  model: [I18n.t("settings.subtitles.translated_only"), I18n.t("settings.subtitles.bilingual")]

                  RowSurface {
                    id: style
                    required property int index
                    required property string modelData

                    width: styleName.implicitWidth + 24
                    height: Sizes.row
                    current: (index === 1) === root.bilingual
                    border.width: current && subtitleStyle.activeFocus ? 1 : 0
                    border.color: theme.accent

                    FontText {
                      id: styleName
                      anchors.centerIn: parent
                      value: style.modelData
                      font.pixelSize: Sizes.subtitle
                    }

                    MouseArea {
                      anchors.fill: parent
                      onClicked: root.saveBilingual(style.index === 1)
                    }
                  }
                }
              }

              FontText {
                width: parent.width
                wrapMode: Text.Wrap
                value: I18n.t("settings.subtitles.hint")
                font.pixelSize: Sizes.bodySmall
                color: root.dim
              }
            }

            SettingsPage {
              title: I18n.t("settings.shortcuts.title")

              Grid {
                columns: 2
                columnSpacing: 28
                rowSpacing: 16

                Repeater {
                  model: root.shortcuts

                  Column {
                    id: group
                    required property var modelData

                    width: (pages.width - 28) / 2
                    spacing: 4

                    FontText {
                      value: group.modelData.title
                      font.pixelSize: Sizes.bodySmall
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
                          font.pixelSize: Sizes.body
                          color: theme.accent
                        }

                        FontText {
                          id: what
                          x: 84
                          width: parent.width - x
                          wrapMode: Text.Wrap
                          value: shortcut.modelData[1]
                          font.pixelSize: Sizes.body
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      Item {
        id: settingsDropdownOverlay
        anchors.fill: parent
        z: 10
      }
    }

    // MARK: Prompt

    Rectangle {
      anchors.fill: parent
      visible: root.prompt !== null
      color: Qt.alpha(theme.background, 0.7)

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.AllButtons
        onClicked: root.cancel()
        onWheel: function(wheel) {}
      }

      Rectangle {
        anchors.centerIn: parent
        width: Math.min(parent.width - 80, 540)
        height: card.height + 36
        radius: theme.radius
        color: theme.background
        border.color: theme.accent
        border.width: 1

        // A click on the card is not a click beside it.
        MouseArea { anchors.fill: parent }

        Column {
          id: card
          x: 18
          y: 18
          width: parent.width - 36
          spacing: 12

          FontText {
            id: promptTitle
            width: parent.width
            value: root.prompt ? root.prompt.title : ""
            wrapMode: Text.Wrap
            font.pixelSize: Sizes.subtitle
            color: theme.foreground
          }

          InputField {
            id: field
            width: parent.width
            visible: root.prompt !== null && root.prompt.field
            font.family: root.latin
            font.pixelSize: Sizes.subtitle
            onAccepted: root.answer(text)
            Keys.onReturnPressed: root.answer(text)
            Keys.onEnterPressed: root.answer(text)
            Keys.onEscapePressed: root.cancel()
          }

          Item {
            id: choiceBox
            readonly property int maxHeight: Math.max(
              Sizes.row,
              Math.min(
                12 * (Sizes.row + choiceList.spacing) - choiceList.spacing,
                Math.floor(root.height - 80 - promptTitle.height - promptHint.height - 60)
              )
            )
            readonly property int naturalHeight: choiceList.count > 0
              ? choiceList.count * (Sizes.row + choiceList.spacing) - choiceList.spacing
              : 0

            width: parent.width
            height: visible ? Math.min(naturalHeight, maxHeight) : 0
            visible: root.prompt !== null && !!root.prompt.choices

            ListView {
              id: choiceList
              width: parent.width - (choiceScroll.visible ? 8 : 0)
              height: parent.height
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              spacing: 1
              model: root.prompt && root.prompt.choices ? root.prompt.choices : []

              delegate: RowSurface {
                id: choice
                required property int index
                required property var modelData

                width: choiceList.width
                height: Sizes.row
                hasCursor: index === root.promptCursor
                current: choice.modelData.current

                FontText {
                  anchors.left: parent.left
                  anchors.leftMargin: 10
                  anchors.right: checkMark.visible ? checkMark.left : parent.right
                  anchors.rightMargin: checkMark.visible ? 8 : 10
                  anchors.verticalCenter: parent.verticalCenter
                  height: implicitHeight
                  value: choice.modelData.label
                  font.pixelSize: Sizes.subtitle
                  color: choice.modelData.kind === "new" ? theme.accent : theme.foreground
                }

                Text {
                  id: checkMark
                  anchors.right: parent.right
                  anchors.rightMargin: 10
                  anchors.verticalCenter: parent.verticalCenter
                  visible: choice.modelData.current
                  text: "\uf00c"
                  color: theme.accent
                  font.family: root.latin
                  font.pixelSize: Sizes.bodySmall
                }

                MouseArea {
                  anchors.fill: parent
                  onClicked: root.pickChoice(choice.index)
                }
              }
            }

            ScrollMark {
              id: choiceScroll
              view: choiceList
            }
          }

          FontText {
            id: promptHint
            value: root.prompt && root.prompt.choices ? I18n.t("prompt.hint_choices") : I18n.t("prompt.hint_confirm")
            font.pixelSize: Sizes.caption
            color: root.dim
          }
        }
      }
    }
  }
}
