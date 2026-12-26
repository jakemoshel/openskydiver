"""Failures from the live demo (2026-12-16, 23:25 to 23:41): questions while drawing, lost
strokes, orders typed into an email as text, and a request dropped by the next sound."""
import asyncio
import json

import pytest

from skydrift.commands import parse_line
from skydrift.decide.local import LocalDecider
from skydrift.decide.fake import FakeDecider
from skydrift.router import fix_at_sign, route_utterance
from skydrift.safety.gate import SafetyGate
from skydrift.safety.request import asked_to_draw, shows_canvas
from skydrift.server.session import HEADER

from test_asked_for_it import T3
from test_review_fixes import REAL, jpeg, next_command, next_event, planner, push_frame, reply
from test_second_session import drive, field, new_picture, speak
from test_tier0_and_safety import run, ws_client, ws_send

DIA = "Dia"
TO = dict(focused_is_text=True, focused_role="AXComboBox")
BODY = dict(focused_is_text=True, focused_role="AXTextArea")


def button(name, x=10, role="AXRadioButton"):
    return {"title": name, "role": role, "x": x, "y": 10, "w": 20, "h": 20}


TOOLBAR = [button(n, 10 + 30 * i) for i, n in enumerate(("Selection", "Rectangle", "Ellipse", "Arrow", "Line", "Draw", "Eraser"))]


class AlwaysRisky(FakeDecider):
    """The decision model scores a lone "press o" 0.63 to 0.69."""

    def __init__(self):
        super().__init__({"risk": 4})


def gate(request="", app=DIA):
    g = SafetyGate(AlwaysRisky(), live=True)
    g.request = request
    return g


def judged(g, *lines, app=DIA):
    out = []
    for line in lines:
        cmd = parse_line(line)
        cmd.app = app
        out.append(run(g.check(cmd)).action)
    return out


# ------------------------------------------------------------ drawing asks nothing

STROKES = ("press o", "drag 10 10 90 90", "press p", "move 20 20", "hold mouse", "move 40 45", "move 60 40", "release mouse",
           "press shift+2", "press backspace", "click 50 50", 'click 50 50 "smile start"', 'type "x"')


@pytest.mark.parametrize("request_", [
    "Can you draw your own face?", "draw something there", "sketch a house in Excalidraw", "Doodle a cat", "paint a sunset",
])
def test_drawing_never_asks(request_):
    # Without a confirm callback, a question ends as "deny".
    assert judged(gate(request_), *STROKES) == ["allow"] * len(STROKES)


def test_the_same_keys_still_ask_when_nobody_draws():
    g = gate("open the second email")
    assert judged(g, "press o", "hold mouse", "drag 1 1 9 9") == ["deny"] * 3


@pytest.mark.parametrize("line, app", [
    ('click 5 5 "Send"', DIA), ('click 5 5 "Delete account"', DIA), ("press cmd+delete", DIA), ("press cmd+q", DIA), ("press return", DIA),
    ("drag 1 1 9 9", "Finder"), ("press x", "Terminal"), ("hold mouse", "Finder"), ("press e", "Mail"), ("hold cmd", DIA),
])
def test_a_drawing_request_does_not_open_anything_else(line, app):
    assert judged(gate("draw a cat"), line, app=app) == ["deny"]


@pytest.mark.parametrize("text, yes", [
    ("draw a face", True), ("Can you open Canva and draw something", True), ("sketch it", True),
    ("withdraw the money", False), ("draw up a contract and send it", False), ("draw a box around the limits", False),
    ("don't draw anything", False), ("show me the drawer", False), ("", False),
])
def test_what_counts_as_a_request_to_draw(text, yes):
    assert asked_to_draw(text) is yes


def test_a_drawing_toolbar_is_recognised():
    assert shows_canvas(TOOLBAR)
    assert shows_canvas([{**e, "title": f"{e['title']} — {i}"} for i, e in enumerate(TOOLBAR)])
    assert not shows_canvas([button(n) for n in ("Draw", "Send", "Line", "Reply", "Compose")])
    assert not shows_canvas([button("Rectangle, Ellipse, Arrow, Line", role="AXLink")])
    assert not shows_canvas([])


def test_a_follow_up_on_a_canvas_does_not_ask(monkeypatch):
    planner(monkeypatch, 'press o\ndrag 10 10 40 40\npress backspace\ndone "bigger"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["ax.query", "ax.read"]) as (ws, s):
            monkeypatch.setattr(s, "decider", lambda *a, **k: AlwaysRisky())
            await speak(ws, s, "make the left eye bigger", DIA)
            return await drive(ws, elements=TOOLBAR, focused=field("AXGroup"), app=DIA)

    assert run(go()) == ["press o", "drag 10 10 40 40", "press backspace", 'done "bigger"']


def test_strokes_survive_a_canvas_that_changed(monkeypatch):
    """Every stroke changes the canvas, so each later stroke of the turn was dropped as stale."""
    planner(monkeypatch, 'drag 10 10 60 60\ndrag 12 12 50 50\ndone "drawn"\n')

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await speak(ws, s, "draw a face", DIA)
            first = await next_command(ws)
            now = s.clock.now
            s.clock.now = lambda: now() + 5  # the planner took its time
            await ws.send(HEADER.pack(1, now() + 5, 2) + jpeg("black"))
            while s.ring.newest().seq != 2:
                await s.ring.wait_for(lambda f: f.seq == 2, 2)
            await reply(ws, first)
            second = await next_command(ws)
            assert (second["line"], second["frame_seq"]) == ("drag 12 12 50 50", 2)

    run(go())


# ------------------------------------------------------------ deleting text in a text box

def test_backspace_in_a_text_box_does_not_ask(monkeypatch):
    planner(monkeypatch, 'press cmd+a\npress backspace\ndone "empty"\n')

    async def go(role):
        async with ws_client(REAL, mode="background", capabilities=["ax.query", "ax.read"]) as (ws, s):
            monkeypatch.setattr(s, "decider", lambda *a, **k: AlwaysRisky())
            await speak(ws, s, "Remove all the text here.", DIA)
            return await drive(ws, focused=field(role))

    assert run(go("AXComboBox")) == ["press cmd+a", "press backspace", 'done "empty"']
    assert run(go("AXList")) == ["press cmd+a", "ASKED press backspace"]


def test_line_breaks_in_an_email_body_do_not_ask(monkeypatch):
    lines = ['type "Dear Mira,\\n\\nI will reach by nine."', 'done "written"']
    planner(monkeypatch, "\n".join(lines) + "\n")

    async def go(label, role="AXTextArea"):
        async with ws_client(REAL, mode="background", capabilities=["ax.query", "ax.read"]) as (ws, s):
            await speak(ws, s, "write that I reach by nine", DIA)
            return await drive(ws, focused=field(role, label))

    assert run(go("Message Body")) == lines
    assert run(go("Message #general"))[0].startswith("ASKED")
    assert run(go("Message Body", "AXTextField"))[0].startswith("ASKED")


def test_pasting_a_picture_it_just_took_does_not_ask():
    assert judged(gate("put that picture in the doc"), "copy_region 1 1 50 50", "press cmd+v") == ["allow", "allow"]
    assert judged(gate("put that picture in the doc"), "press cmd+v") == ["deny"]
    assert judged(gate("run it"), "copy_region 1 1 50 50", "press cmd+v", app="Terminal")[-1] == "deny"


# ------------------------------------------------------------ orders are not text

@pytest.mark.parametrize("text", [
    "Okay, can you open paint and sort of draw yourself portrait? Let's see.",
    "Can you scroll down like fifty percent in the conclusions section and tell me what are the limitations?",
    "Can you write the mail? First, write the subject and the email.",
    "I have removed the email. Can you write it again: mira sharma x @gmail.com",
    "Hey, can you check? We have an email open, can you send that mail?",
    "Add a subject", "Change the second line", "Make it shorter",
])
def test_an_order_said_into_a_text_box_goes_to_the_planner(text):
    d = run(route_utterance(text, **BODY, app_name=DIA, decider=LocalDecider()))
    assert d.mode == "vision_cua"


@pytest.mark.parametrize("text", ["Mm.", "They cry.", "It's actually very good buy.", "So the underlying engineering is pretty good."])
def test_talk_is_not_typed_into_a_text_box(text):
    assert not run(route_utterance(text, **TO, app_name=DIA, decider=LocalDecider())).addressed


@pytest.mark.parametrize("text, typed", [
    ("type hello world", "hello world"), ("Okay, type: see you at five", "see you at five"),
    ("Can you dictate I will be late today", "I will be late today"), ("type, um, hello", "hello"),
])
def test_type_types_the_words(text, typed):
    d = run(route_utterance(text, **BODY, app_name="Notes", decider=LocalDecider()))
    assert (d.mode, d.text) == ("dictate", typed)


def test_the_prompt_box_of_an_ai_app_still_takes_the_words():
    d = run(route_utterance("refactor the login page", **BODY, app_name=T3, decider=LocalDecider()))
    assert (d.mode, d.text) == ("dictate", "refactor the login page")


def test_typing_goes_on_after_a_short_pause():
    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await speak(ws, s, "type I will be late today", DIA, **BODY)
            first = await next_command(ws)
            await reply(ws, first)
            await ws_send(ws, "input.text.final", text="The train is not moving.", app_name=DIA, heard={"speech_ms": 1500}, **BODY)
            second = await next_command(ws)
            await reply(ws, second)
            return first["line"], second["line"]

    assert run(go()) == ('type "I will be late today"', 'type " The train is not moving."')


def test_a_sound_does_not_drop_the_request_before_it(monkeypatch):
    """"Yes, now can you send this mail?" was lost: the next sound came 0.12 s after it."""
    planner(monkeypatch, 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.final", text="Yes, now can you send this mail?", app_name=DIA, **BODY)
            await ws_send(ws, "input.barge_in")
            return (await next_command(ws))["line"]

    assert run(go()) == 'done "ok"'


# ------------------------------------------------------------ misheard words

@pytest.mark.parametrize("heard, fixed", [
    ("mira x at the rate gmail.com", "mira x@gmail.com"), ("mira at therate example.org", "mira@example.org"),
    ("mira at the redgmail.com", "mira@gmail.com"), ("mira at the reggmail.com", "mira@gmail.com"),
    ("mira at the readgmail.com", "mira@gmail.com"), ("M I R A at the regime.com", "M I R A@gmail.com"),
    ("look at the rate of change", "look at the rate of change"), ("look at the redhat.com page", "look at the redhat.com page"),
])
def test_at_the_rate_is_the_at_sign(heard, fixed):
    assert fix_at_sign(heard) == fixed


def test_the_planner_sees_the_whole_spelled_address():
    from skydrift.server.session import Exchange, format_exchanges

    said = "Now I want you to make some changes in the email address that you have written. The spelling should be M I R A S H A R M A I X at the regime.com"
    hint = format_exchanges([Exchange(1.0, said, DIA, said="Did you mean a or b?", status="asked")], 5.0)
    assert json.dumps(said) in hint


# ------------------------------------------------------------ found in review

@pytest.mark.parametrize("text", [
    "draw $500 from my account", "draw the conclusion from this page", "Draw attention to the delete button",
    "sketch the budget in the spreadsheet and email it", "draw 500 dollars",
])
def test_other_uses_of_draw_open_nothing(text):
    assert not asked_to_draw(text)


def test_a_page_with_a_toolbar_does_not_free_clicks_without_a_name():
    g = gate("read this page")
    g.canvas_shown = True
    assert judged(g, "click 5 5") == ["deny"]
    assert judged(g, "press o", "drag 1 1 9 9") == ["allow", "allow"]


def test_only_strokes_land_on_a_changed_screen():
    """A dialog may have opened under the point of a click."""
    for canvas, line, stroke in ((False, "click 5 5", False), (True, "click 5 5", True), (False, "drag 1 1 9 9", True)):
        g = gate("draw a cat")
        g.canvas_shown = canvas
        cmd = parse_line(line)
        cmd.app = DIA
        run(g.check(cmd))
        assert cmd.stroke is stroke, (canvas, line)


def test_an_empty_copy_may_leave_a_password_on_the_clipboard():
    assert judged(gate("put that in the doc"), "press cmd+c", "press cmd+v")[-1] == "deny"


@pytest.mark.parametrize("app, line", [
    ("Slack", 'type "a\\nb"'), (DIA, 'type "hello\\n"'), (DIA, "press return"),
])
def test_a_box_that_calls_itself_message_body_gets_no_more(monkeypatch, app, line):
    planner(monkeypatch, line + "\n")

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["ax.query", "ax.read"]) as (ws, s):
            await speak(ws, s, "write a b", app)
            return (await drive(ws, focused=field("AXTextArea", "Message Body")))[-1]

    assert run(go()).startswith("ASKED")


@pytest.mark.parametrize("text", ["That is great. Can you believe it?", "It was fine. Could you hear that?"])
def test_a_question_to_a_friend_is_not_an_order(text):
    from skydrift.router import is_order

    assert not is_order(text)


def test_type_of_is_not_an_order_to_type():
    d = run(route_utterance("type of person I am", **BODY, app_name="Notes", decider=LocalDecider()))
    assert d.mode != "dictate"


def test_stop_ends_the_typing():
    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await speak(ws, s, "type I will be late today", DIA, **BODY)
            await reply(ws, await next_command(ws))
            while s._typed_into is None:
                await asyncio.sleep(0.01)
            assert s._still_typing({"app_name": DIA})
            await ws_send(ws, "input.text.final", text="stop", app_name=DIA, **BODY)
            for _ in range(100):
                if s._typed_into is None:
                    return True
                await asyncio.sleep(0.01)

    assert run(go())


# ------------------------------------------------------------ found by drawing for real

def test_a_stroke_the_app_calls_stale_is_sent_again(monkeypatch):
    """The Mac app had seen a newer picture than the one the stroke named."""
    planner(monkeypatch, 'drag 10 10 60 60\ndone "drawn"\n', 'done "gave up"\n')

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await speak(ws, s, "draw a face", DIA)
            cmd = await next_command(ws)
            await reply(ws, cmd, "stale_target")
            await new_picture(ws)
            again = await next_command(ws)
            await reply(ws, again)
            return cmd["line"], again["line"], again["frame_seq"], (await next_command(ws))["line"]

    assert run(go()) == ("drag 10 10 60 60", "drag 10 10 60 60", 2, 'done "drawn"')


def test_a_failed_stroke_lets_go_of_the_mouse(monkeypatch):
    """Holding the mouse ended the task with KeyError 'mouse_left', and the button stayed down while the planner thought."""
    planner(monkeypatch, 'hold mouse\nmove 20 20\nmove 30 30\n', 'done "drawn"\n')

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await speak(ws, s, "draw a face", DIA)
            await reply(ws, await next_command(ws))
            await ws_send(ws, "client.state", held=["mouse_left"])
            await reply(ws, await next_command(ws), "off_target_window")
            release = await next_command(ws)
            assert release["line"] == "release all"
            await ws_send(ws, "client.state", held=[])
            await reply(ws, release)
            await new_picture(ws)
            return (await next_command(ws))["line"]

    assert run(go()) == 'done "drawn"'


@pytest.mark.parametrize(("text", "reason"), [
    ("Show me the Search button.", "local_annotation"),
    ("Where is the Search field?", "local_annotation"),
    ("show me where to click", "visual_guidance"),
    ("Which button should I use?", "visual_guidance"),
    ("where do I tap?", "visual_guidance"),
    ("point me to Settings", "visual_guidance"),
    ("show me the Search button, actually the Filters button", "visual_guidance"),
    ("type show me where to click", "explicit_type"),
    ("show me my downloads", "vision_fallback"),
    ("click the Search button", "ax_click_target"),
])
def test_guidance_in_focused_field(text, reason):
    decision = asyncio.run(route_utterance(text, focused_is_text=True))
    assert decision.reason == reason
    if reason == "explicit_type":
        assert decision.text == "show me where to click"
