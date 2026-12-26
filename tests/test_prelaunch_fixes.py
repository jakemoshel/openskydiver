"""Regression tests for the pre-launch review: risky labels a decider scores
low, dictated prose, score rounding, risk criteria, and long AX lists."""
from __future__ import annotations

import json

import pytest

from skydrift.commands import Command, parse_line
from skydrift.config import Config
from skydrift.decide.base import Answer, Question, risk
from skydrift.decide.fake import FakeDecider
from skydrift.decide.systemone import wire_answers, wire_questions
from skydrift.decide.local import LocalDecider
from skydrift.decide.structured import answers, validate
from skydrift.safety.gate import SafetyGate
from skydrift.live.resolve import MAX_AX_CHOICES
from skydrift.server.session import Session
from test_tier0_and_safety import run, ws_client, ws_send, ws_until


def click(label):
    return Command("click", {"x": 1, "y": 2, "button": "left", "count": 1}, raw="click 1 2",
                   target_label=label, role="AXButton")


def dictated(text, app="Notes", role="AXTextArea"):
    """The command session.py builds for dictation."""
    return Command("type", {"text": text}, raw=f"type {json.dumps(text)}", role=role, app=app)


# ------------------------------------------------------------ risky labels

@pytest.mark.parametrize("label", [
    "Checkout", "Check out", "Place order", "Transfer $500", "Wire money", "Tweet", "Payment", "Format disk",
    "Sent", "Drop table", "Delete permanently", "Signout", "Logout",
])
def test_a_low_score_never_drops_a_confirmation(label):
    low = FakeDecider({"risk": 0.0})
    assert run(SafetyGate(low).check(click(label))).action == "confirm"
    assert low.calls == []


def test_labels_that_only_contain_a_risky_word_are_not_risky():
    gate = SafetyGate(FakeDecider({"risk": 0.0}))
    for label in ("Formatting", "Border", "Wireless", "Reorder columns", "Information"):
        assert run(gate.check(click(label))).action == "allow", label


# --------------------------------------------------------------- dictation

@pytest.mark.parametrize("decider", [LocalDecider(), FakeDecider({"risk": 4})])
@pytest.mark.parametrize("role", ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"])
@pytest.mark.parametrize("text", ["please send me the report", "I will order lunch"])
def test_dictated_prose_is_typed_without_asking(text, role, decider):
    assert run(SafetyGate(decider).check(dictated(text, role=role))).action == "allow"


@pytest.mark.parametrize("text, app, action", [
    ("rm -rf /", "Notes", "deny"),
    ("sudo reboot", "Notes", "deny"),
    ("hello\n", "Notes", "confirm"),
    ("hello\r", "Notes", "confirm"),
    *[("please send me the report", app, "confirm") for app in (
        "Terminal", "iTerm2", "Warp", "Ghostty", "Alacritty", "System Settings", "Terminal.app",
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "org.alacritty", "com.apple.systempreferences",
    )],
])
def test_dictation_keeps_the_hard_rules(text, app, action):
    assert run(SafetyGate(FakeDecider({"risk": 0})).check(dictated(text, app=app))).action == action


@pytest.mark.parametrize("cmd", [
    parse_line('type "please send me the report"'),  # a planner line has no focused role
    dictated("please send me the report", role="AXSecureTextField"),
    dictated("please send me the report", role="AXWebArea"),
    dictated("please send me the report", app=""),
])
def test_other_typing_still_gets_a_risk_score(cmd):
    assert run(SafetyGate(LocalDecider()).check(cmd)).action == "confirm"


@pytest.mark.parametrize("text", ["please send me the report", "I will order lunch"])
def test_dictated_prose_reaches_the_app_without_a_confirmation(text):
    async def go():
        cfg = Config(provider="fake", decider="local")
        async with ws_client(cfg, mode="background") as (ws, _):
            say = dict(text=f"type {text}", focused_is_text=True, focused_role="AXTextArea")
            await ws_send(ws, "input.text.final", app_name="Notes", **say)
            assert (await ws_until(ws, "computer.safety.finished"))["outcome"] == "allow"
            cmd = (await ws_until(ws, "computer.commands"))["cmds"][0]
            assert cmd["line"] == f'type "{text}"'
            await ws_send(ws, "computer.command.results", results=[dict(cmd_id=cmd["cmd_id"], at=1, ok=True, error="")])
            await ws_send(ws, "input.text.final", app_name="Terminal", **say)
            assert text in (await ws_until(ws, "confirm.request"))["summary"]

    run(go())


# ---------------------------------------------------------- score rounding

def scored(value, levels=5):
    reply = {"answers": {"risk": {"type": "score", "score": value}}}
    return answers([risk(levels)], wire_answers(reply), "test", 0)[0].score


@pytest.mark.parametrize("value, score", [
    (4.00000012, 4.0), (-0.0000001, 0.0), (4, 4.0), (0, 0.0), (2.4, 2.4), (3.9999999, 3.9999999),
])
def test_score_rounding_error_is_clamped(value, score):
    assert scored(value) == score


@pytest.mark.parametrize("value", [4.5, 5.5, -1.0, 4.001, -0.001, float("nan"), float("inf"), True, "4", None])
def test_scores_out_of_range_are_refused(value):
    with pytest.raises(ValueError):
        scored(value)


def test_score_range_follows_the_number_of_levels():
    assert scored(2.0000001, levels=3) == 2.0
    with pytest.raises(ValueError):
        scored(2.5, levels=3)


# ----------------------------------------------------------- risk criteria

def test_risk_levels_say_what_they_mean():
    question = wire_questions([risk()])["risk"]
    assert question["type"] == "score"
    assert [c.split(":")[0] for c in question["criteria"]] == ["Harmless", "Hard to undo"]


@pytest.mark.parametrize("question, count", [
    (risk(3), 3), (risk(10), 10), (Question("urgency", "score", "How urgent?"), 5),
])
def test_other_scales_fall_back_to_numbered_levels(question, count):
    validate([question])
    criteria = wire_questions([question])[question.name]["criteria"]
    assert criteria == [f"Level {i} on a scale from 0 to {count - 1}" for i in range(count)]


@pytest.mark.parametrize("question", [
    Question("x", "score", "?", levels=3, criteria=["low", "high"]),
    Question("x", "predicate", "?", criteria=["yes"]),
    Question("x", "choice", "?", options=["a", "b"], criteria=["only a"]),
])
def test_criteria_must_match_the_possible_answers(question):
    with pytest.raises(ValueError, match="criterion"):
        validate([question])


# ---------------------------------------------------------- long AX lists

class Picker:
    """Chooses the option that contains `name`, like a model that reads the list."""

    name = "picker"

    def __init__(self, name):
        self.wanted = name
        self.options = []
        self.text = ""

    async def decide(self, questions, *, text="", images=(), state=None):
        self.options, self.text = questions[0].options, text
        choice = next((o for o in self.options if self.wanted in o), "none of these")
        return [Answer("target", "choice", choice=choice)]


def choose(monkeypatch, target, elements, wanted):
    picker = Picker(wanted)
    monkeypatch.setattr("skydrift.server.session.get_decider", lambda *_: picker)

    async def go():
        s = Session(Config(provider="fake", decider="fake"))
        try:
            return await s._tier1_ax_choose(target, {"app": "Mail", "elements": elements})
        finally:
            await s.close()

    return run(go()), picker


def rows(count=60, title="Row {}"):
    return [{"role": "AXButton", "title": title.format(i), "x": 10, "y": 100 + 20 * i, "w": 50, "h": 10}
            for i in range(count)]


@pytest.mark.parametrize("target, title, y", [
    ("send", "Send Feedback", 5000),  # shares a word, though it is at the bottom of the window
    ("compose", "New message", 10),   # shares none, but it is at the top of the window
])
def test_tier1_finds_an_element_late_in_the_ax_order(monkeypatch, target, title, y):
    elements = rows()
    elements[55] = {"role": "AXButton", "title": title, "x": 10, "y": y, "w": 50, "h": 10}
    cmd, picker = choose(monkeypatch, target, elements, title)
    assert cmd is not None and cmd.target_label == title and cmd.args["y"] == y + 5
    assert len(picker.options) == MAX_AX_CHOICES + 1 and picker.options[-1] == "none of these"
    # Numbered top to bottom.
    heights = {f"{e['title']} button": e["y"] for e in elements}
    shown = [heights[o.split(". ", 1)[1]] for o in picker.options[:-1]]
    assert shown == sorted(shown)
    assert picker.text == f"User request: click {target}"


def test_tier1_best_match_survives_many_partial_matches(monkeypatch):
    elements = rows(title="Send {}")
    elements[55]["title"] = "Send Feedback"
    cmd, _ = choose(monkeypatch, "send feedback", elements, "Send Feedback")
    assert cmd is not None and cmd.target_label == "Send Feedback"


def test_tier1_drops_nameless_elements_first(monkeypatch):
    elements = rows()
    for e in elements[:50]:
        e["title"] = "\n"  # empty once sanitized
    cmd, _ = choose(monkeypatch, "compose", elements, "Row 55")
    assert cmd is not None and cmd.target_label == "Row 55"


def test_tier1_keeps_a_target_made_of_stop_words(monkeypatch):
    elements = rows()
    elements[55]["title"] = "Open"
    cmd, _ = choose(monkeypatch, "open", elements, "Open")
    assert cmd is not None and cmd.target_label == "Open"


def test_tier1_short_lists_keep_every_visible_element(monkeypatch):
    elements = rows(MAX_AX_CHOICES)[::-1] + [dict(rows(1)[0], title="Hidden", w=0), "junk"]
    _, picker = choose(monkeypatch, "row", elements, "nothing")
    assert picker.options == [f"{i + 1}. Row {i} button" for i in range(MAX_AX_CHOICES)] + ["none of these"]
