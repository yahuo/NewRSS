pragma Singleton
import QtQuick
import "Strings.js" as Strings

// Interface language state and string lookup. `lang` is updated exclusively
// from the Python backend's resolved_ui_language so Python and QML never disagree.
QtObject {
  id: root

  property string lang: "en"
  readonly property bool isZh: lang === "zh-Hans"
  readonly property var catalog: isZh ? Strings.TABLES["zh-Hans"] : Strings.TABLES["en"]
  readonly property var englishMonths: ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

  function t(key, params) {
    var text = catalog[key]
    if (text === undefined) text = Strings.TABLES["en"][key]
    if (text === undefined) return key
    if (!params) return text
    var result = text
    for (var name in params) {
      result = result.split("{" + name + "}").join(String(params[name]))
    }
    return result
  }

  function plural(baseKey, count, params) {
    var key = baseKey + (count === 1 ? "_one" : "_other")
    var merged = { count: count }
    if (params) {
      for (var name in params) merged[name] = params[name]
    }
    return t(key, merged)
  }

  function pad2(n) {
    return n < 10 ? "0" + n : String(n)
  }

  // Relative time and date formatting without relying on system locales.
  function ago(time, from) {
    if (!time) return ""
    var seconds = from - time
    if (seconds < 3600) return plural("time.min_ago", Math.max(1, Math.floor(seconds / 60)))
    if (seconds < 86400) return plural("time.hour_ago", Math.floor(seconds / 3600))
    if (seconds < 86400 * 7) return plural("time.day_ago", Math.floor(seconds / 86400))
    var date = new Date(time * 1000)
    var sameYear = date.getFullYear() === new Date(from * 1000).getFullYear()
    if (isZh) {
      var md = (date.getMonth() + 1) + "月" + date.getDate() + "日"
      return sameYear ? md : date.getFullYear() + "年" + md
    }
    var enMd = englishMonths[date.getMonth()] + " " + date.getDate()
    return sameYear ? enMd : enMd + ", " + date.getFullYear()
  }

  function dateTime(time) {
    if (!time) return ""
    var date = new Date(time * 1000)
    var hm = pad2(date.getHours()) + ":" + pad2(date.getMinutes())
    if (isZh) {
      return date.getFullYear() + "-" + pad2(date.getMonth() + 1) + "-" + pad2(date.getDate()) + " " + hm
    }
    return englishMonths[date.getMonth()] + " " + date.getDate() + ", " + date.getFullYear() + " " + hm
  }
}
