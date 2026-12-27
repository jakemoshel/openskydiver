"""The demo steps through a whole session: the paper, the page beside the canvas, the diagram."""
import json

import pytest

import skydrift.server.dispatch as dispatch
import skydrift.server.session as session
from skydrift.safety.request import about_this_page

from test_review_fixes import REAL, next_event, planner, reply
from test_second_session import speak
from test_third_session import TOOLBAR
from test_tier0_and_safety import run, ws_client, ws_send

DIA = "Dia"
CAPS = ["ax.query", "ax.read"]
LISTING = "Showing 1-3 of 3 results\narXiv:2611.12393 [pdf]\nAutoBuddy\narXiv:2606.30306 [pdf, html]\nAlways-On Agents\narXiv:2606.30306v2"
DIAGRAM = 'diagram "Always-on agents" | a: Wakes up by itself | b: Remembers | a -> b: saves'


async def answer(ws, pages, elements=(), stop=lambda seen: seen and seen[-1]["line"].startswith("done")):
    """Like the Mac app. `pages`: what each kind of page read finds."""
    seen, reads = [], []
    while not stop(seen):
        kind, data = await next_event(ws, "computer.commands", "confirm.request", "ax.query")
        assert kind != "confirm.request", data
        if kind == "ax.query":
            reads.append(data.get("want"))
            await ws_send(ws, "ax.result", query_id=data["query_id"], app=DIA, elements=list(elements), truncated=False, text=pages.get(data.get("want")))
            continue
        seen.append(data["cmds"][0])
        await reply(ws, seen[-1], "")
    return seen, reads


@pytest.mark.parametrize("html,kind", [(True, "html"), (False, "abs")])
def test_the_second_paper_opens_as_a_web_page(monkeypatch, html, kind):
    async def has_html(paper):
        assert paper == "2606.30306"
        return html

    monkeypatch.setattr(session, "arxiv_has_html", has_html)

    async def go():
        async with ws_client(REAL, mode="background", capabilities=CAPS) as (ws, s):
            await speak(ws, s, "open the second paper", DIA)
            return await answer(ws, {"text": LISTING}, stop=bool)

    (cmd,), _ = run(go())
    assert cmd["verb"] == "open_url" and cmd["args"]["url"] == f"https://arxiv.org/{kind}/2606.30306"


def test_a_page_without_papers_goes_to_the_planner(monkeypatch):
    planner(monkeypatch, 'done "opened it"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=CAPS) as (ws, s):
            await speak(ws, s, "open the first result", DIA)
            return await answer(ws, {"text": "Ten blue links"})

    assert run(go())[0][0]["line"].startswith("done")


def test_the_paper_beside_the_canvas_is_explained_in_one_turn(monkeypatch):
    seen = planner(monkeypatch, f'{DIAGRAM}\ndone "They wake up by themselves."\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=CAPS) as (ws, s):
            s.last_ax_elements = TOOLBAR
            await speak(ws, s, "Can you visually explain this paper?", DIA)
            return await answer(ws, {"text_beside": "Agents that never sleep. " * 40, "text": "toolbar"}, TOOLBAR)

    cmds, reads = run(go())
    assert reads[:2] == [None, "text_beside"]
    assert "Agents that never sleep." in str(seen[0]) and "text" not in reads
    assert [c["line"] for c in cmds] == [DIAGRAM, 'done "They wake up by themselves."'] and len(seen) == 1
    assert cmds[0]["verb"] == "paste_drawing"
    assert json.loads(cmds[0]["args"]["text"])["type"] == "excalidraw/clipboard"


def test_without_a_canvas_nothing_is_pasted(monkeypatch):
    monkeypatch.setattr(dispatch, "CANVAS_WAIT_S", 0.3)
    seen = planner(monkeypatch, f"{DIAGRAM}\n", 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=CAPS) as (ws, s):
            await speak(ws, s, "show me how agents work", "Notes")
            return await answer(ws, {})

    cmds, _ = run(go())
    assert [c["line"] for c in cmds] == ['done "ok"'] and "no_canvas" in str(seen[1])


@pytest.mark.parametrize("text,yes", [
    ("visually explain this paper", True), ("What is the paper about?", True), ("summarize this article", True),
    ("open the paper", False), ("explain how to cook rice", False), ("close this page", False)])
def test_which_requests_need_the_page(text, yes):
    assert about_this_page(text) is yes


@pytest.mark.parametrize("elements,open_already", [(TOOLBAR, True), ((), False)])
def test_the_planner_knows_when_the_canvas_is_open(monkeypatch, elements, open_already):
    seen = planner(monkeypatch, 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=CAPS) as (ws, s):
            await speak(ws, s, "Explain this paper in a drawing", DIA)
            await answer(ws, {"text": "the paper", "text_beside": "the paper"}, elements)

    run(go())
    assert ("canvas is already open in front" in seen[0]) is open_already
