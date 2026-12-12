"""Tests for model-name handling: the default serves the loaded model under any asked name (local change,
replaces #6621's rejection of mismatched catalog IDs); --strict-model mode still rejects unknown IDs."""
from __future__ import annotations

import json
import sys
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from serve.server import ChatTemplate, Service, serve
from serve.test_server import ByteTokenizer, CTX, MockEngine


class InklingModelRoutingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tok = ByteTokenizer()
        cls.svc = Service(
            MockEngine(tok, "</think>\n\nok", max_context=CTX),
            tok,
            ChatTemplate(ROOT / "serve/chat_template.jinja"),
            model_name="iq3_xxs",
        )
        cls.svc.set_aliases(["qwen3.8-flash-next-iq3_xxs"])
        cls.httpd = serve(cls.svc, port=0)
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def _post(self, path: str, body: dict):
        req = urllib.request.Request(
            self.base + path,
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status, json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode())

    def _strict(self, fn):
        prev = self.svc.strict_model
        self.svc.strict_model = True
        try:
            fn()
        finally:
            self.svc.strict_model = prev

    def test_cross_family_strata_id_served_by_default(self):
        """The default: asking for inkling-2-mini-sq-10 while Qwen iq3_xxs is loaded answers with the loaded
        model on all three routes - the asked name is ignored."""
        msgs = [{"role": "user", "content": "hi"}]
        code, body = self._post(
            "/v1/chat/completions",
            {"model": "inkling-2-mini-sq-10", "messages": msgs, "max_tokens": 8},
        )
        self.assertEqual(code, 200, body)
        self.assertEqual(body["model"], "iq3_xxs")

        code2, body2 = self._post(
            "/v1/messages",
            {"model": "hy4-flash-q4_k_xl", "messages": msgs, "max_tokens": 8},
        )
        self.assertEqual(code2, 200, body2)

        code3, body3 = self._post(
            "/v1/responses",
            {"model": "inkling-2-mini-sq-15", "input": "hi", "max_output_tokens": 8},
        )
        self.assertEqual(code3, 200, body3)

    def test_cross_family_strata_id_rejected_in_strict_mode(self):
        """strict_model: requesting inkling-2-mini-sq-10 while Qwen iq3_xxs is loaded returns 404 model_not_found."""
        def check():
            msgs = [{"role": "user", "content": "hi"}]
            code, body = self._post(
                "/v1/chat/completions",
                {"model": "inkling-2-mini-sq-10", "messages": msgs, "max_tokens": 8},
            )
            self.assertEqual(code, 404)
            self.assertEqual(body["error"]["code"], "model_not_found")
            self.assertEqual(body["error"]["param"], "model")
            self.assertIn("inkling-2-mini-sq-10", body["error"]["message"])
            self.assertIn("iq3_xxs", body["error"]["message"])

            code2, body2 = self._post(
                "/v1/messages",
                {"model": "hy4-flash-q4_k_xl", "messages": msgs, "max_tokens": 8},
            )
            self.assertEqual(code2, 404)
            self.assertEqual(body2["error"]["code"], "model_not_found")

            code3, body3 = self._post(
                "/v1/responses",
                {"model": "inkling-2-mini-sq-15", "input": "hi", "max_output_tokens": 8},
            )
            self.assertEqual(code3, 404)
            self.assertEqual(body3["error"]["code"], "model_not_found")
        self._strict(check)

    def test_other_catalog_size_names_served_by_default(self):
        """The default: another size of the same family (iq3_s while iq3_xxs is loaded) is served by the loaded
        model on all three routes - the asked name is ignored."""
        def check(asked):
            msgs = [{"role": "user", "content": "hi"}]
            for path, body in (("/v1/chat/completions", {"messages": msgs, "max_tokens": 8}),
                               ("/v1/messages", {"messages": msgs, "max_tokens": 8}),
                               ("/v1/responses", {"input": "hi", "max_output_tokens": 8})):
                code, resp = self._post(path, {"model": asked, **body})
                self.assertEqual(code, 200, f"{asked} {path}: {resp}")
                if path == "/v1/chat/completions":
                    self.assertEqual(resp["model"], "iq3_xxs")
        for asked in ("iq3_s", "q2_0", "UD-Q4_K_XL", "ud-iq4_xs-v31", "sq-15", "iq2_xs"):
            check(asked)

    def test_other_catalog_size_names_rejected_6778_in_strict_mode(self):
        """#6778 under strict_model: another size of the same family (iq3_s while iq3_xxs is loaded) is a different
        model: 404 naming the loaded one, on all three routes - not the loaded model's answer."""
        def check(asked):
            msgs = [{"role": "user", "content": "hi"}]
            for path, body in (("/v1/chat/completions", {"messages": msgs, "max_tokens": 8}),
                               ("/v1/messages", {"messages": msgs, "max_tokens": 8}),
                               ("/v1/responses", {"input": "hi", "max_output_tokens": 8})):
                code, resp = self._post(path, {"model": asked, **body})
                self.assertEqual(code, 404, f"{asked} {path}: {resp}")
                self.assertEqual(resp["error"]["code"], "model_not_found")
                self.assertIn(asked, resp["error"]["message"])
                self.assertIn("iq3_xxs", resp["error"]["message"])
        for asked in ("iq3_s", "q2_0", "UD-Q4_K_XL", "ud-iq4_xs-v31", "sq-15", "iq2_xs"):
            self._strict(lambda asked=asked: check(asked))

    def test_family_prefixed_name_of_the_loaded_size_accepted_6778(self):
        """"qwen3.8-flash-next-iq3_xxs" is the loaded "iq3_xxs" (also when it is not a configured alias)."""
        msgs = [{"role": "user", "content": "hi"}]
        code, body = self._post("/v1/chat/completions",
                                {"model": "Qwen3.8-Flash-Next-IQ3_XXS", "messages": msgs, "max_tokens": 8})
        self.assertEqual(code, 200, body)

    def test_loaded_model_alias_and_generic_names_accepted(self):
        msgs = [{"role": "user", "content": "hi"}]
        for asked, want in (
            ("iq3_xxs", "iq3_xxs"),
            ("qwen3.8-flash-next-iq3_xxs", "qwen3.8-flash-next-iq3_xxs"),
            ("gpt-4", "iq3_xxs"),
            ("something-else", "iq3_xxs"),
        ):
            code, body = self._post(
                "/v1/chat/completions",
                {"model": asked, "messages": msgs, "max_tokens": 8},
            )
            self.assertEqual(code, 200, f"asked={asked} body={body}")
            self.assertEqual(body["model"], want)

    def test_strict_model_rejects_arbitrary_unknown_names(self):
        msgs = [{"role": "user", "content": "hi"}]
        prev = self.svc.strict_model
        self.svc.strict_model = True
        try:
            code, body = self._post(
                "/v1/chat/completions",
                {"model": "diagnostic-nonexistent-model-47291", "messages": msgs, "max_tokens": 8},
            )
            self.assertEqual(code, 404)
            self.assertEqual(body["error"]["code"], "model_not_found")

            code_ok, body_ok = self._post(
                "/v1/chat/completions",
                {"model": "iq3_xxs", "messages": msgs, "max_tokens": 8},
            )
            self.assertEqual(code_ok, 200)
            self.assertEqual(body_ok["model"], "iq3_xxs")
        finally:
            self.svc.strict_model = prev


if __name__ == "__main__":
    unittest.main()
