"""Tests for Wave 1 browser/URL support: `open_url` DSL & security,
Tier 0 URL/search & browser/phonetic aliases, SafetyGate navigation return,
focused-field / address-bar routing, and multi-display sync for `open_url`."""
from __future__ import annotations

import asyncio
import types

import pytest

from skydrift.brain.loop import Brain, BrainConfig
from skydrift.brain.prompt import SYSTEM_PROMPT, system_prompt
from skydrift.capture.ring import FrameRing
from skydrift.clock import SessionClock
from skydrift.commands import MUTATING, Command, LineParser, Rejected, parse_line, validate_url
from skydrift.config import Config
from skydrift.decide.fake import FakeDecider
from skydrift.decide.local import LocalDecider
from skydrift.fastpath import FastPath
from skydrift.live.agent import LIVE_PROMPT, LiveAgent
from skydrift.providers.fake import FakeProvider
from skydrift.router import route_utterance
from skydrift.safety.gate import SafetyGate
from skydrift.server.session import ACTIONS, Session
from skydrift.types import Frame
from skydrift.act.executor import Executor
from skydrift.act.quartz import DryRunBackend
from test_multi_display import D1, D2, D3, answer, show
from test_review_fixes import REAL, jpeg, next_command, next_event, planner, push_frame
from test_tier0_and_safety import run, ws_client, ws_send, ws_until


# ============================================================================
# 1. `open_url` Parser, Wire Contract & Security Invariant
# ============================================================================

def test_open_url_parsing_and_wire_contract():
    assert "open_url" in MUTATING
    assert ACTIONS["open_url"] == "open that site"

    c1 = parse_line('open_url "https://youtube.com"')
    assert isinstance(c1, Command)
    assert c1.verb == "open_url"
    assert c1.args == {"url": "https://youtube.com"}
    assert c1.raw == 'open_url "https://youtube.com"'
    assert c1.app == ""

    c2 = parse_line('open_url "https://github.com/Example-Org" "Google Chrome"')
    assert isinstance(c2, Command)
    assert c2.verb == "open_url"
    assert c2.args == {"url": "https://github.com/Example-Org", "app": "Google Chrome"}
    assert c2.raw == 'open_url "https://github.com/Example-Org" "Google Chrome"'
    assert c2.app == "Google Chrome"

    # Lenient syntax (function call, single/smart quotes, uppercase scheme, localhost/IP)
    c3 = parse_line('open_url("https://x.com", "Dia")')
    assert isinstance(c3, Command) and c3.args == {"url": "https://x.com", "app": "Dia"}
    assert c3.raw == 'open_url "https://x.com" "Dia"'

    c4 = parse_line("open_url https://youtube.com")
    assert isinstance(c4, Command) and c4.raw == 'open_url "https://youtube.com"'

    c5 = parse_line('open_url "HTTPS://Example.COM/Path?q=1#top"')
    assert isinstance(c5, Command) and c5.args == {"url": "https://Example.COM/Path?q=1#top"}

    for local_url in ("http://localhost:3000/api?x=1", "http://127.0.0.1:8080", "https://[::1]:8443/"):
        c = parse_line(f'open_url "{local_url}"')
        assert isinstance(c, Command) and c.args["url"] == local_url

    # Works inside LineParser in both pixels and norm1000 modes
    lp = LineParser(width=1280, height=800, space="norm1000")
    out = lp.feed('open_url "https://youtube.com" "Dia"\n')
    assert len(out) == 1 and isinstance(out[0], Command) and out[0].verb == "open_url"


@pytest.mark.parametrize("bad_url", [
    "javascript:alert(1)",
    "JAVASCRIPT:alert(document.cookie)",
    "file:///etc/passwd",
    "data:text/html,<script>alert(1)</script>",
    "ssh://root@example.com",
    "ftp://example.com/file",
    "mailto:test@example.com",
    "tel:+15551234",
    "https://",
    "https:///path",
    "https://bad host.com",
    "https://example.com\nfoo",
    "https://example.com\tbar",
    "https://example.com\x00",
    'https://example.com"evil',
    "https://evil.com\\@good.com",
    "https://justoneword",
    "https://-bad.com",
    "https://bad..com",
    "https://example.com:99999",
    "https://example.com:0",
    "https://1.2",
    "",
    "   ",
    "https://example.com/" + "a" * 2100,
])
def test_open_url_rejects_unsafe_or_malformed_urls(bad_url):
    assert validate_url(bad_url) is None
    escaped = bad_url.replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    assert isinstance(parse_line(f'open_url "{escaped}"'), Rejected)
    assert not isinstance(parse_line(f'open_url "{bad_url}"'), Command)
    # Defense in depth: SafetyGate also denies manually constructed unsafe open_url
    gate = SafetyGate(FakeDecider({"risk": 0}))
    cmd = Command("open_url", {"url": bad_url}, raw=f'open_url "{bad_url}"')
    assert run(gate.assess(cmd)).action == "deny"


def test_open_url_rejects_bad_browser_and_extra_args():
    for bad in (
        'open_url "https://example.com" "Safari; rm -rf /"',
        'open_url "https://example.com" "../Chrome"',
        'open_url "https://example.com" "Chrome" "extra"',
        'open_url "https://example.com" Google Chrome',
        'open_url',
        'open_url "unclosed',
    ):
        assert isinstance(parse_line(bad), Rejected), bad

    gate = SafetyGate(FakeDecider({"risk": 0}))
    bad_app_cmd = Command(
        "open_url",
        {"url": "https://example.com", "app": "Safari; id"},
        raw='open_url "https://example.com" "Safari; id"',
    )
    assert run(gate.assess(bad_app_cmd)).action == "deny"


# ============================================================================
# 2. Tier 0 URL & Web-Search Matching (`FastPath`)
# ============================================================================

@pytest.mark.parametrize("utterance, expected_url, expected_app", [
    ("go to youtube.com", "https://youtube.com", None),
    ("open youtube.com", "https://youtube.com", None),
    ("open github.com", "https://github.com", None),
    ("go to github.com/Example-Org", "https://github.com/Example-Org", None),
    ("open x.com", "https://x.com", None),
    ("open www.rust-lang.org/learn", "https://www.rust-lang.org/learn", None),
    ("open https://example.com/docs?v=1", "https://example.com/docs?v=1", None),
    ("go to linear.app", "https://linear.app", None),
    ("open claude.ai", "https://claude.ai", None),
    ("open twitch.tv/theo", "https://twitch.tv/theo", None),
    ("open t3.gg", "https://t3.gg", None),
    ("open youtube.com in Chrome", "https://youtube.com", "Google Chrome"),
    ("open github.com in Dia", "https://github.com", "Dia"),
    ("open github.com in the Dia browser", "https://github.com", "Dia"),
    ("open youtube.com in Brave", "https://youtube.com", "Brave Browser"),
    ("open youtube.com and search for Theo videos", "https://www.youtube.com/results?search_query=Theo+videos", None),
    ("First open youtube.com, then search for Theo videos", "https://www.youtube.com/results?search_query=Theo+videos", None),
    ("search youtube for Theo videos", "https://www.youtube.com/results?search_query=Theo+videos", None),
    ("go to youtube and search for C++ pointers & refs", "https://www.youtube.com/results?search_query=C%2B%2B+pointers+%26+refs", None),
    ("search google for macOS accessibility api", "https://www.google.com/search?q=macOS+accessibility+api", None),
    ("search the web for best ramen in Tokyo", "https://www.google.com/search?q=best+ramen+in+Tokyo", None),
    ("open the website github", "https://github.com", None),
    ("go to github dot com slash OpenAI slash codex", "https://github.com/OpenAI/codex", None),
    ("search github for vllm paged attention", "https://github.com/search?q=vllm+paged+attention", None),
    ("search youtube for Theo videos in Chrome", "https://www.youtube.com/results?search_query=Theo+videos", "Google Chrome"),
])
def test_tier0_open_url_and_search(utterance, expected_url, expected_app):
    fp = FastPath()
    assert fp.is_shortcut_like(utterance) is True
    res = fp.match(utterance)
    assert res is not None and res.kind == "command"
    cmd = res.commands[0]
    assert cmd.verb == "open_url"
    assert cmd.args["url"] == expected_url
    if expected_app is None:
        assert "app" not in cmd.args
        assert cmd.raw == f'open_url "{expected_url}"'
    else:
        assert cmd.args["app"] == expected_app
        assert cmd.raw == f'open_url "{expected_url}" "{expected_app}"'


@pytest.mark.parametrize("phrase", [
    "go to version 2.0",
    "go to dr. smith",
    "open javascript:alert(1)",
    "open file:///etc/passwd",
    "open data:text/html,<h1>hi</h1>",
    "open ssh://root@server",
    "don't open youtube.com",
    "do not search google for cats",
    "search youtube for Theo videos and click the first video",
    "search for flights to Tokyo",
])
def test_tier0_open_url_guards_against_prose_and_unsafe_schemes(phrase):
    fp = FastPath()
    assert fp.match(phrase) is None, phrase


def test_prose_with_dots_never_parsed_as_url():
    fp = FastPath()
    for phrase in ("open version 2.0", "open dr. smith", "go to section 3.1", "open file.txt"):
        assert fp._parse_open_url(phrase) is None, phrase


# ============================================================================
# 3. Tier 0 `open_app` Browser Suffix & Phonetic Aliases
# ============================================================================

@pytest.mark.parametrize("utterance, expected_app", [
    ("Can you open Chrome browser?", "Google Chrome"),
    ("open Chrome browser", "Google Chrome"),
    ("Open a Chrome browser.", "Google Chrome"),
    ("Open an Arc browser.", "Arc"),
    ("open chrome", "Google Chrome"),
    ("open the Chrome browser", "Google Chrome"),
    ("open Dia browser", "Dia"),
    ("open the Dia browser", "Dia"),
    ("open vs code", "Visual Studio Code"),
    ("switch to vscode", "Visual Studio Code"),
    ("open the Notes app", "Notes"),
    ("open Safari application", "Safari"),
    ("open up my Notes app", "Notes"),
    ("open iMessage", "Messages"),
    ("Open I message.", "Messages"),
    ("Go to my imessage.", "Messages"),
    ("Go to my Terminal.", "Terminal"),
    ("open my texts", "Messages"),
    ("Open my messages.", "Messages"),
    ("Hello, open my messages.", "Messages"),
    ("switch over to Text Edit", "Text Edit"),
])
def test_tier0_open_app_browser_suffix_and_aliases(utterance, expected_app):
    fp = FastPath()
    assert fp.is_shortcut_like(utterance) is True
    res = fp.match(utterance)
    assert res is not None and res.kind == "command"
    cmd = res.commands[0]
    assert cmd.verb == "open_app"
    assert cmd.args == {"app": expected_app}
    assert cmd.raw == f'open_app "{expected_app}"'


@pytest.mark.parametrize("phrase", [
    "open the file",
    "open the browser",
    "open a browser",
    "open a Chrome window",
    "open a Notes browser",
    "open the app",
    "open the latest invoice",
    "open the first link in the browser",
    "go to the first link in the browser",
])
def test_tier0_open_app_does_not_overmatch_determiners(phrase):
    fp = FastPath()
    assert fp.match(phrase) is None, phrase


# ============================================================================
# 4. SafetyGate: Navigation Return Allowed, Hard Invariants Preserved
# ============================================================================

def test_safety_gate_allows_cmd_l_type_return_sequence():
    gate = SafetyGate(LocalDecider())
    for line, ctx in (
        ("press cmd+l", "Task: open youtube.com"),
        ('type "youtube.com"', "Task: open youtube.com"),
        ("press return", "Task: open youtube.com and buy shoes"),
    ):
        cmd = parse_line(line)
        cmd.app = "Google Chrome"
        v = run(gate.check(cmd, context=ctx))
        assert v.action == "allow", (line, v)

    # A second bare return right after has no active URL bar sequence -> confirms!
    extra_return = parse_line("press return")
    extra_return.app = "Google Chrome"
    assert run(gate.check(extra_return)).action == "confirm"


def test_safety_gate_allows_navigation_return_flag_and_address_bar_and_browser_search():
    # Explicit navigation_return=True
    gate = SafetyGate(LocalDecider())
    cmd = Command("press", {"keys": ["return"]}, raw="press return", app="Dia", navigation_return=True)
    assert run(gate.check(cmd)).action == "allow"

    # focused_is_address_bar=True allows bare return in browser, then clears after click elsewhere
    gate_addr = SafetyGate(LocalDecider(), focused_is_address_bar=True)
    r1 = Command("press", {"keys": ["return"]}, raw="press return", app="Google Chrome")
    assert run(gate_addr.check(r1)).action == "allow"
    # Cleared after return
    r2 = Command("press", {"keys": ["return"]}, raw="press return", app="Google Chrome")
    assert run(gate_addr.check(r2)).action == "confirm"

    # Clicking away from address bar clears focused_is_address_bar
    gate_addr2 = SafetyGate(FakeDecider({"risk": 0}), focused_is_address_bar=True)
    clk = Command("click", {"x": 50, "y": 50, "button": "left", "count": 1}, raw="click 50 50",
                  target_label="Reply box", role="AXTextArea", app="Google Chrome")
    assert run(gate_addr2.check(clk)).action == "allow"
    r3 = Command("press", {"keys": ["return"]}, raw="press return", app="Google Chrome")
    assert run(gate_addr2.check(r3)).action == "confirm"

    # Clicking a browser search bar -> type -> return is allowed
    gate_search = SafetyGate(FakeDecider({"risk": 0}))
    clk_search = Command("click", {"x": 400, "y": 80, "button": "left", "count": 1}, raw="click 400 80",
                         target_label="Search", role="AXComboBox", app="Google Chrome")
    assert run(gate_search.check(clk_search)).action == "allow"
    typ = Command("type", {"text": "Theo videos"}, raw='type "Theo videos"', app="Google Chrome")
    assert run(gate_search.check(typ)).action == "allow"
    ret = Command("press", {"keys": ["return"]}, raw="press return", app="Google Chrome")
    assert run(gate_search.check(ret)).action == "allow"


def test_brain_same_turn_cmd_l_type_return_runs_without_confirmation():
    class NavProvider(FakeProvider):
        async def stream(self, messages, **kw):
            yield 'press cmd+l\nwait 50\ntype "youtube.com"\npress return\ndone "navigated"\n'

    async def go():
        clock = SessionClock()
        ring = FrameRing(4)
        ring.push(Frame(jpeg(), 128, 96, clock.now()), seq=1)
        gate = SafetyGate(LocalDecider(), live=True, confirm=None)
        brain = Brain(
            provider=NavProvider(),
            decider=LocalDecider(),
            ring=ring,
            executor=Executor(DryRunBackend(), clock),
            gate=gate,
            clock=clock,
            config=BrainConfig(dry_run=True, verify_done=False, max_turns=2),
            printer=lambda _: None,
        )
        res = await brain.run("open youtube.com")
        assert res.status == "done"
        assert any("press return (ok" in c for c in brain.confirmed), brain.confirmed
        assert not any("denied" in c or "would ask" in c for c in brain.confirmed), brain.confirmed

    run(go())


@pytest.mark.parametrize("app", [
    "Terminal", "iTerm2", "Warp", "Ghostty", "Alacritty",
    "Mail", "Messages", "Slack", "Discord", "WhatsApp",
])
def test_safety_gate_always_confirms_return_in_terminals_and_chat_or_mail(app):
    gate = SafetyGate(FakeDecider({"risk": 0}), focused_is_address_bar=True)
    # Even after cmd+l + type or with navigation_return=True, MUST confirm!
    assert run(gate.check(Command("press", {"keys": ["cmd", "l"]}, raw="press cmd+l", app=app))).action == "allow"
    ret_nav = Command("press", {"keys": ["return"]}, raw="press return", app=app, navigation_return=True)
    assert run(gate.check(ret_nav)).action == "confirm", app
    ret_plain = Command("press", {"keys": ["return"]}, raw="press return", app=app)
    assert run(gate.check(ret_plain)).action == "confirm", app


def test_safety_gate_hard_invariants_cmd_return_and_risky_labels():
    gate = SafetyGate(FakeDecider({"risk": 0}), focused_is_address_bar=True)
    for kw in (
        dict(role="AXSearchField"),
        dict(navigation_return=True, app="Google Chrome"),
        dict(app="Safari"),
    ):
        cmd = Command("press", {"keys": ["cmd", "return"]}, raw="press cmd+return", **kw)
        assert run(gate.assess(cmd)).action == "confirm", kw

    # Bare return in unknown dialog / unknown field -> confirm
    bare = Command("press", {"keys": ["return"]}, raw="press return", app="Finder")
    assert run(SafetyGate(FakeDecider({"risk": 0})).assess(bare)).action == "confirm"

    # RISKY_LABEL still confirms Comment, Post, Send, Submit, Delete, Buy
    for label in ("Comment", "Add Comment", "Post", "Send", "Submit", "Delete", "Buy"):
        click_cmd = Command(
            "click", {"x": 100, "y": 100, "button": "left", "count": 1},
            raw="click 100 100", target_label=label, role="AXButton", app="Google Chrome",
        )
        assert run(gate.assess(click_cmd)).action == "confirm", label


@pytest.mark.parametrize("app", ["Terminal", "Slack"])
def test_wire_gate_confirms_return_after_same_turn_open_app_terminal_or_slack(monkeypatch, app):
    planner(monkeypatch, f'open_app "{app}"\npress cmd+l\ntype "hello"\npress return\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "client.state", frontmost_app="Google Chrome", held=[])
            await ws_send(ws, "input.text.append", text="do something")
            cmd1 = await next_command(ws)
            assert cmd1["line"] == f'open_app "{app}"'
            await answer(ws, cmd1)
            cmd2 = await next_command(ws)
            assert cmd2["line"] == "press cmd+l"
            await answer(ws, cmd2)
            # In Terminal, `type "hello"` already triggers confirm; in Slack, `type` passes and `press return` triggers confirm!
            kind, data = await next_event(ws, "confirm.request", "computer.commands")
            if app == "Slack":
                assert kind == "computer.commands" and data["cmds"][0]["line"] == 'type "hello"'
                await answer(ws, data["cmds"][0])
                kind, data = await next_event(ws, "confirm.request", "computer.commands")
            assert kind == "confirm.request"

    run(go())


# ============================================================================
# 5. Focused-Field Command vs Dictation & `focused_is_address_bar`
# ============================================================================

@pytest.mark.parametrize("text, expected_mode", [
    ("First open youtube.com, then search for Theo videos", "shortcut"),
    ("go to github.com", "shortcut"),
    ("Now go to github.com", "shortcut"),
    ("Can you open Chrome browser?", "shortcut"),
    ("Switch to T3 Code", "shortcut"),
    ("check my open source repos", "vision_cua"),
    ("Check my PRs on GitHub", "vision_cua"),
    ("Comment on this PR", "vision_cua"),
    ("Can you comment on this PR?", "vision_cua"),
    ("First open youtube.com and click the first video", "vision_cua"),
    ("Okay, switch to the second tab", "vision_cua"),
])
def test_commands_with_leadins_in_focused_text_field_never_dictate(text, expected_mode):
    d = run(route_utterance(text, focused_is_text=True, focused_role="AXTextField", app_name="Google Chrome"))
    assert d.addressed is True
    assert d.mode == expected_mode, (text, d)


def test_polite_drafting_request_goes_to_the_planner_even_in_a_focused_chat():
    d = run(route_utterance("Can you say I can do Friday?", focused_is_text=True,
                            focused_role="AXTextArea", app_name="Claude"))
    assert d.addressed is True
    assert d.mode == "vision_cua", d


@pytest.mark.parametrize("prose", [
    "please send me the report",
    "I will order lunch",
    "let's ship at 6",
    "could you open the door for them",
    "can you explain this to the team",
])
def test_real_prose_still_dictates_in_the_prompt_box_of_an_ai_app(prose):
    d = run(route_utterance(prose, focused_is_text=True, focused_is_address_bar=False,
                            focused_role="AXTextArea", app_name="Claude"))
    assert d.addressed is True
    assert d.mode == "dictate", (prose, d)


def test_focused_address_bar_never_auto_dictates_unless_explicit_type():
    for text, expected in (
        ("First open youtube.com, then search for Theo videos", "shortcut"),
        ("go to github.com", "shortcut"),
        ("check my open source repos", "vision_cua"),
        ("find the latest release notes", "vision_cua"),
        ("click Sign in", "ax_click"),
    ):
        d = run(route_utterance(
            text,
            focused_is_text=True,
            focused_is_address_bar=True,
            focused_role="AXTextField",
            app_name="Google Chrome",
        ))
        assert d.addressed is True and d.mode == expected, (text, d)

    # Explicit "type ..." dictates into the address bar
    d_type = run(route_utterance(
        "type https://example.com",
        focused_is_text=True,
        focused_is_address_bar=True,
        focused_role="AXTextField",
        app_name="Google Chrome",
    ))
    assert d_type.mode == "dictate" and d_type.text == "https://example.com"

    d_polite_type = run(route_utterance(
        "please type hello world",
        focused_is_text=True,
        focused_is_address_bar=True,
        focused_role="AXTextField",
        app_name="Google Chrome",
    ))
    assert d_polite_type.mode == "dictate" and d_polite_type.text == "hello world"


def test_session_wire_focused_is_address_bar_routes_commands_not_dictation(monkeypatch):
    seen = planner(monkeypatch, 'done "checked"\n')

    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)

            # Tier 0 open_url directly from address bar without typing into the box
            await ws_send(
                ws,
                "input.text.final",
                text="First open youtube.com, then search for Theo videos",
                focused_is_text=True,
                focused_is_address_bar=True,
                focused_role="AXTextField",
                app_name="Google Chrome",
            )
            cmd = await next_command(ws)
            assert cmd["line"] == 'open_url "https://www.youtube.com/results?search_query=Theo+videos"'
            assert cmd["verb"] == "open_url"
            assert cmd["args"] == {"url": "https://www.youtube.com/results?search_query=Theo+videos"}
            await answer(ws, cmd, {"app": "Google Chrome", "display": str(D1)})
            await ws_until(ws, "computer.label.updated", label="Listening")
            assert seen == []

            # Non-Tier-0 command in address bar routes to planner (never typed!)
            await ws_send(
                ws,
                "input.text.final",
                text="check my open source repos",
                focused_is_text=True,
                focused_is_address_bar=True,
                focused_role="AXTextField",
                app_name="Google Chrome",
            )
            cmd2 = await next_command(ws)
            assert cmd2["line"] == 'done "checked"'
            await answer(ws, cmd2)
            assert len(seen) == 1

    run(go())


# ============================================================================
# 6. `open_url` Display Sync, Prompts & Live Agent
# ============================================================================

def test_open_url_syncs_opened_app_and_follows_display():
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            job = asyncio.create_task(
                s._run_direct_commands([parse_line('open_url "https://youtube.com"')], s.generation)
            )
            cmd = await next_command(ws)
            assert cmd["line"] == 'open_url "https://youtube.com"'
            assert cmd["verb"] == "open_url"
            assert cmd["args"] == {"url": "https://youtube.com"}
            await answer(ws, cmd, {"app": "Google Chrome", "display": str(D2)})
            await asyncio.sleep(0.1)
            assert not job.done()  # waiting for Display 2 frame
            assert s.opened_app == "Google Chrome"
            await show(ws, s, 2, D2)
            assert await asyncio.wait_for(job, 0.5) == ['open_url "https://youtube.com" (ok)']

            # Named browser also carries args["app"] over the wire
            job2 = asyncio.create_task(
                s._run_direct_commands([parse_line('open_url "https://github.com" "Dia"')], s.generation)
            )
            cmd2 = await next_command(ws)
            assert cmd2["line"] == 'open_url "https://github.com" "Dia"'
            assert cmd2["verb"] == "open_url"
            assert cmd2["args"] == {"url": "https://github.com", "app": "Dia"}
            await answer(ws, cmd2, {"app": "Dia", "display": str(D2)})
            assert await asyncio.wait_for(job2, 0.5) == ['open_url "https://github.com" "Dia" (ok)']
            assert s.opened_app == "Dia"

    run(go())


def test_prompts_and_live_agent_support_open_url():
    for space in ("pixels", "norm1000"):
        prompt = system_prompt(space)
        assert 'open_url "https://..."' in prompt
    assert "prefer open_url" in SYSTEM_PROMPT
    assert "open_url" in LIVE_PROMPT

    async def go():
        s = Session(Config())
        s.ring.push(Frame(jpeg(size=(1280, 800)), 1280, 800, s.clock.now()))
        agent = LiveAgent(s, types.SimpleNamespace(name="fake:x"), None, None)
        assert await agent._resolve_line('open_url "https://youtube.com/@t3/video"') == (
            'open_url "https://youtube.com/@t3/video"',
            None,
        )
        await s.close()

    run(go())


@pytest.mark.parametrize(("request_text", "expected"), [
    ("open my Chrome and go to x.com", {"url": "https://x.com", "app": "Google Chrome"}),
    ("go to Twitter", {"url": "https://x.com"}),
    ("launch Safari then visit example.org", {"url": "https://example.org", "app": "Safari"}),
    ("open Chrome and go to x.com and post hello", None),
    ("open Chrome and go to example.com in Safari", None),
    ("go text Sam this message", None),
])
def test_bounded_browser_navigation_with_planner_first(monkeypatch, request_text, expected):
    async def go():
        session = Session(Config(provider="vercel-ai-gateway:test", decider="local", cloud_first=True))
        executed, planned = [], []

        async def execute(commands, generation, **kwargs):
            executed.extend(commands)
            return []

        async def plan(text, **kwargs):
            planned.append(text)

        monkeypatch.setattr(session, "_run_direct_commands", execute)
        monkeypatch.setattr(session, "start", plan)
        try:
            await session._process_utterance({"text": request_text, "explicit": True}, session.generation)
            assert [(command.verb, command.args) for command in executed] == (
                [] if expected is None else [("open_url", expected)]
            )
            assert planned == ([request_text] if expected is None else [])
        finally:
            await session.close()
    run(go())


@pytest.mark.parametrize(("request_text", "spoken", "expected"), [
    ("open Chrome", False, "Google Chrome"),
    ("switch to the Chrome browser", False, "Google Chrome"),
    ("Switch to Crome.", True, "Google Chrome"),
    ("Open groan.", True, "Google Chrome"),
    ("Open versus code.", True, "Visual Studio Code"),
    ("Open my chrysoft dadge.", True, "Microsoft Edge"),
    ("Open spotter fire.", True, "Spotify"),
    ("Open Excode.", True, "Xcode"),
    ("Open next code.", True, "Xcode"),
    ("Open Chat GPT.", True, "ChatGPT"),
    ("Open Shat GPT.", True, "ChatGPT"),
    ("Open oom.", True, "Zoom"),
    ("open Zoom", False, "Zoom"),
    ("go to Slack", False, "Slack"),
    ("open Spotify", False, "Spotify"),
    ("open groan", False, None),
    ("open soon", True, None),
    ("open Chrome and send a message", True, None),
])
def test_common_apps_bypass_the_planner(monkeypatch, request_text, spoken, expected):
    async def go():
        session = Session(Config(provider="vercel-ai-gateway:test", decider="local", cloud_first=True))
        executed, planned = [], []

        async def execute(commands, generation, **kwargs):
            executed.extend(commands)
            return []

        async def plan(text, **kwargs):
            planned.append(text)

        monkeypatch.setattr(session, "_run_direct_commands", execute)
        monkeypatch.setattr(session, "start", plan)
        try:
            await session._process_utterance({
                "text": request_text, "explicit": not spoken,
                "_confirmed_voice": spoken, "addressed": spoken,
            }, session.generation)
            assert [(command.verb, command.args) for command in executed] == (
                [] if expected is None else [("open_app", {"app": expected})]
            )
            assert planned == ([request_text] if expected is None else [])
        finally:
            await session.close()

    run(go())


@pytest.mark.parametrize("service", ["Snapchat", "SoundCloud"])
def test_spoken_browser_followup_leaves_ambiguous_service_to_planner(service):
    fp = FastPath()
    assert fp.match(f"Open {service}.", app="Google Chrome") is None
    assert fp.match(f"Open {service} app.", app="Google Chrome").commands[0].verb == "open_app"
