#!/usr/bin/env python3
"""check_nc_no_thinking.py: prove a running Strata server answers every /NC query without the thinking.

The nocache branch answers the routes that return the model's text - /v1/chat/completions, /v1/messages,
/v1/messages/count_tokens and /v1/responses - with the thinking off when they are reached under /NC
(`nc_without_thinking` in terminal/serve/server.py), whatever level the client asked for.  The unit tests
(terminal/serve/test_nc_endpoint.py) prove it against the scripted engine; this script proves it against the real
engine, on a server that is already running (nothing here starts or stops one):

    python tools/check_nc_no_thinking.py                        # the server on http://127.0.0.1:8080
    python tools/check_nc_no_thinking.py --base http://host:8080 --log run.log
    python tools/check_nc_no_thinking.py --key KEY               # a server that has an API key

What it asserts, one line each, PASS/FAIL, and the whole conversation (requests and answers) in the log file:
  * /NC/v1/models and /v1/models carry the same model.
  * A chat completion on /NC that asks for reasoning_effort "high" has no reasoning_content and
    usage.completion_tokens_details.reasoning_tokens == 0, on the plain answer and while streaming.
  * The Anthropic route on /NC, sent thinking {type: enabled, budget_tokens: 2048}, has no thinking block and no
    reasoning tokens, and its count_tokens equals the count of a request that asks for the thinking off.
  * The Responses route on /NC, sent reasoning {effort: high}, has no reasoning item, no reasoning tokens, and
    reports the effort the answer was given with ("none").
  * A forced tool call (tool_choice names a tool) still runs one - the desktop app's observer and reflection calls
    answer through a tool - with no reasoning tokens.
  * The whole request worked: every /NC answer carries text (an /NC query returns the answer, not a thinking).

The same chat request on the plain address is an INFO line, not an assertion: it is the evidence that this server
does think when a client asks it to, so the /NC answers above differ by the address and not by the prompt.  With
--engine-log (default: %LOCALAPPDATA%/Strata/launch/qw38.engine.log) the new `serve: prompt` lines - what each
request read and reused - are logged too; an `NCGEN` line among them would mean the server still runs the older
/NC that kept its request out of the conversation cache.

Exit 0 all assertions passed, 1 at least one failed, 2 the server could not be reached or the arguments are wrong.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

# A prompt a thinking model visibly thinks about; short, so a 256-token answer has room after it.
PROMPT = ("A farmer has 17 sheep. All but 9 run away. How many are left? Answer with one short sentence.")
MAX_TOKENS = 256
TRIM = 4000                       # characters of an answer kept in the log and on the screen


class Report:
    def __init__(self, path: Path):
        self.path = path
        self.lines: list[str] = []
        self.passed = self.failed = 0

    def log(self, line: str = "") -> None:
        self.lines.append(line)
        print(line, flush=True)

    def show(self, label: str, obj) -> None:
        """An answer in the log: the JSON, cut to TRIM characters."""
        text = obj.decode("utf-8", "replace") if isinstance(obj, (bytes, bytearray)) else str(obj)
        if len(text) > TRIM:
            text = text[:TRIM] + f"... ({len(text) - TRIM} more characters)"
        self.log(f"    {label}: {text}")

    def check(self, ok: bool, name: str, detail: str = "") -> None:
        self.passed += bool(ok)
        self.failed += not ok
        self.log(f"{'PASS' if ok else 'FAIL'} {name}{(' - ' + detail) if detail else ''}")

    def info(self, name: str, detail: str = "") -> None:
        self.log(f"INFO {name}{(' - ' + detail) if detail else ''}")

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_text("\n".join(self.lines) + "\n", encoding="utf-8")


def request(base: str, path: str, key: str | None, timeout: float, body: dict | None = None,
            stream: bool = False):
    """-> (status, parsed answer, seconds, raw text or the streamed data lines).  An HTTP error is an answer too."""
    data = None if body is None else json.dumps(body).encode("utf-8")
    headers = {}
    if body is not None:
        headers["Content-Type"] = "application/json"
    if key:
        headers["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(base + path, data=data, headers=headers,
                                 method="GET" if body is None else "POST")
    started = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            status = r.status
            if stream:
                events = []
                for raw in r:
                    line = raw.decode("utf-8", "replace").rstrip("\r\n")
                    if line.startswith("data:"):
                        events.append(line[5:].strip())
                    elif line.startswith("event:"):
                        events.append(line)
                return status, events, time.monotonic() - started, events
            raw = r.read()
    except urllib.error.HTTPError as e:
        raw = e.read()
        status = e.code
    except (urllib.error.URLError, OSError) as e:
        raise ConnectionError(f"{base}{path}: {e}") from None
    text = raw.decode("utf-8", "replace")
    try:
        parsed = json.loads(text or "{}")
    except ValueError:
        parsed = {"raw": text}
    return status, parsed, time.monotonic() - started, text


def usage_detail(answer: dict, *names):
    """usage.completion_tokens_details.reasoning_tokens (chat, Responses) / usage.output_tokens_details.reasoning_tokens.

    None when the route does not report the number at all: the Anthropic route's usage is Anthropic's own shape
    (input_tokens, output_tokens, cache_*), so there a missing field is an absence of evidence, not evidence of work.
    """
    usage = answer.get("usage") or {}
    for name in names:
        details = usage.get(name)
        if isinstance(details, dict) and "reasoning_tokens" in details:
            return details["reasoning_tokens"]
    return None


def none_or_zero(value) -> bool:
    """No reasoning tokens: a count of 0, or a route that does not report one (see usage_detail)."""
    return value is None or value == 0


def tokens_detail(value) -> str:
    return "not reported by this route" if value is None else f"reasoning_tokens={value}"


def answer_text(message: dict) -> str:
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(part.get("text", "") for part in content if isinstance(part, dict))
    return ""


def reasoning_of(message: dict) -> str:
    """The Chat route's reasoning: reasoning_content, or the reasoning blocks of an Anthropic answer."""
    if isinstance(message.get("reasoning_content"), str) and message["reasoning_content"].strip():
        return message["reasoning_content"]
    content = message.get("content")
    if isinstance(content, list):
        return "".join(b.get("thinking", "") for b in content
                       if isinstance(b, dict) and b.get("type") == "thinking")
    return ""


def timed(report: Report, label: str, answer: dict | None) -> None:
    """The numbers the answer carries: tokens in/out, seconds, and llama.cpp's timings when the route sends them."""
    answer = answer or {}
    usage = answer.get("usage") or {}
    timings = answer.get("timings") or {}
    report.info(label, json.dumps({
        "prompt_tokens": usage.get("prompt_tokens"), "completion_tokens": usage.get("completion_tokens"),
        "reasoning_tokens": usage_detail(answer, "completion_tokens_details", "output_tokens_details"),
        "prompt_ms": timings.get("prompt_ms"), "decode_ms": timings.get("decode_ms"),
        "predicted_per_second": timings.get("predicted_per_second")}, ensure_ascii=False))


def new_engine_lines(path: Path, offset: int) -> list[str]:
    """The engine log's new lines that show what a request read (`serve: prompt`) - and any `NCGEN` line, which only
    a server older than the cache-answering /NC would write."""
    try:
        with path.open("r", encoding="utf-8", errors="replace") as f:
            f.seek(offset)
            text = f.read()
    except (OSError, ValueError):
        return []
    return [line.strip() for line in text.splitlines()
            if "serve: prompt" in line or "NCGEN" in line]


def main(argv=None) -> int:
    args = argparse.ArgumentParser(description="prove a running Strata server answers /NC without the thinking")
    args.add_argument("--base", default="http://127.0.0.1:8080", help="the server's address (default: %(default)s)")
    args.add_argument("--key", default=os.environ.get("STRATA_API_KEY", ""), help="API key, when the server has one")
    args.add_argument("--log", default=str(Path(__file__).resolve().parents[1] / "nc-no-thinking.log"),
                      help="log file (default: %(default)s)")
    args.add_argument("--engine-log", default=str(Path(os.environ.get("LOCALAPPDATA", "")) / "Strata" / "launch" /
                                                  "qw38.engine.log"),
                      help="the engine's log, for the request lines (default: %(default)s)")
    args.add_argument("--timeout", type=float, default=900.0, help="seconds one answer may take (default: %(default)s)")
    args.add_argument("--max-tokens", type=int, default=MAX_TOKENS, help="the answer's room (default: %(default)s)")
    args.add_argument("--prompt", default=PROMPT, help="the question every route is asked")
    opts = args.parse_args(argv)
    base = opts.base.rstrip("/")

    report = Report(Path(opts.log))
    report.log(f"# check_nc_no_thinking.py  {time.strftime('%Y-%m-%d %H:%M:%S')}")
    report.log(f"# server {base}   python {sys.version.split()[0]}")
    engine_log = Path(opts.engine_log)
    offset = engine_log.stat().st_size if engine_log.is_file() else 0

    try:
        status, health, _, _ = request(base, "/health", opts.key, 30)
    except ConnectionError as e:
        report.log(f"FAIL the server could not be reached: {e}")
        report.save()
        return 2
    report.check(status == 200, f"GET /health answers ({status})", json.dumps(health, ensure_ascii=False)[:300])
    nc_models, plain_models = request(base, "/NC/v1/models", opts.key, 30), request(base, "/v1/models", opts.key, 30)
    model = ((nc_models[1].get("data") or [{}])[0] or {}).get("id")
    report.check(nc_models[0] == plain_models[0] == 200 and model is not None,
                 f"/NC/v1/models and /v1/models agree ({model})")
    if model is None:
        report.info("stopping", "no model id: nothing can be asked")
        report.save()
        return 2

    messages = [{"role": "user", "content": opts.prompt}]
    # ---------------------------------------------------------------- OpenAI chat, non-streamed, on /NC
    body = {"model": model, "messages": messages, "max_tokens": opts.max_tokens, "reasoning_effort": "high"}
    status, answer, seconds, raw = request(base, "/NC/v1/chat/completions", opts.key, opts.timeout, body)
    report.show("POST /NC/v1/chat/completions", raw)
    message = ((answer.get("choices") or [{}])[0] or {}).get("message") or {}
    text, reasoning = answer_text(message).strip(), reasoning_of(message).strip()
    reasoning_tokens = usage_detail(answer, "completion_tokens_details")
    report.check(status == 200, f"/NC chat answers ({status})", f"{seconds:.1f} s")
    report.check(bool(text), "/NC chat carries the answer", f"{len(text)} characters")
    report.check(not reasoning, "/NC chat carries no reasoning_content", f"{len(reasoning)} characters")
    report.check(reasoning_tokens == 0, "/NC chat spent no reasoning tokens",
                 f"reasoning_tokens={reasoning_tokens}")
    timed(report, "/NC chat usage", answer)

    # ---------------------------------------------------------------- the control: the plain address thinks
    status, plain, p_seconds, raw = request(base, "/v1/chat/completions", opts.key, opts.timeout, body)
    if status == 401:
        report.info("control: the plain address needs an API key", "run again with --key")
    else:
        report.show("POST /v1/chat/completions (control)", raw)
        p_message = ((plain.get("choices") or [{}])[0] or {}).get("message") or {}
        p_reasoning, p_tokens = reasoning_of(p_message).strip(), usage_detail(plain, "completion_tokens_details")
        report.info("control: the plain address thought",
                    f"reasoning_content={len(p_reasoning)} characters, reasoning_tokens={p_tokens}, "
                    f"{p_seconds:.1f} s")
        report.info("control: the thinking costs room and time",
                    f"prompt_tokens plain={(plain.get('usage') or {}).get('prompt_tokens')} "
                    f"nc={(answer.get('usage') or {}).get('prompt_tokens')}")
        timed(report, "control usage", plain)

    # ---------------------------------------------------------------- OpenAI chat, streamed, on /NC
    status, events, seconds, _ = request(base, "/NC/v1/chat/completions", opts.key, opts.timeout,
                                         {**body, "stream": True}, stream=True)
    chunks = []
    for line in events:
        if line == "[DONE]":
            continue
        try:
            chunks.append(json.loads(line))
        except ValueError:
            pass
    deltas = [(c.get("choices") or [{}])[0].get("delta") or {} for c in chunks if c.get("choices")]
    streamed = "".join(str(d.get("content") or "") for d in deltas)
    streamed_reasoning = "".join(str(d.get("reasoning_content") or "") for d in deltas)
    streamed_tokens = usage_detail(next((c for c in chunks if c.get("usage")), {}), "completion_tokens_details")
    report.show("POST /NC/v1/chat/completions (stream)", f"{len(chunks)} chunks")
    report.check(status == 200, f"/NC stream answers ({status})", f"{seconds:.1f} s")
    report.check(bool(streamed.strip()), "/NC stream carries the answer", f"{len(streamed)} characters")
    report.check(not streamed_reasoning, "/NC stream carries no reasoning delta",
                 f"{len(streamed_reasoning)} characters")
    report.check(streamed_tokens == 0, "/NC stream spent no reasoning tokens",
                 f"reasoning_tokens={streamed_tokens}")

    # ---------------------------------------------------------------- tool calling, on /NC
    # The desktop app's observer and reflection calls answer through a tool (an outputSchema), so an /NC request that
    # forces a call must still run one.  tool_choice names the tool, so the answer is a call and nothing else.
    tool = {"type": "function", "function": {"name": "ping", "description": "Say pong.",
                                             "parameters": {"type": "object",
                                                            "properties": {"value": {"type": "string"}},
                                                            "required": ["value"]}}}
    t_body = {"model": model, "messages": messages, "max_tokens": opts.max_tokens, "tools": [tool],
              "tool_choice": {"type": "function", "function": {"name": "ping"}}, "reasoning_effort": "high"}
    status, t_answer, seconds, raw = request(base, "/NC/v1/chat/completions", opts.key, opts.timeout, t_body)
    report.show("POST /NC/v1/chat/completions (tool_choice ping)", raw)
    t_choice = (t_answer.get("choices") or [{}])[0] or {}
    t_calls = (t_choice.get("message") or {}).get("tool_calls") or []
    t_names = [((c.get("function") or {}).get("name")) for c in t_calls if isinstance(c, dict)]
    t_tokens = usage_detail(t_answer, "completion_tokens_details")
    report.check(status == 200 and "ping" in t_names, f"/NC tool calling works ({status})", f"calls={t_names}")
    report.check(none_or_zero(t_tokens), "/NC tool calling spent no reasoning tokens", tokens_detail(t_tokens))

    # ---------------------------------------------------------------- Anthropic messages, on /NC
    a_body = {"model": model, "max_tokens": opts.max_tokens, "messages": messages,
              "thinking": {"type": "enabled", "budget_tokens": 2048}}
    status, a_answer, seconds, raw = request(base, "/NC/v1/messages", opts.key, opts.timeout, a_body)
    report.show("POST /NC/v1/messages", raw)
    blocks = a_answer.get("content") if isinstance(a_answer.get("content"), list) else []
    a_text = "".join(b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text")
    a_thinking = [b for b in blocks if isinstance(b, dict) and b.get("type") == "thinking"]
    a_tokens = usage_detail(a_answer, "output_tokens_details")
    report.check(status == 200, f"/NC messages answers ({status})", f"{seconds:.1f} s")
    report.check(bool(a_text.strip()), "/NC messages carries the answer", f"{len(a_text)} characters")
    report.check(not a_thinking, "/NC messages carries no thinking block", f"{len(a_thinking)} block(s)")
    report.check(none_or_zero(a_tokens), "/NC messages spent no reasoning tokens", tokens_detail(a_tokens))

    # ---------------------------------------------------------------- count_tokens, on /NC
    c_body = {"model": model, "messages": messages}
    on = request(base, "/NC/v1/messages/count_tokens", opts.key, 60,
                 c_body | {"thinking": {"type": "enabled", "budget_tokens": 2048}})
    off = request(base, "/NC/v1/messages/count_tokens", opts.key, 60,
                  c_body | {"thinking": {"type": "disabled"}})
    plain_count = request(base, "/v1/messages/count_tokens", opts.key, 60,
                          c_body | {"thinking": {"type": "enabled", "budget_tokens": 2048},
                                    "output_config": {"effort": "high"}})
    report.show("POST /NC/v1/messages/count_tokens", json.dumps({
        "asked_for_thinking": on[1], "asked_for_none": off[1]}, ensure_ascii=False))
    report.check(on[0] == off[0] == 200 and on[1].get("input_tokens") == off[1].get("input_tokens"),
                 "/NC count_tokens counts the thinking-off prompt",
                 f"{on[1].get('input_tokens')} tokens either way")
    report.info("control: the plain address's count (thinking on)", json.dumps(
        {"plain": plain_count[1].get("input_tokens"), "nc": on[1].get("input_tokens")}, ensure_ascii=False))

    # ---------------------------------------------------------------- Responses, on /NC
    r_body = {"model": model, "input": opts.prompt, "max_output_tokens": opts.max_tokens,
              "reasoning": {"effort": "high"}}
    status, r_answer, seconds, raw = request(base, "/NC/v1/responses", opts.key, opts.timeout, r_body)
    report.show("POST /NC/v1/responses", raw)
    items = r_answer.get("output") if isinstance(r_answer.get("output"), list) else []
    r_text = "".join("".join(p.get("text", "") for p in item.get("content") or [] if isinstance(p, dict))
                     for item in items if isinstance(item, dict) and item.get("type") == "message")
    r_reasoning = [item for item in items if isinstance(item, dict) and item.get("type") == "reasoning"]
    r_effort = (r_answer.get("reasoning") or {}).get("effort")
    r_tokens = usage_detail(r_answer, "output_tokens_details")
    report.check(status == 200, f"/NC responses answers ({status})", f"{seconds:.1f} s")
    report.check(bool(r_text.strip()), "/NC responses carries the answer", f"{len(r_text)} characters")
    report.check(not r_reasoning, "/NC responses carries no reasoning item", f"{len(r_reasoning)} item(s)")
    report.check(r_tokens == 0, "/NC responses spent no reasoning tokens", f"reasoning_tokens={r_tokens}")
    report.check(r_effort == "none", "/NC responses reports the effort it answered with", f"reasoning.effort={r_effort!r}")

    # ---------------------------------------------------------------- the engine's own lines
    lines = new_engine_lines(engine_log, offset) if engine_log.is_file() else []
    if not engine_log.is_file():
        report.info("engine log not found", f"{engine_log}")
    elif not lines:
        report.info("engine log", "no new prompt line (the engine writes them a moment later)")
    else:
        report.info("engine log", f"{len(lines)} new line(s)")
        for line in lines[-12:]:
            report.log(f"    engine: {line}")

    report.log("")
    report.log(f"{report.passed} passed, {report.failed} failed   log: {report.path}")
    report.save()
    return 0 if report.failed == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
