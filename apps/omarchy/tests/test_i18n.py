import json
import os
import re
import sys
import tempfile
import time
import unittest

os.environ["no_proxy"] = "127.0.0.1"
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "backend"))

import article  # noqa: E402
import i18n  # noqa: E402
import languages  # noqa: E402
from main import Reader, _read_later_fallback  # noqa: E402
from test_reader import Server  # noqa: E402


def _load_qml_strings():
    path = os.path.join(HERE, "..", "src", "Strings.js")
    with open(path, encoding="utf-8") as file:
        source = file.read()
    start = source.index("{")
    end = source.rindex("}") + 1
    return json.loads(source[start:end])


class I18nTests(unittest.TestCase):
    def setUp(self):
        self._saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE")}
        for key in self._saved_env:
            os.environ.pop(key, None)
        self.folder = tempfile.TemporaryDirectory()
        self.messages = []
        self.reader = Reader(
            os.path.join(self.folder.name, "data"), os.path.join(self.folder.name, "cache"), "/usr/bin/true",
            self.messages.append,
        )

    def tearDown(self):
        self.reader.store.db.close()
        self.folder.cleanup()
        for key, value in self._saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def ask(self, command, **arguments):
        self.reader.handle(dict(arguments, id=1, cmd=command))
        reply = next(message for message in reversed(self.messages) if message.get("id") == 1)
        self.messages.remove(reply)
        return reply

    def test_ui_language_resolution(self):
        self.assertEqual(languages.system_ui_language({"LANG": "zh_CN.UTF-8"}), "zh-Hans")
        self.assertEqual(languages.system_ui_language({"LANG": "zh_TW.UTF-8"}), "zh-Hans")
        self.assertEqual(languages.system_ui_language({"LANG": "zh_HK.UTF-8"}), "zh-Hans")
        self.assertEqual(languages.system_ui_language({"LANG": "en_US.UTF-8"}), "en")
        self.assertEqual(languages.system_ui_language({"LANG": "fr_FR.UTF-8"}), "en")
        self.assertEqual(languages.system_ui_language({"LANG": "ja_JP.UTF-8"}), "en")
        self.assertEqual(languages.system_ui_language({"LANG": "C"}), "en")
        self.assertEqual(languages.system_ui_language({"LANG": "C.UTF-8"}), "en")
        self.assertEqual(languages.system_ui_language({"LANG": "POSIX"}), "en")
        self.assertEqual(languages.system_ui_language({}), "en")
        self.assertEqual(languages.system_ui_language({"LC_ALL": "C", "LANG": "zh_CN.UTF-8"}), "en")
        self.assertEqual(languages.system_ui_language({"LANGUAGE": "zh_TW:en_US", "LANG": "en_US.UTF-8"}), "zh-Hans")

    def test_default_not_persisted_and_follows_system(self):
        os.environ["LANG"] = "en_US.UTF-8"
        state = self.ask("state")
        self.assertEqual(state["ui_language"], "")
        self.assertEqual(state["system_ui_language"], "en")
        self.assertEqual(state["resolved_ui_language"], "en")
        row = self.reader.store.db.execute("SELECT value FROM settings WHERE key = 'ui.language'").fetchone()
        self.assertIsNone(row)

        os.environ["LANG"] = "zh_TW.UTF-8"
        state = self.ask("state")
        self.assertEqual(state["ui_language"], "")
        self.assertEqual(state["system_ui_language"], "zh-Hans")
        self.assertEqual(state["resolved_ui_language"], "zh-Hans")
        # Subtitle target language stays independent and resolves zh_TW to zh-Hant.
        self.assertEqual(state["system_language"], "zh-Hant")
        row = self.reader.store.db.execute("SELECT value FROM settings WHERE key = 'ui.language'").fetchone()
        self.assertIsNone(row)

    def test_selection_persists_and_rejects_invalid_values(self):
        os.environ["LANG"] = "en_US.UTF-8"
        for bad in ("xx", "zh", "zh-Hant", "en-US", "zh-CN", "ja", None, 123):
            reply = self.ask("ui_language", value=bad)
            self.assertFalse(reply["ok"], bad)
            self.assertEqual(reply["error"], "Unsupported language", bad)
        row = self.reader.store.db.execute("SELECT value FROM settings WHERE key = 'ui.language'").fetchone()
        self.assertIsNone(row)

        reply = self.ask("ui_language", value="zh-Hans")
        self.assertTrue(reply["ok"])
        self.assertEqual(reply["ui_language"], "zh-Hans")
        self.assertEqual(reply["resolved_ui_language"], "zh-Hans")
        self.assertEqual(reply["system_ui_language"], "en")

        # Subtitle language remains independent (still follows system en_US -> en).
        state = self.ask("state")
        self.assertEqual(state["subtitle_language"], "")
        self.assertEqual(state["system_language"], "en")

        # Persists across reopening the reader.
        reopened = Reader(
            os.path.join(self.folder.name, "data"), os.path.join(self.folder.name, "cache"), "/usr/bin/true",
            self.messages.append,
        )
        self.addCleanup(reopened.store.db.close)
        reopened.handle({"id": 1, "cmd": "state"})
        reopened_state = self.messages.pop()
        self.assertEqual(reopened_state["ui_language"], "zh-Hans")
        self.assertEqual(reopened_state["resolved_ui_language"], "zh-Hans")

        # Invalid value now returns Chinese error.
        bad_reply = self.ask("ui_language", value="fr")
        self.assertFalse(bad_reply["ok"])
        self.assertEqual(bad_reply["error"], "不支持的语言")

        # Switching back to "" follows system again.
        follow = self.ask("ui_language", value="")
        self.assertTrue(follow["ok"])
        self.assertEqual(follow["ui_language"], "")
        self.assertEqual(follow["resolved_ui_language"], "en")

    def test_backend_errors_in_both_languages(self):
        os.environ["LANG"] = "en_US.UTF-8"
        self.assertEqual(self.ask("nonsense")["error"], "Unknown command")
        self.assertEqual(self.ask("article", entry=999)["error"], "Article not found")
        self.assertEqual(self.ask("open", url="file:///etc/passwd")["error"], "No link to open")
        self.assertEqual(self.ask("picture", url="file:///etc/passwd")["error"], "Invalid URL")
        self.assertEqual(self.ask("server", url="ftp://example.com")["error"], "Invalid URL")
        self.assertEqual(self.ask("ai", base_url="http://ai.test/v1")["error"], "Model name is required")
        self.assertEqual(self.ask("translate", items=[])["error"], "AI model is not configured")
        self.assertEqual(self.ask("models", base_url="")["error"], "Invalid URL")
        self.assertEqual(self.ask("subtitle_language", value="bad")["error"], "Unsupported language")

        self.ask("ui_language", value="zh-Hans")
        self.assertEqual(self.ask("nonsense")["error"], "未知命令")
        self.assertEqual(self.ask("article", entry=999)["error"], "文章不存在")
        self.assertEqual(self.ask("open", url="file:///etc/passwd")["error"], "没有可以打开的地址")
        self.assertEqual(self.ask("picture", url="file:///etc/passwd")["error"], "地址无效")
        self.assertEqual(self.ask("server", url="ftp://example.com")["error"], "地址无效")
        self.assertEqual(self.ask("ai", base_url="http://ai.test/v1")["error"], "还没有填写模型名")
        self.assertEqual(self.ask("translate", items=[])["error"], "还没有设置 AI 模型")
        self.assertEqual(self.ask("models", base_url="")["error"], "地址无效")
        self.assertEqual(self.ask("subtitle_language", value="bad")["error"], "不支持的语言")

    def test_string_tables_have_matching_keys(self):
        self.assertEqual(set(i18n.STRINGS.keys()), {"zh-Hans", "en"})
        self.assertEqual(set(i18n.STRINGS["zh-Hans"].keys()), set(i18n.STRINGS["en"].keys()))
        for lang, table in i18n.STRINGS.items():
            for key, value in table.items():
                self.assertIsInstance(value, str, (lang, key))
                self.assertTrue(value.strip(), (lang, key))

        qml_tables = _load_qml_strings()
        self.assertEqual(set(qml_tables.keys()), {"zh-Hans", "en"})
        self.assertEqual(set(qml_tables["zh-Hans"].keys()), set(qml_tables["en"].keys()))
        for lang, table in qml_tables.items():
            for key, value in table.items():
                self.assertIsInstance(value, str, (lang, key))
                self.assertTrue(value.strip(), (lang, key))

        # Every I18n.t / I18n.plural / sayKey / sayPlural key referenced in QML must exist in Strings.js.
        src_dir = os.path.join(HERE, "..", "src")
        for name in os.listdir(src_dir):
            if not name.endswith(".qml"):
                continue
            with open(os.path.join(src_dir, name), encoding="utf-8") as file:
                content = file.read()
            for key in re.findall(r'(?:I18n\.t|sayKey)\(\s*"([^"]+)"', content):
                self.assertIn(key, qml_tables["en"], (name, key))
            for key in re.findall(r'(?:I18n\.plural|sayPlural)\(\s*"([^"]+)"', content):
                self.assertIn(key + "_one", qml_tables["en"], (name, key))
                self.assertIn(key + "_other", qml_tables["en"], (name, key))

    def test_read_later_fallback_across_language_switches(self):
        server = Server()
        self.addCleanup(server.close)
        server.cap = 1
        server.save("https://example.com/old", title="Old Saved Title")
        server.save("https://example.com/new", title="New Saved Title")

        # Sync while in Chinese.
        self.ask("ui_language", value="zh-Hans")
        self.ask("server", url=server.url)
        deadline = time.monotonic() + 5
        while self.reader.syncing.locked() or self.reader.sync_wanted.is_set():
            self.assertLess(time.monotonic(), deadline, "sync timed out")
            time.sleep(0.01)

        stored = self.reader.store.entry(-1)["content_html"]
        self.assertEqual(stored, _read_later_fallback(server.url, 1))

        # In Chinese: shows Chinese link and empty plain text (so Y copies title only).
        zh_article = self.ask("article", entry=-1)["article"]
        self.assertEqual(zh_article["text"], "")
        self.assertEqual(article.plain_text(zh_article["blocks"][0]["html"]), "在 NewRSS 上阅读全文")

        # Switch to English: stored value unchanged, displayed link translated, text still empty.
        self.ask("ui_language", value="en")
        en_article = self.ask("article", entry=-1)["article"]
        self.assertEqual(en_article["text"], "")
        self.assertEqual(article.plain_text(en_article["blocks"][0]["html"]), "Read full article on NewRSS")
        self.assertEqual(self.reader.store.entry(-1)["content_html"], stored)

        # Re-sync while in English: stored value stays canonical and text stays empty in both languages.
        server.save("https://example.com/third", title="Third")
        self.reader.sync()
        deadline = time.monotonic() + 5
        while self.reader.syncing.locked() or self.reader.sync_wanted.is_set():
            self.assertLess(time.monotonic(), deadline, "sync timed out")
            time.sleep(0.01)
        self.assertEqual(self.reader.store.entry(-1)["content_html"], stored)
        self.assertEqual(self.ask("article", entry=-1)["article"]["text"], "")
        self.ask("ui_language", value="zh-Hans")
        zh_again = self.ask("article", entry=-1)["article"]
        self.assertEqual(zh_again["text"], "")
        self.assertEqual(article.plain_text(zh_again["blocks"][0]["html"]), "在 NewRSS 上阅读全文")

    def test_refresh_error_is_localized_without_deadlock(self):
        server = Server()
        self.addCleanup(server.close)
        self.ask("ui_language", value="en")
        feed_id = self.reader.store.insert_feed(server.url + "/p.txt", "Broken", None, "")
        self.reader.refresh(feed_id=feed_id, wait=True)
        (feed,) = self.ask("state")["feeds"]
        self.assertEqual(feed["error"], "Not a valid feed")

        self.ask("ui_language", value="zh-Hans")
        self.reader.refresh(feed_id=feed_id, wait=True)
        (feed,) = self.ask("state")["feeds"]
        self.assertEqual(feed["error"], "不是有效的订阅源")


if __name__ == "__main__":
    unittest.main()
