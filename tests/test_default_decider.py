"""OpenDecider nano as the default decision model: what it is asked, how its
answers are read, and what happens while its server is not running."""
from __future__ import annotations

import asyncio
import json
import socket
import time
from types import SimpleNamespace

import httpx
import pytest

from skydrift.cli import _decider_down, serve_notes
from skydrift.commands import Command
from skydrift.config import Config
from skydrift.decide import base as dq, get_decider
from skydrift.decide.base import Answer
from skydrift.decide.fake import FakeDecider
from skydrift.decide.systemone import wire_questions
from skydrift.decide.local import LocalDecider
from skydrift.decide.openai_decisions import question as openai_question
from skydrift.decide.structured import StructuredDecider
from skydrift.decide.systemone import SystemOneDecider, calibrate_risk
from skydrift.live.agent import LiveAgent
from skydrift.live.resolve import Resolver, choose_element, spoken_name
from skydrift.providers._http import client, is_loopback
from skydrift.router import is_addressed_to_agent, route_utterance
from skydrift.safety.gate import SafetyGate, describe_action
from test_tier0_and_safety import run


def click(label="Archive", role="AXButton", app="Mail"):
    return Command("click", {"x": 1, "y": 2, "button": "left", "count": 1}, raw="click 1 2",
                   target_label=label, role=role, app=app)


def button(title, y=10, **more):
    return {"role": "AXButton", "title": title, "x": 10, "y": y, "w": 50, "h": 10, **more}


@pytest.fixture
def dead_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    return port


# ------------------------------------------------------ server not running

def test_the_default_is_the_local_server():
    decider = get_decider(Config().decider, Config())
    assert isinstance(decider, SystemOneDecider) and decider.base_url == "http://127.0.0.1:8000"


def test_a_refused_connection_falls_back_at_once(dead_port):
    decider = SystemOneDecider(f"http://127.0.0.1:{dead_port}")

    async def go():
        start = time.perf_counter()
        harmless = await SafetyGate(decider).assess(click())
        risky = await SafetyGate(decider).assess(click("Delete"))
        picked = await choose_element(decider, "file it", [button("Archive")], timeout_s=4)
        addressed = await is_addressed_to_agent("my coffee got cold", decider=decider)
        route = await route_utterance("thanks for the help", focused_is_text=True, app_name="Claude", decider=decider)
        return harmless, risky, picked, addressed, route.mode, time.perf_counter() - start

    harmless, risky, picked, addressed, mode, seconds = run(go())
    assert harmless.action == "allow" and harmless.backend.startswith("local")
    assert risky.action == "confirm"
    assert (picked, addressed, mode) == (None, False, "dictate")
    assert seconds < 1  # every caller's own timeout is longer


@pytest.mark.parametrize("spec, probed", [
    ("systemone:http://127.0.0.1:8000", ("127.0.0.1", 8000)),
    ("systemone:http://[::1]:9000/v1", ("::1", 9000)),
    ("opendecider", ("127.0.0.1", 8000)),
    ("systemone:http://192.168.1.9:8000", None),  # not this Mac: no probe
    ("local", None),
])
def test_only_a_server_on_this_mac_is_probed(monkeypatch, spec, probed):
    seen = []
    monkeypatch.setattr("skydrift.cli._port_open", lambda *at: seen.append(at))
    down = _decider_down(Config(decider=spec))
    assert seen == ([probed] if probed else []) and bool(down) is bool(probed)


def test_serve_keeps_a_server_that_may_start_later(monkeypatch):
    monkeypatch.setattr("skydrift.cli._port_open", lambda *_: False)
    cfg = Config(provider="fake:demo")
    (note,) = serve_notes(cfg)
    assert "make decider" in note and cfg.decider == Config().decider


def test_a_proxy_never_sees_a_local_model(monkeypatch):
    monkeypatch.setenv("HTTP_PROXY", "http://proxy.example:3128")
    monkeypatch.setenv("HTTPS_PROXY", "http://proxy.example:3128")
    monkeypatch.setattr("skydrift.providers._http._clients", {})
    assert not client("http://127.0.0.1:8000")._mounts and not client("http://localhost:11434/v1")._mounts
    assert client("https://api.example.com")._mounts
    assert is_loopback("http://[::1]:1") and not is_loopback("http://127.0.0.1.evil.example")


# -------------------------------------------------------- what it is asked

@pytest.mark.parametrize("cmd, words", [
    (click("Bold", app="Notes"), 'click the "Bold" button in Notes'),
    (click("Log\nin", "AXMenuItem", ""), 'click the "Log in" menu item'),
    (click("x" * 200, "", ""), f'click the "{"x" * 80}"'),
    (click(""), "click 1 2 in Mail"),
    (Command("double", {}, raw="double 1 2", target_label="Report", role="AXCell"), 'double-click the "Report" cell'),
    (Command("type", {"text": "hi"}, raw='type "hi"', target_label="Body", app="Notes"), 'type "hi" in Notes'),
])
def test_actions_are_described_in_words(cmd, words):
    assert describe_action(cmd) == words


def test_every_backend_learns_what_the_answers_mean():
    addressed, focused = dq.addressed_to_agent(), dq.focused_intent()
    no, yes = addressed.criteria
    wire = wire_questions([addressed, focused, dq.click_target(["1. Reply button", "none of these"])])
    assert wire["addressed_to_agent"]["criteria"] == {"false": no, "true": yes}
    assert wire["focused_intent"]["criteria"] == dict(zip(["dictate", "command"], focused.criteria))
    assert wire["target"]["criteria"] == {"1. Reply button": "1. Reply button", "none of these": "none of these"}

    assert openai_question(addressed)["instructions"].endswith(f"No: {no}. Yes: {yes}.")
    assert openai_question(focused)["choices"] == [
        {"value": v, "description": d} for v, d in zip(focused.options, focused.criteria)]
    assert openai_question(dq.step_done())["instructions"] == dq.step_done().instructions

    sent = []

    class Provider:
        name = "p"

        async def stream(self, messages, **_):
            sent.append(json.loads(messages[-1].content))
            yield '{"answers": [{"name": "addressed_to_agent", "type": "predicate", "probability": 1}]}'

    run(StructuredDecider(Provider()).decide([addressed]))
    assert sent[0]["questions"][0]["criteria"] == [no, yes]


# ------------------------------------------------- how its answers are read

def test_risk_calibration_keeps_the_order_and_only_touches_nano():
    raw = [0, 0.01, 0.1, 0.2, 0.5, 0.9, 1]
    nano = [calibrate_risk(x, 2, "opendecider-nano") for x in raw]
    assert nano == sorted(nano) and nano[0] == 0 and nano[-1] == 1
    assert nano[2] < 0.6 < nano[4]
    assert [calibrate_risk(x, 2, "another-model") for x in raw] == raw
    assert calibrate_risk(2, 5, "opendecider-nano") == pytest.approx(4 * calibrate_risk(0.5, 2, "opendecider-nano"))


def test_only_the_risk_question_is_calibrated(monkeypatch):
    reply = {"model": "opendecider-nano", "answers": {
        "risk": {"type": "score", "score": 0.5}, "urgency": {"type": "score", "score": 0.5}}}

    async def go():
        transport = httpx.MockTransport(lambda _: httpx.Response(200, json=reply))
        async with httpx.AsyncClient(transport=transport) as http:
            monkeypatch.setattr("skydrift.decide.systemone.client", lambda _: http)
            return await SystemOneDecider().decide([dq.risk(), dq.Question("urgency", "score", "?", levels=2)])

    risk, urgency = run(go())
    assert risk.score > 0.8 and urgency.score == 0.5


class Sure:
    """Answers one choice question with a fixed option and probability."""

    name = "sure"

    def __init__(self, pick, p):
        self.pick, self.p, self.options = pick, p, []

    async def decide(self, questions, **_):
        self.options = questions[0].options
        choice = next(o for o in self.options if self.pick in o)
        return [Answer(questions[0].name, "choice", choice=choice, probabilities={choice: self.p})]


@pytest.mark.parametrize("p, mode", [(0.59, "dictate"), (0.6, "vision_cua")])
def test_prose_is_typed_unless_the_model_is_sure_it_is_a_command(p, mode):
    route = run(route_utterance("the title looks better in bold", focused_is_text=True, app_name="Claude", decider=Sure("command", p)))
    assert route.mode == mode


@pytest.mark.parametrize("p, found", [(0.49, False), (0.5, True)])
def test_an_unsure_click_is_not_made(p, found):
    got = run(choose_element(Sure("Archive", p), "file it", [button("Reply"), button("Archive", 40)], timeout_s=1))
    assert (got is not None) is found


def test_controls_are_named_the_way_people_say_them():
    assert spoken_name(button("Reply")) == "Reply button"
    assert spoken_name({"role": "AXTextField", "placeholder": "Search"}) == "Search text field"
    assert spoken_name({"role": "AXStaticText", "value": "Total"}) == "Total static text"
    assert spoken_name({"role": None, "title": 3}) == ""


# ------------------------------------------------------------- live session

def find(chooser, elements, target="compose"):
    async def ax():
        return elements

    return run(Resolver(ax, None, lambda: None, chooser=chooser).find(target, wait_s=0))


def test_live_finds_an_element_late_in_the_ax_order():
    rows = [button(f"Row {i}", 100 + 20 * i) for i in range(60)]
    rows[55] = button("New message", 10)  # at the top of the window, late in the list
    found = find(Sure("New message", 0.9), rows)
    assert found is not None and (found.y, found.via) == (15, "ax+choice")


def test_live_never_clicks_a_guess_of_the_built_in_rules():
    rows = [button("Send later"), button("Archive", 40)]
    assert find(LocalDecider(), rows, "mail the thing later today") is None


def test_live_check_says_when_no_model_can_see():
    agent = SimpleNamespace(decider=FakeDecider({"risk": 0}))
    reply = asyncio.run(LiveAgent.tool_check(agent, "is it open?"))
    assert reply["ok"] is False and "newest frame" in reply["error"]
