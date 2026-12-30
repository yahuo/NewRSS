import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# The test server is local: no proxy between it and the backend.
os.environ["no_proxy"] = "127.0.0.1"
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "backend"))

import languages  # noqa: E402
from main import Reader  # noqa: E402

LINES = [{"id": "s1", "text": "Hello."}, {"id": "s2", "text": "Two\nlines"}, {"id": "s3", "text": "Bye."}]


class Service:
    """An OpenAI-compatible service on a local port: answers with `reply` as
    the model's text and with `models` as its list of models, or with `status`."""

    def __init__(self):
        self.reply = ""
        self.models = {"data": []}
        self.status = 200
        self.moved = None  # where it sends a request for its models on to
        self.requests = []  # (path, Authorization, body)
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                owner.requests.append((self.path, self.headers["Authorization"], None))
                if owner.moved:
                    self.send_response(302)
                    self.send_header("Location", owner.moved)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.answer(owner.models)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.requests.append((self.path, self.headers["Authorization"], body))
                self.answer({"choices": [{"message": {"role": "assistant", "content": owner.reply}}]})

            def answer(self, answer):
                data = json.dumps(answer if owner.status == 200 else {"error": "refused"}).encode()
                self.send_response(owner.status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d/v1" % self.http.server_port
        threading.Thread(target=self.http.serve_forever, daemon=True).start()

    def close(self):
        self.http.shutdown()
        self.http.server_close()


class TranslationTests(unittest.TestCase):
    def setUp(self):
        self._saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE")}
        for key in self._saved_env:
            os.environ.pop(key, None)
        os.environ["LANG"] = "zh_CN.UTF-8"
        self.folder = tempfile.TemporaryDirectory()
        self.service = Service()
        self.messages = []
        self.reader = Reader(
            os.path.join(self.folder.name, "data"), os.path.join(self.folder.name, "cache"), "/usr/bin/true",
            self.messages.append,
        )

    def tearDown(self):
        self.service.close()
        self.reader.store.db.close()
        self.folder.cleanup()
        for key, value in self._saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def ask(self, command, **arguments):
        self.reader.handle(dict(arguments, id=1, cmd=command))
        return self.messages.pop()

    def test_the_service_is_a_setting(self):
        empty = {"base_url": "", "api_key": "", "model": ""}
        self.assertEqual(self.ask("state")["ai"], empty)
        self.assertEqual(self.ask("translate", items=LINES)["error"], "还没有设置 AI 模型")
        self.assertEqual(self.ask("ai", base_url="ai.test", model="small")["error"], "地址无效")
        self.assertEqual(self.ask("ai", base_url="http://ai.test/v1")["error"], "还没有填写模型名")
        self.assertEqual(self.ask("state")["ai"], empty)
        saved = {"base_url": "http://ai.test/v1", "api_key": "key", "model": "small"}
        self.assertEqual(self.ask("ai", base_url=" http://ai.test/v1/ ", api_key=" key\n", model=" small ")["ai"], saved)
        self.assertEqual(self.ask("state")["ai"], saved)
        self.assertEqual(self.ask("ai", base_url="", api_key="", model="")["ai"], empty)
        self.assertEqual(self.ask("state")["ai"], empty)

    def test_the_subtitle_style_is_a_setting(self):
        self.assertIs(self.ask("state")["bilingual"], False)
        self.assertIs(self.ask("bilingual", value=True)["bilingual"], True)
        self.assertIs(self.ask("state")["bilingual"], True)
        self.assertIs(self.ask("bilingual", value=False)["bilingual"], False)
        self.assertIs(self.ask("state")["bilingual"], False)

    def test_system_language_parsing(self):
        self.assertEqual(languages.system_language({"LANG": "zh_CN.UTF-8"}), "zh-Hans")
        self.assertEqual(languages.system_language({"LANG": "zh_SG.UTF-8"}), "zh-Hans")
        self.assertEqual(languages.system_language({"LANG": "zh_TW.UTF-8"}), "zh-Hant")
        self.assertEqual(languages.system_language({"LANG": "zh_HK.UTF-8"}), "zh-Hant")
        self.assertEqual(languages.system_language({"LANG": "zh_MO.UTF-8"}), "zh-Hant")
        self.assertEqual(languages.system_language({"LANG": "zh_Hant_CN.UTF-8"}), "zh-Hant")
        self.assertEqual(languages.system_language({"LANG": "en_US.UTF-8"}), "en")
        self.assertEqual(languages.system_language({"LANG": "ja_JP.UTF-8"}), "ja")
        self.assertEqual(languages.system_language({"LANG": "ko_KR.UTF-8"}), "ko")
        self.assertEqual(languages.system_language({"LANG": "fr_FR.UTF-8"}), "fr")
        self.assertEqual(languages.system_language({"LANG": "de_DE.UTF-8"}), "de")
        self.assertEqual(languages.system_language({"LANG": "es_ES.UTF-8@euro"}), "es")
        self.assertEqual(languages.system_language({"LANG": "pt_BR.UTF-8"}), "pt")
        self.assertEqual(languages.system_language({"LANG": "ru_RU.UTF-8"}), "ru")
        self.assertEqual(languages.system_language({"LANG": "sv_SE.UTF-8"}), "en")
        self.assertEqual(languages.system_language({"LANG": "C"}), "en")
        self.assertEqual(languages.system_language({"LANG": "C.UTF-8"}), "en")
        self.assertEqual(languages.system_language({"LANG": "POSIX"}), "en")
        self.assertEqual(languages.system_language({}), "en")
        self.assertEqual(
            languages.system_language({"LC_ALL": "ko_KR.UTF-8", "LC_MESSAGES": "ja_JP.UTF-8", "LANG": "zh_CN.UTF-8"}),
            "ko",
        )
        self.assertEqual(
            languages.system_language({"LC_MESSAGES": "ja_JP.UTF-8", "LANG": "zh_CN.UTF-8"}),
            "ja",
        )
        self.assertEqual(
            languages.system_language({"LANG": "zh_CN.UTF-8", "LANGUAGE": "sv_SE:fr_FR:de_DE"}),
            "fr",
        )
        self.assertEqual(
            languages.system_language({"LC_ALL": "C", "LANG": "zh_CN.UTF-8", "LANGUAGE": "ja_JP"}),
            "en",
        )
        self.assertEqual(
            languages.system_language({"LANG": "zh_CN.UTF-8", "LANGUAGE": "sv_SE:C:ja_JP"}),
            "en",
        )
        self.assertEqual(languages.system_language({"LANGUAGE": "de_DE"}), "de")

    def test_subtitle_language_setting_and_persistence(self):
        # Default follows system without writing anything into the settings table.
        state = self.ask("state")
        self.assertEqual(state["subtitle_language"], "")
        self.assertIn(state["system_language"], languages.NAMES)
        row = self.reader.store.db.execute("SELECT value FROM settings WHERE key = 'subtitles.language'").fetchone()
        self.assertIsNone(row)

        # Invalid language codes are rejected without changing stored state.
        for bad in ("xx", "zh", "en-US", "zh-CN", None, 123):
            reply = self.ask("subtitle_language", value=bad)
            self.assertFalse(reply["ok"])
            self.assertEqual(reply["error"], "不支持的语言")
        self.assertEqual(self.ask("state")["subtitle_language"], "")

        # Valid selection persists across restarts.
        self.assertEqual(self.ask("subtitle_language", value="ja")["subtitle_language"], "ja")
        self.assertEqual(self.ask("state")["subtitle_language"], "ja")
        reopened = Reader(
            os.path.join(self.folder.name, "data"), os.path.join(self.folder.name, "cache"), "/usr/bin/true",
            self.messages.append,
        )
        self.addCleanup(reopened.store.db.close)
        reopened.handle({"id": 1, "cmd": "state"})
        self.assertEqual(self.messages.pop()["subtitle_language"], "ja")

        # Empty string switches back to following the system.
        self.assertEqual(self.ask("subtitle_language", value="")["subtitle_language"], "")
        self.assertEqual(self.ask("state")["subtitle_language"], "")

    def test_system_language_changes_when_unset(self):
        self.ask("ai", base_url=self.service.url, model="small")
        saved_env = {k: os.environ.get(k) for k in ("LC_ALL", "LC_MESSAGES", "LANG", "LANGUAGE")}
        try:
            for key in saved_env:
                os.environ.pop(key, None)
            os.environ["LANG"] = "zh_TW.UTF-8"
            self.assertEqual(self.ask("state")["system_language"], "zh-Hant")
            self.service.reply = '{"id":"s1","text":"你好。"}'
            self.ask("translate", items=LINES[:1])
            self.assertIn("繁體中文", self.service.requests[-1][2]["messages"][0]["content"])

            os.environ["LANG"] = "en_US.UTF-8"
            self.assertEqual(self.ask("state")["system_language"], "en")
            self.service.reply = '{"id":"s1","text":"Hello."}'
            self.ask("translate", items=LINES[:1])
            self.assertIn("English", self.service.requests[-1][2]["messages"][0]["content"])

            row = self.reader.store.db.execute("SELECT value FROM settings WHERE key = 'subtitles.language'").fetchone()
            self.assertIsNone(row)
        finally:
            for key, value in saved_env.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def test_the_models_of_a_service(self):
        # Of the service as typed, which need not be the one that is saved.
        self.service.models = {"object": "list", "data": [{"id": "small"}, {"id": "large"}, {"id": "small"}]}
        self.assertEqual(
            self.ask("models", base_url=" %s/ " % self.service.url, api_key=" secret ")["models"], ["large", "small"]
        )
        self.assertEqual(self.service.requests[-1], ("/v1/models", "Bearer secret", None))
        self.assertEqual(self.ask("models", base_url=self.service.url)["models"], ["large", "small"])
        self.assertIsNone(self.service.requests[-1][1])
        self.assertEqual(self.ask("models", base_url="")["error"], "地址无效")
        self.service.models = {"models": ["small"]}
        self.assertEqual(self.ask("models", base_url=self.service.url)["error"], "服务器的回复无效")
        self.service.status = 404
        self.assertEqual(self.ask("models", base_url=self.service.url)["error"], "HTTP 404")

    def test_translating(self):
        self.ask("ai", base_url=self.service.url, api_key="secret", model="small")
        self.ask("subtitle_language", value="zh-Hans")
        # A line each, the way the model is asked to answer. What it adds around them is left out.
        self.service.reply = "\n".join([
            "```json", '{"id":"s1","text":"你好。"}', '{"id":"s2","text":"两\\n行"}', '{"id":"s9","text":"多余"}',
            '{"id":"s1","text":"重复"}', "```",
        ])
        self.assertEqual(self.ask("translate", items=LINES)["translations"], {"s1": "你好。", "s2": "两\n行"})
        path, key, body = self.service.requests[-1]
        self.assertEqual((path, key, body["model"]), ("/v1/chat/completions", "Bearer secret", "small"))
        system, user = body["messages"]
        self.assertEqual((system["role"], user["role"]), ("system", "user"))
        self.assertIn("简体中文", system["content"])
        self.assertNotIn("中文译文", system["content"])
        self.assertEqual(json.loads(user["content"]), LINES)
        # Switching target language updates the prompt accordingly.
        self.ask("subtitle_language", value="ja")
        self.service.reply = '{"id":"s1","text":"こんにちは。"}'
        self.assertEqual(self.ask("translate", items=LINES[:1])["translations"], {"s1": "こんにちは。"})
        ja_prompt = self.service.requests[-1][2]["messages"][0]["content"]
        self.assertIn("日本語", ja_prompt)
        self.assertNotIn("简体中文", ja_prompt)
        # Explicit language parameter is validated and honored.
        self.service.reply = '{"id":"s1","text":"Bonjour."}'
        self.assertEqual(self.ask("translate", items=LINES[:1], language="fr")["translations"], {"s1": "Bonjour."})
        self.assertIn("Français", self.service.requests[-1][2]["messages"][0]["content"])
        self.assertEqual(self.ask("translate", items=LINES[:1], language="invalid")["error"], "不支持的语言")
        # An array, on one line or on several.
        self.service.reply = '[{"id":"s1","text":"一"}, {"id":"s3","text":"三"}]'
        self.assertEqual(self.ask("translate", items=LINES)["translations"], {"s1": "一", "s3": "三"})
        self.service.reply = '[\n  {"id":"s1","text":"一"},\n  {"id":"s2","text":"二"}\n]'
        self.assertEqual(self.ask("translate", items=LINES)["translations"], {"s1": "一", "s2": "二"})

    def test_no_key_is_sent_when_there_is_none(self):
        self.ask("ai", base_url=self.service.url, model="small")
        self.service.reply = '{"id":"s1","text":"你好。"}'
        self.assertEqual(self.ask("translate", items=LINES[:1])["translations"], {"s1": "你好。"})
        self.assertIsNone(self.service.requests[-1][1])

    def test_the_key_goes_to_the_service_only(self):
        # Not on to the address the service redirects to.
        other = Service()
        self.addCleanup(other.close)
        other.models = {"data": [{"id": "small"}]}
        self.service.moved = other.url + "/models"
        self.assertEqual(self.ask("models", base_url=self.service.url, api_key="secret")["models"], ["small"])
        self.assertEqual(self.service.requests[-1][1], "Bearer secret")
        self.assertEqual(other.requests[-1], ("/v1/models", None, None))
        # And not into what the user reads when it cannot be sent.
        self.assertEqual(
            self.ask("models", base_url=self.service.url, api_key="sec\nret")["error"], "API Key 里有无法发送的字符"
        )

    def test_a_service_that_fails(self):
        self.ask("ai", base_url=self.service.url, api_key="secret", model="small")
        self.service.reply = "对不起，我不能翻译。"
        self.assertEqual(self.ask("translate", items=LINES)["error"], "服务器的回复无效")
        self.service.reply = '{"id":"other","text":"你好。"}\n{"id":"s1","text":7}'
        self.assertEqual(self.ask("translate", items=LINES)["error"], "服务器的回复无效")
        self.service.status = 401
        self.assertEqual(self.ask("translate", items=LINES)["error"], "HTTP 401")


if __name__ == "__main__":
    unittest.main()
