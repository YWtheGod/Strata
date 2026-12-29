"""serve/test_nc_endpoint.py - the /NC address is the same server, one level deeper.

`http://host:port` answers the OpenAI and Anthropic APIs. `http://host:port/NC` answers the same API, route for route:
the page, /v1/models, /health, /v1/chat/completions, /v1/messages, the /v1/v1 alias, and the same 404 for a route that
does not exist. The prefix is taken off before any route looks at the path, so nothing below it has to know about it.

What differs is one thing, keyed on the /NC prefix: the thinking (off, whatever level the client asked for, on every
route that answers with the model's own text). Everything else is the plain address's - the request goes to the engine
as the same `GEN` / `GENI` and leans on the same conversation cache, so an /NC request is cached like any other. The
tests check that the two addresses answer the same routes, that both ask the engine the same word, and that an /NC
answer is the one the plain address gives a client that asks for the thinking off - never a hidden thinking of its own.

    python -m unittest serve.test_nc_endpoint -v
"""
from __future__ import annotations

import http.client
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from serve import server as srv                                    # noqa: E402  (to run a fake engine process)
from serve.frontend import ChatTemplate  # noqa: E402
from serve.server import ByteTokenizer, MockEngine, Service, StrataEngine, serve  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]

REPLY = "<think>\nhm\n</think>\n\nhello from the mock"


class NcEndpoint(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tok = ByteTokenizer()
        cls.engine = MockEngine(tok, REPLY, max_context=4096)
        cls.svc = Service(cls.engine, tok, ChatTemplate(ROOT / "serve/chat_template.jinja"))
        cls.httpd = serve(cls.svc, port=0)
        cls.port = cls.httpd.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def call(self, method, path, body=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        try:
            headers = {"Content-Type": "application/json"} if body is not None else {}
            c.request(method, path, body=None if body is None else json.dumps(body).encode(), headers=headers)
            r = c.getresponse()
            raw = r.read()
            try:
                parsed = json.loads(raw or b"{}")
            except ValueError:
                parsed = raw.decode("utf-8", "replace")
            return r.status, parsed
        finally:
            c.close()

    def body(self, **extra):
        return {"model": "strata", "messages": [{"role": "user", "content": "hi"}], "max_tokens": 32} | extra

    def prompt_after(self, path, body):
        """The prompt ids the engine was handed for this request."""
        self.assertEqual(self.call("POST", path, body)[0], 200, path)
        return list(self.engine.last_prompt)

    # ------------------------------------------------------------------ the same routes, both addresses
    def test_the_page_answers_on_both(self):
        plain = self.call("GET", "/")
        nc = self.call("GET", "/NC")
        self.assertEqual(plain[0], 200)
        self.assertEqual(nc[0], 200)
        self.assertEqual(nc[1], plain[1])

    def test_models_health_and_status_answer_the_same(self):
        for path in ("/v1/models", "/health", "/status", "/v1/status"):
            self.assertEqual(self.call("GET", "/NC" + path), self.call("GET", path), path)

    # ------------------------------------------------------------------ /NC answers without the thinking
    def test_a_chat_completion_is_answered_without_thinking(self):
        """/NC is the plain address's answer to a request that asks for "none" - not the answer to thinking "high"."""
        off = self.call("POST", "/v1/chat/completions", self.body(reasoning_effort="none"))
        nc = self.call("POST", "/NC/v1/chat/completions", self.body(reasoning_effort="high"))
        self.assertEqual(off[0], 200)
        self.assertEqual(nc[0], 200)
        self.assertEqual(nc[1]["choices"][0]["message"], off[1]["choices"][0]["message"])
        self.assertNotIn("reasoning_content", nc[1]["choices"][0]["message"])

    def test_the_plain_address_still_thinks(self):
        plain = self.call("POST", "/v1/chat/completions", self.body(reasoning_effort="high"))
        self.assertTrue(plain[1]["choices"][0]["message"].get("reasoning_content"),
                        "the mock's thinking did not come back on the plain address")

    def test_the_nc_prompt_is_the_thinking_off_prompt(self):
        """A level the client names cannot turn it back on: the prompt /NC reads is the template's own "off" render."""
        prompts = {"plain": self.prompt_after("/v1/chat/completions", self.body()),
                   "off": self.prompt_after("/v1/chat/completions", self.body(reasoning_effort="none")),
                   "nc": self.prompt_after("/NC/v1/chat/completions", self.body(reasoning_effort="high"))}
        self.assertNotEqual(prompts["plain"], prompts["off"], "the thinking changes the prompt")
        self.assertEqual(prompts["nc"], prompts["off"])

    def test_a_streamed_answer_arrives_without_thinking(self):
        def stream(path, **extra):
            c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
            try:
                c.request("POST", path, body=json.dumps(self.body(stream=True, **extra)).encode(),
                          headers={"Content-Type": "application/json"})
                r = c.getresponse()
                chunks = [line for line in r.read().decode().splitlines() if line.startswith("data:")]
                return r.status, chunks
            finally:
                c.close()

        text = lambda chunks: "".join(json.loads(c[5:])["choices"][0]["delta"].get("content", "")
                                      for c in chunks if '"delta"' in c)
        off = stream("/v1/chat/completions", reasoning_effort="none")
        nc = stream("/NC/v1/chat/completions", reasoning_effort="high")
        self.assertEqual(off[0], nc[0])
        self.assertTrue(nc[1], "no deltas came back on /NC")
        self.assertEqual(text(nc[1]), text(off[1]))
        self.assertFalse([c for c in nc[1] if '"reasoning_content"' in c], "the /NC stream reasoned")

    def test_a_client_cannot_turn_the_thinking_back_on(self):
        """The level is "none" in every shape a client names one, the vLLM convention's chat_template_kwargs too."""
        off = self.call("POST", "/v1/chat/completions", self.body(reasoning_effort="none"))
        nc = self.call("POST", "/NC/v1/chat/completions",
                       self.body(reasoning_effort="high",
                                 chat_template_kwargs={"enable_thinking": True, "reasoning_effort": "high"}))
        self.assertEqual(nc[1]["choices"][0]["message"], off[1]["choices"][0]["message"])

    def test_the_anthropic_route_answers_without_thinking(self):
        body = {"model": "strata", "max_tokens": 64, "messages": [{"role": "user", "content": "hi"}]}
        off = self.call("POST", "/v1/messages", body | {"thinking": {"type": "disabled"}})
        nc = self.call("POST", "/NC/v1/messages", body | {"thinking": {"type": "enabled", "budget_tokens": 2048},
                                                          "output_config": {"effort": "high"}})
        self.assertEqual(off[0], 200)
        self.assertEqual(nc[0], 200)
        kinds = lambda r: [b["type"] for b in r["content"]]
        self.assertNotIn("thinking", kinds(nc[1]), "an /NC answer carried a thinking block")
        self.assertEqual(kinds(nc[1]), kinds(off[1]))
        answer = lambda r: "".join(b["text"] for b in r["content"] if b["type"] == "text")
        self.assertEqual(answer(nc[1]), answer(off[1]))

    def test_the_anthropic_token_count_is_the_thinking_off_count(self):
        """Claude Code asks for its context figures: on /NC the count is of the prompt that address reads."""
        body = {"model": "strata", "messages": [{"role": "user", "content": "hi"}]}
        off = self.call("POST", "/v1/messages/count_tokens", body | {"thinking": {"type": "disabled"}})
        nc = self.call("POST", "/NC/v1/messages/count_tokens", body)
        self.assertEqual(nc[0], 200)
        self.assertEqual(nc[1]["input_tokens"], off[1]["input_tokens"])

    def test_the_responses_route_answers_without_thinking(self):
        body = {"model": "strata", "input": "hi", "max_output_tokens": 32}
        off = self.call("POST", "/v1/responses", body | {"reasoning": {"effort": "none"}})
        nc = self.call("POST", "/NC/v1/responses", body | {"reasoning": {"effort": "high"}})
        self.assertEqual(off[0], 200)
        self.assertEqual(nc[0], 200)
        kinds = lambda r: [item["type"] for item in r["output"]]
        self.assertNotIn("reasoning", kinds(nc[1]), "an /NC response carried a reasoning item")
        self.assertEqual(kinds(nc[1]), kinds(off[1]))

    def test_the_v1_alias_still_works_under_the_prefix(self):
        body = {"model": "strata", "max_tokens": 32, "messages": [{"role": "user", "content": "hi"}]}
        self.assertEqual(self.call("POST", "/v1/v1/messages", body)[0], 200)
        alias = self.call("POST", "/NC/v1/v1/messages", body)
        self.assertEqual(alias[0], 200)
        self.assertNotIn("thinking", [b["type"] for b in alias[1]["content"]], "the alias reasoned on /NC")

    def test_an_unknown_route_404s_the_same_way(self):
        self.assertEqual(self.call("GET", "/NC/not-a-route"), self.call("GET", "/not-a-route"))

    def test_a_model_route_under_the_prefix_still_reaches_its_route(self):
        self.assertEqual(self.call("GET", "/NC/v1/models/strata"), self.call("GET", "/v1/models/strata"))


FAKE_ENGINE = r'''import pathlib, sys
log = pathlib.Path(sys.argv[sys.argv.index("--log") + 1])
print("READY 4096 stop", flush=True)
for line in sys.stdin:
    if line.startswith("QUIT"):
        break
    parts = line.split()
    if not parts or parts[0] not in ("GEN", "GENI", "BGEN"):
        continue
    with log.open("a", encoding="utf-8") as f:
        f.write(parts[0] + "\n")
    print("T 104", flush=True)
    print("DONE 1 5 1.0 1.0 stop", flush=True)
'''


class NcWordOnTheLine(unittest.TestCase):
    """The word reaches a real engine process: both addresses ask the same `GEN` - /NC has no no-cache form any more,
    it differs from the plain address only in the thinking.  The fake engine says no batch slots (READY without
    "batch"), so every request takes the solo path - the batch path keeps its BGEN line."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        script, self.log = root / "fake_strata.py", root / "words.log"
        script.write_text(FAKE_ENGINE, encoding="utf-8")
        real = srv.subprocess.Popen
        with mock.patch.object(srv.subprocess, "Popen",
                               lambda cmd, **kw: real([sys.executable, str(script), *cmd[1:]], **kw)):
            self.engine = StrataEngine("strata", ["--log", str(self.log)])
        self.addCleanup(self.engine.close)
        tok = ByteTokenizer()
        self.svc = Service(self.engine, tok, ChatTemplate(ROOT / "serve/chat_template.jinja"))
        self.httpd = serve(self.svc, port=0)
        self.port = self.httpd.server_address[1]
        self.addCleanup(self.httpd.server_close)            # cleanups run LIFO: close the socket after the loop stops
        self.addCleanup(self.httpd.shutdown)

    def ask(self, path, body=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=60)
        try:
            c.request("POST", path, body=json.dumps(body or {"model": "m", "max_tokens": 2, "reasoning_effort": "none",
                                                             "messages": [{"role": "user", "content": "hi"}]}).encode(),
                      headers={"Content-Type": "application/json"})
            r = c.getresponse()
            r.read()
            return r.status
        finally:
            c.close()

    def words(self):
        return self.log.read_text(encoding="utf-8").split() if self.log.exists() else []

    def test_both_addresses_ask_the_engine_the_same_word(self):
        for path in ("/v1/chat/completions", "/NC/v1/chat/completions", "/v1/chat/completions",
                     "/NC/v1/messages", "/v1/messages"):
            self.assertEqual(self.ask(path), 200, path)
        self.assertEqual(self.words(), ["GEN"] * 5,
                         "the word the engine was handed, in order: /NC leans on the cache like the plain address")


if __name__ == "__main__":
    unittest.main()
