"""Codex adapter, /v1/systemone decider, DeepSeek preset and the visual guard.

Codex is a small fake `codex` script on PATH that speaks the app-server
protocol over stdio. The real CLI is never started: PATH holds only the fake.
"""
import asyncio
import base64
import json
import re
import stat
import sys
import time
from io import BytesIO
from unittest.mock import patch

import httpx
import pytest
from PIL import Image

from skydrift.act.executor import Executor
from skydrift.act.quartz import DryRunBackend
from skydrift.bench_live import CountingDecider
from skydrift.brain import Brain, BrainConfig
from skydrift.capture.ring import FrameRing
from skydrift.cli import _vendor_has_key
from skydrift.clock import SessionClock
from skydrift.commands import NORM1000, PIXELS, coordinate_space
from skydrift.config import Config
from skydrift.decide import get_decider
from skydrift.decide.base import Question
from skydrift.decide.fake import FakeDecider
from skydrift.providers import codex_sub, get_provider
from skydrift.providers.base import Message, ProviderError
from skydrift.providers.codex_sub import chatgpt_login, chatgpt_status
from skydrift.providers.fake import FakeProvider
from skydrift.safety.gate import SafetyGate
from skydrift.safety.killswitch import KillSwitch
from skydrift.types import Frame

FAKE_CODEX = r'''
import json, os, sys
home = os.environ["CODEX_HOME"]
plan = json.load(open(os.path.join(home, "scenario.json")))
log = open(os.path.join(home, "log.jsonl"), "a")
def note(kind, value):
    log.write(json.dumps([kind, value]) + "\n"); log.flush()
def out(**m):
    sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
note("start", {"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "cwd_files": os.listdir(".")})
reject = set(plan.get("reject_config_keys") or [])
for idx, arg in enumerate(sys.argv[1:]):
    if arg == "-c" and idx + 1 < len(sys.argv[1:]):
        key = sys.argv[1:][idx + 1].split("=", 1)[0].strip()
        if key in reject:
            sys.stderr.write(f"Error: unknown configuration field `{key}` for -c/--config. Use a dedicated flag or set the key in config.toml.\n")
            sys.stderr.flush()
            sys.exit(1)
threads = 0
for line in sys.stdin:
    m = json.loads(line)
    note("recv", m)
    method, p, i = m.get("method"), m.get("params") or {}, m.get("id")
    if method is None or i is None:
        continue
    if method == "account/read":
        out(id=i, result={"account": plan["account"], "requiresOpenaiAuth": True, "userId": "user-secret"})
    elif method == "account/rateLimits/read":
        out(id=i, result=plan["limits"])
    elif method == "model/list":
        out(id=i, result={"data": plan["models"], "nextCursor": None})
    elif method == "thread/start":
        threads += 1
        out(id=i, result={"thread": {"id": "thread-%d" % threads}})
    elif method == "turn/start":
        tid, turn = p["threadId"], "turn-" + p["threadId"]
        if plan.get("turn_error"):
            out(id=i, error=plan["turn_error"]); continue
        out(id=i, result={"turn": {"id": turn}})
        for step in plan["turn"]:
            if step == "crash":
                os._exit(1)
            if step == "hang":
                break
            if "id" in step:
                out(**step); continue
            params = {"threadId": tid, "turnId": turn, **step["params"]}
            if step["method"] == "turn/completed":
                params.pop("turnId"); params["turn"]["id"] = turn
            out(method=step["method"], params=params)
    elif method == "turn/interrupt":
        out(id=i, result={})
        out(method="turn/completed", params={"threadId": p["threadId"], "turn": {"id": p["turnId"], "status": "interrupted"}})
    elif method == "account/login/start":
        out(id=i, result={"type": "chatgpt", "loginId": "login-1", "authUrl": plan["auth_url"]})
        if plan.get("login"):
            out(method="account/login/completed", params={"loginId": "someone-else", "success": False, "error": "stale"})
            if plan["login"]["success"]:
                plan["account"] = PLUS
            out(method="account/login/completed", params={"loginId": "login-1", **plan["login"]})
    else:
        out(id=i, result={})
'''

PLUS = {"type": "chatgpt", "email": "person@example.com", "planType": "plus"}
AUTH_URL = "https://auth.openai.com/oauth/authorize?x=1"
DAY = 86400


def limits(primary=0, secondary=74, allowed=True, reset=None):
    reset = reset or int(time.time()) + 3 * DAY
    return {
        "ordinaryUsageAllowed": allowed,
        "accountId": "acct-secret",
        "rateLimits": {
            "limitId": "codex",
            "primary": {"usedPercent": primary, "windowDurationMins": 300, "resetsAt": reset - DAY},
            "secondary": {"usedPercent": secondary, "windowDurationMins": 10080, "resetsAt": reset},
            "planType": "plus",
        },
    }


def ev(method, **params):
    return {"method": method, "params": params}


def item(kind):
    return ev("item/started", item={"type": kind})


def say(*deltas):
    return [item("userMessage"), item("reasoning"), item("agentMessage"),
            *(ev("item/agentMessage/delta", delta=d) for d in deltas)]


DONE = ev("turn/completed", turn={"status": "completed"})
MODELS = [
    {"model": "gpt-6-luna", "hidden": False, "isDefault": False, "inputModalities": ["text", "image"]},
    {"model": "gpt-6.3-astra", "hidden": False, "isDefault": True, "inputModalities": ["text", "image"]},
    {"model": "secret-model", "hidden": True, "isDefault": False, "inputModalities": ["text", "image"]},
    {"model": "text-only", "hidden": False, "isDefault": False, "inputModalities": ["text"]},
]


class FakeCodex:
    def __init__(self, home):
        self.home = home

    def plan(self, **changes):
        base = {"account": PLUS, "limits": limits(), "models": MODELS, "auth_url": AUTH_URL,
                "turn": [*say('click 406 345\ntype "hel', 'lo"\ndone "ok"'), DONE]}
        self.home.mkdir(parents=True, exist_ok=True)
        (self.home / "scenario.json").write_text(json.dumps({**base, **changes}))

    def log(self, kind):
        # The interruption tests poll while the subprocess appends a large
        # request. Only the terminating newline commits a record.
        snapshot = (self.home / "log.jsonl").read_bytes()
        rows = [json.loads(line) for line in snapshot.split(b"\n")[:-1]]
        return [value for k, value in rows if k == kind]

    def sent(self, method):
        return [m for m in self.log("recv") if m.get("method") == method]


def test_fake_codex_poll_waits_for_the_last_record(tmp_path):
    fake = FakeCodex(tmp_path)
    path = tmp_path / "log.jsonl"
    path.write_bytes(b'["recv", {"method":"ready"}]\n["recv", {"method":"turn/st')
    assert fake.log("recv") == [{"method": "ready"}]
    with path.open("ab") as stream:
        stream.write(b'art"}]\n')
    assert fake.sent("turn/start") == [{"method": "turn/start"}]


@pytest.fixture
def codex(tmp_path, monkeypatch):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    script = bin_dir / "codex"
    script.write_text(f"#!{sys.executable}\nPLUS = {PLUS!r}\n{FAKE_CODEX}")
    script.chmod(0o755)
    monkeypatch.setenv("PATH", str(bin_dir))
    monkeypatch.setattr(codex_sub, "EXTRA_PATHS", ())  # where the real CLI could be found
    monkeypatch.setattr(codex_sub, "_UNSUPPORTED_LOCKDOWN_KEYS", set())
    monkeypatch.setattr(codex_sub.webbrowser, "open", lambda url: pytest.fail("opened a real browser"))
    home = tmp_path / "codex-home"
    monkeypatch.setenv("SKYDRIFT_CODEX_HOME", str(home))
    fake = FakeCodex(home)
    fake.plan()
    return fake


def run(coro):
    async def main():
        try:
            return await asyncio.wait_for(coro, 20)
        finally:
            await codex_sub.aclose_all()

    return asyncio.run(main())


def jpeg(w=1280, h=800):
    buf = BytesIO()
    Image.effect_noise((w, h), 40).convert("RGB").save(buf, "JPEG", quality=90)
    return buf.getvalue()


def frame(w=1280, h=800, t=0.0):
    return Frame(jpeg(w, h), w, h, t)


ASK = [Message("system", "GRAMMAR"), Message("user", "Task: search")]


async def collect(provider, images=()):
    return "".join([c async for c in provider.stream(ASK, images=images)])


async def until(check, timeout=5.0):
    end = time.monotonic() + timeout
    while not check():
        assert time.monotonic() < end, "timed out"
        await asyncio.sleep(0.01)


# ------------------------------------------------------------ codex: launching
def test_codex_streams_text_from_an_isolated_locked_down_process(codex, monkeypatch):
    for name in ("OPENAI_API_KEY", "ANTHROPIC_API_KEY", "CODEX_API_KEY", "DEEPSEEK_API_KEY"):
        monkeypatch.setenv(name, "sk-leak")
    provider = get_provider("codex", Config())
    assert provider.name == "codex:gpt-6.1-terra"
    assert run(collect(provider)) == 'click 406 345\ntype "hello"\ndone "ok"'
    assert provider.timing.first_token_at is not None and provider.timing.done_at is not None

    (start,) = codex.log("start")
    # macOS itself adds __CF_USER_TEXT_ENCODING to every process.
    assert set(start["env"]) - {"__CF_USER_TEXT_ENCODING"} <= {"PATH", "HOME", "CODEX_HOME", "TMPDIR", "LANG"}
    assert "sk-leak" not in json.dumps(start)
    assert start["env"]["CODEX_HOME"] == str(codex.home)
    assert start["cwd_files"] == []
    assert stat.S_IMODE(codex.home.stat().st_mode) == 0o700
    assert not (codex.home / "auth.json").exists()

    argv = start["argv"]
    assert argv[:2] == ["app-server", "--stdio"]
    flags = {argv[i + 1] for i, a in enumerate(argv) if a == "-c"}
    assert {
        'model_provider="openai"', 'web_search="disabled"', "features.shell_tool=false", "features.apps=false",
        "features.hooks=false", "features.plugins=false", "features.computer_use=false",
        "features.browser_use=false", "features.memories=false", "features.image_generation=false",
        "skills.include_instructions=false", "agents.enabled=false",
    } <= flags

    thread = codex.sent("thread/start")[0]["params"]
    assert thread["ephemeral"] is True and thread["sandbox"] == "read-only" and thread["approvalPolicy"] == "never"
    assert thread["environments"] == [] and "dynamicTools" not in thread
    assert thread["baseInstructions"].startswith("GRAMMAR")
    (turn,) = codex.sent("turn/start")
    assert turn["params"]["input"] == [{"type": "text", "text": "Task: search", "text_elements": []}]
    assert codex.sent("turn/interrupt") == []


def test_codex_asks_for_fast_mode_unless_it_is_turned_off(codex):
    run(collect(get_provider("codex", Config())))
    run(collect(get_provider("codex", Config(codex_fast=False))))
    fast, standard = codex.sent("turn/start")
    assert fast["params"]["serviceTierForTurn"] == "priority"
    assert "serviceTierForTurn" not in standard["params"]


def test_codex_refuses_the_users_own_codex_home(codex, monkeypatch):
    monkeypatch.setenv("SKYDRIFT_CODEX_HOME", "~/.codex")
    with pytest.raises(ProviderError, match="own Codex home"):
        run(collect(get_provider("codex", Config())))


def test_codex_home_from_config(codex, monkeypatch, tmp_path):
    monkeypatch.delenv("SKYDRIFT_CODEX_HOME")
    assert codex_sub.codex_home(Config(codex_home=str(tmp_path / "x"))) == (tmp_path / "x").resolve()
    assert codex_sub.codex_home(Config()).parts[-2:] == (".skydrift", "codex-home")


def test_missing_codex_cli(codex, monkeypatch, tmp_path):
    monkeypatch.setenv("PATH", str(tmp_path / "empty"))
    with pytest.raises(ProviderError) as err:
        run(collect(get_provider("codex", Config())))
    assert str(err.value) == (
        "Codex CLI not found. Install with 'npm i -g @openai/codex' or choose another provider in Settings."
    )
    status = run(chatgpt_status(Config()))
    assert status["installed"] is False and status["error"] == str(err.value)


# --------------------------------------------------------------- codex: turns
def test_codex_downscales_frames_and_passes_bad_ones_through(codex):
    run(collect(get_provider("codex", Config()), [frame(), frame(400, 300), Frame(b"not a jpeg", 10, 10, 0)]))
    big, small, bad, text = codex.sent("turn/start")[0]["params"]["input"]
    sizes = []
    for part in (big, small):
        assert part["type"] == "image" and part["url"].startswith("data:image/jpeg;base64,")
        sizes.append(Image.open(BytesIO(base64.b64decode(part["url"].split(",")[1]))).size)
    assert sizes == [(1024, 640), (400, 300)]
    assert base64.b64decode(bad["url"].split(",")[1]) == b"not a jpeg"
    assert text["type"] == "text"


@pytest.mark.parametrize("kind", ["commandExecution", "fileChange", "mcpToolCall", "webSearch", "brandNewTool"])
def test_codex_tool_item_is_interrupted(codex, kind):
    codex.plan(turn=[*say("click 1 1\n"), item(kind), *say("click 2 2\n"), DONE])

    async def go():
        got = []
        with pytest.raises(ProviderError, match="^Unexpected tool invocation blocked$"):
            async for chunk in get_provider("codex", Config()).stream(ASK):
                got.append(chunk)
        await until(lambda: codex.sent("turn/interrupt"))
        return got

    assert run(go()) == ["click 1 1\n"]
    assert [m["params"] for m in codex.sent("turn/interrupt")] == [
        {"threadId": "thread-1", "turnId": "turn-thread-1"}
    ]


def test_codex_requests_from_the_server_are_refused(codex):
    codex.plan(turn=[{"id": 99, "method": "item/commandExecution/requestApproval", "params": {}}, *say("ok"), DONE])
    assert run(collect(get_provider("codex", Config()))) == "ok"
    (reply,) = [m for m in codex.log("recv") if m.get("id") == 99]
    assert reply["error"]["code"] == -32601 and "result" not in reply


def test_codex_second_message_starts_on_its_own_line(codex):
    codex.plan(turn=[*say("click 1 1"), *say('done "x"'), DONE])
    assert run(collect(get_provider("codex", Config()))) == 'click 1 1\ndone "x"'


def test_codex_process_is_reused_with_a_fresh_prewarmed_thread(codex):
    async def go():
        provider = get_provider("codex", Config())
        provider.prewarm("GRAMMAR")
        await until(lambda: len(codex.sent("thread/start")) == 1 if (codex.home / "log.jsonl").exists() else False)
        await collect(provider, [frame()])
        await until(lambda: len(codex.sent("thread/start")) == 2)  # warmed before the next turn asks
        await collect(get_provider("codex", Config()))  # another instance, same process
        await until(lambda: len(codex.sent("thread/start")) == 3)

    run(go())
    assert len(codex.log("start")) == 1
    first, second = codex.sent("turn/start")
    assert [first["params"]["threadId"], second["params"]["threadId"]] == ["thread-1", "thread-2"]
    assert [p["type"] for p in second["params"]["input"]] == ["text"]  # no old screenshot


def test_codex_cancel_interrupts_and_ends_the_stream(codex):
    codex.plan(turn=[*say("click 1 1\n"), "hang"])

    async def go():
        provider = get_provider("codex", Config())
        await provider.cancel()  # nothing running: a no-op
        got = []
        async for chunk in provider.stream(ASK):
            got.append(chunk)
            await provider.cancel()
            await provider.cancel()
        await until(lambda: codex.sent("turn/interrupt"))
        await asyncio.sleep(0.05)
        return got

    assert run(go()) == ["click 1 1\n"]
    assert len(codex.sent("turn/interrupt")) == 1


@pytest.mark.parametrize("how", ["aclose", "task"])
def test_codex_abandoned_stream_is_interrupted(codex, how):
    codex.plan(turn=[*say("click 1 1\n"), "hang"])

    async def go():
        provider = get_provider("codex", Config())
        if how == "aclose":
            stream = provider.stream(ASK)
            await anext(stream)
            await stream.aclose()
        else:
            task = asyncio.create_task(collect(provider))
            await until(lambda: provider.timing.first_token_at is not None)
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        await until(lambda: codex.sent("turn/interrupt"))

    run(go())


def test_codex_crash_is_reported_and_the_next_turn_restarts_it(codex):
    codex.plan(turn=[*say("click 1 1\n"), "crash"])

    async def go():
        with pytest.raises(ProviderError, match="stopped unexpectedly"):
            await collect(get_provider("codex", Config()))
        codex.plan()
        return await collect(get_provider("codex", Config()))

    assert run(go()).startswith("click 406 345")
    assert len(codex.log("start")) == 2


def test_codex_drops_removed_lockdown_key_and_retries(codex, monkeypatch):
    monkeypatch.setattr(
        codex_sub,
        "LOCKDOWN",
        (*codex_sub.LOCKDOWN, "features.removed_in_future_cli=false"),
    )
    codex.plan(reject_config_keys=["features.removed_in_future_cli"])

    status = run(chatgpt_status(Config()))
    assert status["signed_in"] is True
    assert status["error"] is None
    assert "features.removed_in_future_cli" in codex_sub._UNSUPPORTED_LOCKDOWN_KEYS
    starts = codex.log("start")
    assert len(starts) == 2
    assert "features.removed_in_future_cli=false" in starts[0]["argv"]
    assert "features.removed_in_future_cli=false" not in starts[1]["argv"]


# -------------------------------------------------------------- codex: errors
LIMIT = re.compile(
    r"^ChatGPT Plus limit reached — resets at [A-Z][a-z]{2} \d{1,2}, \d{1,2}:\d\d [AP]M\. "
    r"Switch to Ollama or an API key in Settings\.$"
)


@pytest.mark.parametrize("error", [
    {"message": "You hit your cap", "codexErrorInfo": "usageLimitExceeded"},
    {"message": "slow down", "codexErrorInfo": "rateLimitExceeded"},
    {"message": "failed", "codexErrorInfo": {"responseTooManyFailedAttempts": {"httpStatusCode": 429}}},
    {"message": "HTTP 429 Too Many Requests", "codexErrorInfo": None},
])
def test_codex_quota_errors_name_the_reset_time(codex, error):
    codex.plan(limits=limits(secondary=100), turn=[ev("turn/completed", turn={"status": "failed", "error": error})])
    with pytest.raises(ProviderError) as err:
        run(collect(get_provider("codex", Config())))
    assert LIMIT.match(str(err.value)), str(err.value)


def test_codex_quota_error_on_turn_start_and_retry_notices(codex):
    codex.plan(turn_error={"code": -32000, "message": "usage limit reached"})
    with pytest.raises(ProviderError, match="ChatGPT Plus limit reached"):
        run(collect(get_provider("codex", Config())))
    codex.plan(turn=[ev("error", error={"message": "blip"}, willRetry=True), *say("ok"), DONE])
    assert run(collect(get_provider("codex", Config()))) == "ok"


def test_codex_does_not_start_a_turn_without_quota(codex):
    codex.plan(limits=limits(secondary=100, allowed=False))

    async def go():
        server = await codex_sub.app_server(Config())
        await until(lambda: server.limits is not None)
        with pytest.raises(ProviderError, match="ChatGPT Plus limit reached"):
            await collect(get_provider("codex", Config()))

    run(go())
    assert codex.sent("turn/start") == []


def test_codex_other_failures_are_not_called_quota(codex):
    codex.plan(turn=[ev("turn/completed", turn={
        "status": "failed", "error": {"message": "rate limit docs page not found", "codexErrorInfo": "badRequest"}})])
    with pytest.raises(ProviderError, match="^Codex error: "):
        run(collect(get_provider("codex", Config())))
    codex.plan(turn=[ev("turn/completed", turn={
        "status": "failed", "error": {"message": "401", "codexErrorInfo": "unauthorized"}})])
    with pytest.raises(ProviderError, match="sign-in expired"):
        run(collect(get_provider("codex", Config())))


def test_reset_time_picks_the_exhausted_window():
    both = limits(primary=100, secondary=100)["rateLimits"]
    only_primary = limits(primary=100)["rateLimits"]
    assert codex_sub._reset_time(both) != codex_sub._reset_time(only_primary)
    assert codex_sub.limit_message(None) == (
        "ChatGPT Plus limit reached. Switch to Ollama or an API key in Settings."
    )


@pytest.mark.parametrize("account", [None, {"type": "apiKey"}])
def test_codex_needs_a_chatgpt_sign_in(codex, account):
    codex.plan(account=account)
    with pytest.raises(ProviderError, match="Sign in with ChatGPT"):
        run(collect(get_provider("codex", Config())))
    assert codex.sent("thread/start") == []


# ------------------------------------------------------------- codex: sign-in
def test_chatgpt_status(codex):
    status = run(chatgpt_status(Config()))
    assert status["installed"] and status["signed_in"] and status["error"] is None
    assert status["plan"] == "plus"
    assert status["models"] == ["gpt-6.3-astra", "gpt-6-luna"]
    assert status["rate_limits"]["secondary"]["usedPercent"] == 74
    assert status["rate_limits"]["ordinaryUsageAllowed"] is True
    assert "secret" not in json.dumps(status) and "person@" not in json.dumps(status)


def test_chatgpt_status_signed_out(codex):
    codex.plan(account=None)
    status = run(chatgpt_status(Config()))
    assert status["installed"] and not status["signed_in"] and status["error"] is None
    assert status["plan"] is None and status["rate_limits"] is None


def test_chatgpt_login_opens_the_browser_and_waits(codex, monkeypatch):
    opened = []
    monkeypatch.setattr(codex_sub.webbrowser, "open", opened.append)
    codex.plan(account=None, login={"success": True})

    async def go():
        result = await chatgpt_login(Config())
        return result, await collect(get_provider("codex", Config()))  # same process, now signed in

    result, text = run(go())
    assert result == {"ok": True, "url": AUTH_URL, "signed_in": True, "plan": "plus", "error": None}
    assert opened == [AUTH_URL] and text.startswith("click")
    assert codex.sent("account/login/start")[0]["params"] == {"type": "chatgpt"}
    assert codex.sent("account/login/cancel") == []


@pytest.mark.parametrize("url", [
    "https://auth.openai.com.evil.example/oauth", "https://auth.openai.com@evil.example/",
    "http://auth.openai.com/oauth", "file:///etc/passwd", "",
])
def test_chatgpt_login_never_opens_another_origin(codex, url):
    codex.plan(account=None, auth_url=url, login={"success": True})

    async def go():
        result = await chatgpt_login(Config())  # the fixture fails if a browser opens
        await until(lambda: codex.sent("account/login/cancel"))
        return result

    result = run(go())
    assert not result["ok"] and result["url"] is None and "unexpected sign-in address" in result["error"]


def test_chatgpt_login_failure_and_timeout(codex, monkeypatch):
    codex.plan(account=None, login={"success": False, "error": "denied"})
    result = run(chatgpt_login(Config(), open_browser=False))
    assert not result["ok"] and "denied" in result["error"]

    codex.plan(account=None)
    monkeypatch.setattr(codex_sub, "LOGIN_TIMEOUT_S", 0.05)

    async def go():
        result = await chatgpt_login(Config(), open_browser=False)
        await until(lambda: codex.sent("account/login/cancel"))
        return result

    result = run(go())
    assert not result["ok"] and "timed out" in result["error"]


# --------------------------------------------------------------- codex + brain
def make_brain(provider, decider, *, dry_run=True, f=None, **cfg):
    clock, ring, ks = SessionClock(), FrameRing(), KillSwitch()
    f = f or frame()
    f.t = clock.now()
    ring.push(f)
    backend = DryRunBackend()
    brain = Brain(
        provider=provider, decider=decider, ring=ring, executor=Executor(backend, clock, ks),
        gate=SafetyGate(decider), clock=clock, killswitch=ks, printer=lambda m: None,
        config=BrainConfig(**{"max_turns": 2, "dry_run": dry_run, "app_response_timeout_s": 0.02, **cfg}),
    )
    return brain, backend


@pytest.mark.parametrize("override, line, says", [
    ("auto", "click 416 221", "pixels in the attached screenshot"), ("pixels", "click 416 221", "pixels in the attached screenshot"),
    ("norm1000", "click 406 345", "0-1000 grid"),
])
def test_brain_maps_codex_points_from_its_smaller_copy_to_the_full_frame(codex, override, line, says):
    codex.plan(turn=[*say(line + '\ndone "ok"'), DONE])
    provider = get_provider("codex", Config())
    assert coordinate_space(provider) == PIXELS
    brain, _ = make_brain(provider, FakeDecider({"risk": 0, "step_done": 0.9}), coordinate_space=override)
    result = run(brain.run("search"))
    assert result.status == "done"
    # Spike fixture: Search is centered on 520,276 in the 1280x800 frame, not the 1024x640 copy.
    x, y = map(int, result.timings[0].command.split()[1:3])
    assert abs(x - 520) <= 1 and abs(y - 276) <= 1
    assert says in codex.sent("thread/start")[0]["params"]["baseInstructions"]
    if override != "norm1000":  # the only size named is the one it sees
        sent = json.dumps(codex.sent("turn/start")[0])
        assert "1024x640" in sent and "1280x800" not in sent


def test_esc_twice_interrupts_codex_before_the_first_token(codex):
    codex.plan(turn=["hang"])
    brain, backend = make_brain(get_provider("codex", Config()), FakeDecider({"risk": 0}))

    async def go():
        task = asyncio.create_task(brain.run("search"))
        await until(lambda: (codex.home / "log.jsonl").exists() and codex.sent("turn/start"))
        brain.killswitch.trigger("Esc pressed twice")
        result = await asyncio.wait_for(task, 2)
        await until(lambda: codex.sent("turn/interrupt"))
        return result

    assert run(go()).status == "stopped" and backend.posted == []


def test_a_line_cut_off_by_esc_never_runs(codex):
    codex.plan(turn=[*say('type "rm'), "hang"])
    provider = get_provider("codex", Config())
    brain, _ = make_brain(provider, FakeDecider({"risk": 0}))

    async def go():
        task = asyncio.create_task(brain.run("search"))
        await until(lambda: provider.timing.first_token_at is not None)
        brain.killswitch.trigger("Esc pressed twice")
        return await asyncio.wait_for(task, 2)

    result = run(go())
    assert result.status == "stopped" and result.commands == 0 and brain.confirmed == []


# ---------------------------------------------------------------- DeepSeek
def test_deepseek_preset(monkeypatch):
    monkeypatch.setenv("DEEPSEEK_API_KEY", "ds-key")
    cfg = Config()
    assert cfg.api_key("deepseek") == "ds-key"
    p = get_provider("deepseek", cfg)
    assert p.name == "deepseek:deepseek-flash" and p.base_url == "https://api.deepseek.com/v1"
    assert p.headers()["authorization"] == "Bearer ds-key" and p.supports_images
    assert coordinate_space(p) == PIXELS
    assert get_provider("deepseek:other", cfg).model == "other"


# ------------------------------------------------------------- /v1/systemone
QUESTIONS = [
    Question("done", "predicate", "Open?"),
    Question("target", "choice", "Which?", ["a", "b"]),
    Question("risk", "score", "Risk?", levels=3),
]
REPLY = {"model": "some-checkpoint", "answers": {
    "done": {"type": "noul", "noul": 0.97, "probabilities": {"true": 0.97, "false": 0.03}, "confidence": 0.97},
    "target": {"type": "choice", "choice": "a", "probabilities": {"a": 0.8, "b": 0.2}, "confidence": 0.8},
    "risk": {"type": "score", "score": 1.4, "level": 2, "legend": {"0": "x"},
             "probabilities": {"0": 0.1, "1": 0.4, "2": 0.5}, "confidence": 0.5},
}}


def ask(spec, cfg=None, **kw):
    seen = []

    async def go():
        def handle(request):
            seen.append(request)
            return httpx.Response(200, json=REPLY)

        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as http:
            with patch("skydrift.decide.systemone.client", side_effect=lambda base: http) as pool:
                decider = get_decider(spec, cfg or Config())
                result = await decider.decide(QUESTIONS, text="hi", **kw)
                pool.assert_called_once_with(decider.base_url)
                return decider, result

    decider, result = asyncio.run(go())
    (request,) = seen
    return decider, result, request


@pytest.fixture
def no_keys(monkeypatch):
    for name in ("SYSTEMONE_API_KEY", "TYPESAFE_API_KEY", "SUBQ_API_KEY", "SKYDRIFT_SYSTEMONE_BASE_URL",
                 "SKYDRIFT_SUBQ_BASE_URL"):
        monkeypatch.delenv(name, raising=False)


@pytest.mark.parametrize("spec,host", [
    ("systemone:http://127.0.0.1:8000", "127.0.0.1"),
    ("systemone:http://localhost:8000/", "localhost"),
    ("opendecider:http://127.0.0.1:8000/v1", "127.0.0.1"),
    ("opendecider:http://127.0.0.1:8000/v1/systemone", "127.0.0.1"),
    ("systemone:http://[::1]:8000", "::1"),
    ("opendecider", "127.0.0.1"),
])
def test_systemone_on_loopback_needs_no_key(no_keys, spec, host):
    decider, (done, target, risk), request = ask(spec, images=[frame(40, 40)])
    assert request.url.path == "/v1/systemone" and request.url.host == host and request.url.port == 8000
    assert "authorization" not in request.headers
    body = json.loads(request.content)
    assert body["state"] == {"text": "hi", "context": {}}
    assert body["questions"]["done"] == {"type": "noul", "instructions": "Open?"}
    assert body["questions"]["target"]["criteria"] == {"a": "a", "b": "b"}
    assert len(body["questions"]["risk"]["criteria"]) == 3
    assert "images" not in body  # text-only: the screenshot never leaves the process
    assert (done.kind, done.probability) == ("predicate", 0.97)
    assert target.choice == "a" and target.confidence == 0.8 and risk.score == 1.4
    assert decider.supports_images is False


def test_systemone_keys(no_keys, monkeypatch):
    monkeypatch.setenv("TYPESAFE_API_KEY", "ts")
    auth = lambda spec: ask(spec)[2].headers.get("authorization")  # noqa: E731
    assert auth("systemone:https://decide.example.com") is None
    monkeypatch.setenv("SYSTEMONE_API_KEY", "so")
    for spec in ("systemone:https://decide.example.com", "systemone:http://127.0.0.1:8000"):
        assert auth(spec) == "Bearer so"


def test_systemone_multimodal_server(no_keys):
    f = frame(40, 40)
    decider, _, request = ask("systemone:http://127.0.0.1:30000?model=Cloudflare/clef&images=1", images=[f])
    body = json.loads(request.content)
    assert decider.supports_images and body["model"] == "Cloudflare/clef" and body["images"] == [f.data_url()]
    assert request.url.query == b""


@pytest.mark.parametrize("spec", ["systemone:127.0.0.1:8000", "systemone:ftp://x", "systemone:http://u:p@host"])
def test_systemone_bad_urls(spec):
    with pytest.raises(ValueError):
        get_decider(spec, Config())


def test_cli_accepts_keyless_codex_and_local_decider(no_keys):
    cfg = Config()
    assert _vendor_has_key(cfg, "codex") and _vendor_has_key(cfg, "codex:gpt-6-luna")
    assert _vendor_has_key(cfg, "systemone:http://127.0.0.1:8000") and _vendor_has_key(cfg, "opendecider")
    # A server the user named is asked, not swapped for the built-in rules in silence.
    assert _vendor_has_key(cfg, "systemone:http://192.168.1.9:8000")
    assert _vendor_has_key(cfg, "systemone:https://decide.example.com")


# ---------------------------------------------------------------- SubQ Snap
def ask_subq(spec="subq", statuses=(200,), **kw):
    """Every request SubQ would get, answered with `statuses` in turn."""
    seen, left = [], list(statuses)

    async def go():
        def handle(request):
            seen.append(request)
            code = left.pop(0)
            return httpx.Response(code, json=REPLY if code == 200 else {"detail": {"error_type": "x", "message": "y"}})

        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as http:
            with patch("skydrift.decide.systemone.client", side_effect=lambda base: http), \
                    patch("skydrift.decide.subq.RETRY_AFTER_S", 0):
                decider = get_decider(spec, Config())
                return decider, await decider.decide(QUESTIONS, text="hi", **kw)

    try:
        return *asyncio.run(go()), seen
    except Exception as exc:
        return None, exc, seen


def test_subq_sends_pictures_in_its_own_shape(no_keys, monkeypatch):
    monkeypatch.setenv("SUBQ_API_KEY", "sq")
    f = frame(40, 40)
    decider, (done, target, risk), (request,) = ask_subq(images=[f])
    assert str(request.url) == "https://api.subq.ai/v1/systemone"
    assert request.headers["authorization"] == "Bearer sq"
    body = json.loads(request.content)
    assert body["model"] == "subq-snap-1.3" and body["images"] == [{"mediaType": "image/jpeg", "base64": f.b64()}]
    assert decider.supports_images and decider.name == "subq:subq-snap-1.3"
    assert (done.probability, target.choice, risk.score) == (0.97, "a", 1.4)
    assert get_decider("subq:subq-snap-latest", Config()).model == "subq-snap-latest"


def test_subq_uses_only_its_own_key(no_keys, monkeypatch):
    monkeypatch.setenv("SYSTEMONE_API_KEY", "so")
    _, error, seen = ask_subq(images=[frame(40, 40)])
    assert "SUBQ_API_KEY" in str(error) and not seen  # no screenshot leaves without a key
    assert not _vendor_has_key(Config(), "subq")
    monkeypatch.setenv("SUBQ_API_KEY", "sq")
    assert _vendor_has_key(Config(), "subq:subq-snap-1.3")
    assert ask("systemone:https://decide.example.com")[2].headers["authorization"] == "Bearer so"


@pytest.mark.parametrize("statuses,tries,works", [
    ((429, 200), 2, True), ((529, 200), 2, True), ((503, 503), 2, False), ((401,), 1, False), ((422,), 1, False),
])
def test_subq_asks_a_busy_server_once_more(no_keys, monkeypatch, statuses, tries, works):
    monkeypatch.setenv("SUBQ_API_KEY", "sq")
    decider, _, seen = ask_subq(statuses=statuses)
    assert len(seen) == tries and (decider is not None) is works


# --------------------------------------------------------- supports_images
def test_which_deciders_can_see(no_keys):
    cfg = Config()
    sees = lambda spec: getattr(get_decider(spec, cfg), "supports_images", False)  # noqa: E731
    assert sees("openai:gpt-6-luna") and sees("subq") and sees("structured:openrouter:x/y")
    assert not sees("local") and not sees("fake") and not sees("opendecider")
    assert FakeDecider({"step_done": 1}).supports_images and not FakeDecider({"risk": 1}).supports_images
    assert FakeDecider(supports_images=True).supports_images
    assert CountingDecider(FakeDecider({"step_done": 1}), {}).supports_images
    assert not CountingDecider(FakeDecider(), {}).supports_images


def visual_run(supports_images):
    # 0.95 would end the task early if step_done were asked.
    decider = FakeDecider({"risk": 0, "step_done": 0.95}, supports_images=supports_images)
    provider = FakeProvider(script=["click 10 10\n" + "x" * 100 + "\n", 'click 20 20\ndone "finished"\n'],
                            chunk=5, delay_s=0.02)
    brain, backend = make_brain(provider, decider, dry_run=False)

    result = asyncio.run(brain.run("t"))
    asked = {q for call in decider.calls for q in call["questions"]}
    return result, asked, [e for e in backend.posted if e.kind == "mouse_down"]


def test_text_only_decider_is_never_asked_visual_questions():
    result, asked, clicks = visual_run(False)
    assert asked == {"risk"}
    assert result.status == "done" and result.summary == "finished" and result.verified_p is None
    assert len(clicks) == 2  # no fake early exit


def test_vision_decider_still_ends_the_task_early():
    result, asked, clicks = visual_run(True)
    assert "step_done" in asked and result.verified_p == 0.95 and len(clicks) == 1


@pytest.mark.parametrize("sees", [True, False])
def test_needs_replan_is_only_asked_of_a_vision_decider(sees):
    decider = FakeDecider({"risk": 0, "step_done": 0.9, "needs_replan": 0.0}, supports_images=sees)
    provider = FakeProvider(script='say "' + "x" * 200 + '"\ndone "ok"\n', chunk=5, delay_s=0.01)
    brain, _ = make_brain(provider, decider, dry_run=False)

    async def go():
        task = asyncio.create_task(brain.run("t"))
        await asyncio.sleep(0.05)
        brain.ring.push(frame(t=brain.clock.now()))  # the screen changed on its own, mid-stream
        return await task

    assert asyncio.run(go()).status == "done"
    asked = {q for call in decider.calls for q in call["questions"]}
    assert ("needs_replan" in asked) is sees


@pytest.mark.parametrize("spec", ["jev", "typesafe:jev-latest"])
def test_removed_jev_specs_fail_explicitly(spec):
    with pytest.raises(ValueError, match="unknown decider"):
        get_decider(spec, Config())
