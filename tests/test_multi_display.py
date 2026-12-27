"""Ticket 07: the brain follows the display the client captures. Frames, AX
labels and points of one display are never used on another, and a client with
one monitor (or an old one) pays nothing for it."""
from __future__ import annotations

import asyncio
import json
import time

import pytest

from skydrift.brain.prompt import SYSTEM_PROMPT
from skydrift.commands import grid_to_frame, parse_line
from skydrift.config import Config
from skydrift.decide.fake import FakeDecider
from skydrift.fastpath import FastPath
from skydrift.providers.fake import FakeProvider
from skydrift.server.dispatch import LAUNCH_CONTEXT_PENDING, WireGate, WireSink, display_id, stale, wait_for_launch_view
from skydrift.server.session import HEADER, Session
from skydrift.types import Frame
from test_review_fixes import BUTTON, REAL, jpeg, next_command, next_event, planner
from test_tier0_and_safety import run, ws_client, ws_send, ws_until

D1, D2, D3 = 1, 2, 3
MAYBE_OLD = "The screenshot may still show another display."
COLORS = ("white", "red", "green", "blue", "black")


def session(display=None, **cfg):
    s = Session(Config(provider="fake", decider="fake", **cfg))
    if display is not None:
        put(s, display)
    return s


def put(s, display, seq=None, color="white", t=None):
    """A frame that reached the ring, as `media` plus its metadata leave it."""
    return s.ring.push(
        Frame(jpeg(color), 128, 96, s.clock.now() if t is None else t, meta={"display": display}), seq=seq
    )


async def show(ws, s, seq, display=None, color="white"):
    """Send one frame over the wire, with metadata when the client has any."""
    await ws.send(HEADER.pack(1, 0.5, seq) + jpeg(color))
    if display is not None:
        await ws_send(ws, "media.frame.meta", seq=seq, display=display)
    async with asyncio.timeout(2):
        while not (
            (f := s.ring.newest()) and f.seq == seq and (display is None or f.meta["display"] == display)
        ):
            await asyncio.sleep(0.002)


async def answer(ws, cmd, observed=None, error=""):
    result = dict(cmd_id=cmd["cmd_id"], at=1, ok=not error, error=error)
    if observed is not None:
        result["observed"] = observed
    await ws_send(ws, "computer.command.results", results=[result])


def event(kind, **data):
    return json.dumps(dict(type=kind, data=data))


async def timed(coro):
    t0 = time.monotonic()
    return await coro, time.monotonic() - t0


# ------------------------------------------------------------- on_display

def test_on_display_is_free_without_a_wish_or_when_already_there(monkeypatch):
    async def go():
        s = session(D1)

        async def never(*a, **kw):
            raise AssertionError("waited although the display is right")

        monkeypatch.setattr(s.ring, "wait_for", never)
        assert await s.on_display()
        s.want(D1)
        assert await s.on_display() and s.want_display is None
        # No frame at all and no wish: nothing to wait for either.
        empty = session()
        monkeypatch.setattr(empty.ring, "wait_for", never)
        assert await empty.on_display()

    run(go())


def test_on_display_waits_for_a_later_frame_without_deadlock():
    async def go():
        s = session(D1)
        s.want(D2)

        async def switch():
            await asyncio.sleep(0.08)
            put(s, D1)
            await asyncio.sleep(0.04)
            put(s, D2)

        job = asyncio.create_task(switch())
        # A predicate that touches the ring would hang the whole loop here.
        ok, took = await timed(asyncio.wait_for(s.on_display(), 3))
        await job
        assert ok and 0.1 <= took < 0.6
        assert s.want_display is None and s.ring.newest().meta["display"] == D2

    run(go())


def test_on_display_ignores_an_old_frame_of_the_wanted_display_and_times_out():
    async def go():
        s = session(D2)
        put(s, D1)
        await asyncio.sleep(0.01)
        s.want(D2)
        ok, took = await timed(s.on_display())
        assert not ok and 0.95 <= took < 1.4
        # The wish is spent: the next caller does not pay again.
        ok, took = await timed(s.on_display())
        assert ok and took < 0.05

    run(go())


def test_a_newer_wish_survives_the_end_of_an_older_wait():
    async def go():
        s = session(D1)
        s.want(D2)
        wait = asyncio.create_task(s.on_display(0.1))
        await asyncio.sleep(0.02)
        s.want(D3)
        assert not await wait and s.want_display == D3

    run(go())


# ------------------------------------------------- metadata and validation

def test_frames_start_with_the_display_of_the_last_metadata():
    async def go():
        s = Session(Config())
        await s.create(dict(displays=[{"id": D1}]))
        s.media(HEADER.pack(1, 0.5, 1) + jpeg())
        assert s.ring.newest().meta["display"] == D1
        await s.receive(event("media.frame.meta", seq=1, display=D2))
        s.media(HEADER.pack(1, 0.6, 2) + jpeg())
        assert s.ring.newest().meta["display"] == D2 == s.display
        # Metadata without a display changes nothing, and a bad one is refused.
        await s.receive(event("media.frame.meta", seq=2, scale=2))
        for bad in (True, "2", -1, 2.0, 1 << 32):
            with pytest.raises(ValueError):
                await s.receive(event("media.frame.meta", seq=2, display=bad))
        assert s.display == D2 and s.ring.newest().meta["display"] == D2

    run(go())


def test_a_wish_ends_when_its_display_arrives():
    """Otherwise a later switch by the user would cost the next task 1 s."""
    async def go():
        s = session()
        s.want(D2)
        for seq, display in ((1, D1), (2, D2), (3, D3)):
            s.media(HEADER.pack(1, 0.5, seq) + jpeg())
            await s.receive(event("media.frame.meta", seq=seq, display=display))
            assert s.want_display == (D2 if seq == 1 else None)
        ok, took = await timed(s.on_display())
        assert ok and took < 0.05

    run(go())


@pytest.mark.parametrize("value, ok", [
    (0, True), (7, True), (0xFFFFFFFF, True), (-1, False), (1 << 32, False), (True, False),
    ("2", False), (2.0, False), (None, False), ([], False),
])
def test_display_id(value, ok):
    assert display_id(value) == (value if ok else None)


@pytest.mark.parametrize("bad", ["2", -1, 1 << 32, True, 2.5, None, {}])
def test_bad_displays_on_an_utterance_are_ignored(bad):
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.final", text="scroll down", display=bad)
            cmd = await next_command(ws)
            assert cmd["line"].startswith("scroll ") and s.want_display is None
            await answer(ws, cmd)

    run(go())


# ------------------------------------------------------------ planner turns

def test_the_turn_after_open_app_gets_a_frame_of_the_new_display(monkeypatch):
    shown = []
    turns = ['open_app "Dia"\n', 'done "ok"\n']

    class Planner(FakeProvider):
        async def stream(self, messages, images=(), **kw):
            shown.append(([f.meta["display"] for f in images], messages[-1].content))
            yield turns[min(len(shown), 2) - 1]

    monkeypatch.setattr("skydrift.server.session.get_provider", lambda *_: Planner())

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.append", text="look at my browser", display=D1)
            cmd = await next_command(ws)
            await answer(ws, cmd, {"app": "Dia", "display": str(D3), "window_visible": "true"})
            await asyncio.sleep(0.15)
            assert len(shown) == 1  # still waiting for the new display
            await show(ws, s, 2, D3)
            await answer(ws, await next_command(ws))
            assert [d for d, _ in shown] == [[D1], [D3]]
            assert "no window" not in shown[1][1] and MAYBE_OLD not in shown[1][1]

    run(go())


@pytest.mark.parametrize("visible, told", [("false", True), ("true", False), (None, False)])
def test_an_app_without_a_visible_window_is_not_opened_again(monkeypatch, visible, told):
    seen = planner(monkeypatch, 'open_app "Dia"\n', "wait 1\n", 'done "ok"\n')

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.append", text="look at my browser")
            await answer(ws, await next_command(ws), None if visible is None else {"window_visible": visible})
            await answer(ws, await next_command(ws))
            await next_command(ws)
            text = 'The opening command succeeded for "Dia", but no window was confirmed yet.'
            assert (text in seen[1]) is told
            assert "cmd+n" not in seen[1]
            assert text not in seen[2]  # `wait` does not repeat what open_app reported

    run(go())


def test_a_failed_open_app_says_nothing_about_windows(monkeypatch):
    seen = planner(monkeypatch, 'open_app "Dia"\n', 'done "ok"\n')

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.append", text="look at my browser")
            await answer(ws, await next_command(ws), {"window_visible": "false"}, error="app_not_installed")
            await next_command(ws)
            assert "app_not_installed" in seen[1] and "no window was confirmed" not in seen[1]

    run(go())


@pytest.mark.parametrize("launch", ['open_app "Dia"', 'open_url "https://example.com" "Dia"'])
def test_unconfirmed_launch_requires_both_the_new_app_and_a_fresh_view(monkeypatch, launch):
    async def go():
        s = session(D1)
        s.cmd_id = "test"
        s.local = False
        s.state["frontmost_app"] = "Notes"
        sink_before = WireSink(s)
        before = s.ring.newest()
        posted = []

        async def request(_id, kind, _timeout, *, cmds):
            assert kind == "computer.commands"
            posted.extend(item["line"] for item in cmds)
            if len(posted) == 1:
                return {"ok": True, "observed": {"app": "Dia", "window_visible": "false"}}
            return {"ok": True}

        monkeypatch.setattr(s, "request", request)
        assert (await sink_before.execute(parse_line(launch), before)).error is None
        assert s.opened_app == "Dia"  # preserve the useful launch identity, not proof of focus
        sink_after = WireSink(s)  # also cover handoff to a newly created planner
        follow = parse_line('type "search query"')

        changed = put(s, D1, color="blue")
        assert (await sink_after.execute(follow, changed)).error == LAUNCH_CONTEXT_PENDING
        s.state["frontmost_app"] = "Dia"
        assert (await sink_after.execute(follow, before)).error == LAUNCH_CONTEXT_PENDING
        unchanged = put(s, D1, color="white")
        assert (await sink_after.execute(follow, unchanged)).error == LAUNCH_CONTEXT_PENDING
        assert posted == [launch]

        ready = put(s, D1, color="blue")
        assert (await sink_after.execute(follow, ready)).error is None
        assert posted == [launch, 'type "search query"']
        assert s.launch_context is None

    run(go())


def test_late_launch_does_not_click_another_display_when_ax_can_verify_windows(monkeypatch):
    async def go():
        s = session(D1)
        s.capabilities = {"ax.query"}
        s.cmd_id = "test"
        s.local = False
        s.launch_context = (s.generation, "Dia", s.ring.newest())
        s.state["frontmost_app"] = "Dia"
        fresh = put(s, D1, color="blue")
        muted = []

        async def request(*_, **__):
            muted.append(True)
            return {"ok": True}

        monkeypatch.setattr(s, "request", request)
        sink = WireSink(s)
        click = parse_line("click 20 20")
        assert (await sink.execute(click, fresh)).error == LAUNCH_CONTEXT_PENDING
        s.last_ax_app = "Dia"
        s.last_ax_t = s.clock.now()
        s.ax_windows = [[0, 0, 40, 40]]
        s.last_ax_display = D2
        assert (await sink.execute(click, fresh)).error == LAUNCH_CONTEXT_PENDING
        assert not muted

        s.last_ax_display = D1
        assert (await sink.execute(click, fresh)).error is None
        assert muted == [True]

    run(go())


def test_launch_view_wait_exits_on_the_new_context_without_a_fixed_delay():
    async def go():
        s = session(D1)
        before = s.ring.newest()
        s.state["frontmost_app"] = "Notes"
        s.launch_context = (s.generation, "Dia", before)
        pending = asyncio.create_task(wait_for_launch_view(s))
        await asyncio.sleep(0)
        put(s, D1, color="blue")
        await asyncio.sleep(0)
        assert not pending.done()
        await s.receive(json.dumps({"type": "client.state", "data": {"frontmost_app": "Dia"}}))
        await asyncio.wait_for(pending, 0.04)

    run(go())


def test_unconfirmed_launch_does_not_block_a_genuinely_new_request(monkeypatch):
    async def go():
        s = session(D1)
        s.cmd_id = "test"
        s.local = False
        frame = s.ring.newest()
        s.launch_context = (s.generation, "Dia", frame)
        s.generation += 1

        async def request(*_, **__):
            return {"ok": True}

        monkeypatch.setattr(s, "request", request)
        assert (await WireSink(s).execute(parse_line("press cmd+n"), frame)).error is None

    run(go())


def test_a_task_waits_for_its_display_and_warns_only_once(monkeypatch):
    seen = planner(monkeypatch, "wait 1\n", 'done "ok"\n')

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await show(ws, s, 1, D1)
            t0 = time.monotonic()
            await ws_send(ws, "input.text.append", text="look at my browser", display=D2)
            await answer(ws, await next_command(ws))
            assert 0.9 <= time.monotonic() - t0 < 2
            await next_command(ws)
            assert MAYBE_OLD in seen[0] and MAYBE_OLD not in seen[1]

    run(go())


def test_a_turn_with_several_frames_shows_one_display_only(monkeypatch):
    shown = []

    class Planner(FakeProvider):
        async def stream(self, messages, images=(), **kw):
            shown.append([(f.seq, f.meta["display"]) for f in images])
            yield 'done "ok"\n'

    monkeypatch.setattr("skydrift.server.session.get_provider", lambda *_: Planner())

    async def go():
        async with ws_client(Config(provider="fake", decider="fake", frames_per_turn=4), capabilities=["live"]) as (ws, s):
            for seq, display in enumerate((D1, D2, D1, D2), 1):
                await show(ws, s, seq, display, color="black" if seq == 2 else "white")
            await ws_send(ws, "input.text.append", text="look at my browser")
            await next_command(ws)
            assert shown == [[(2, D2), (4, D2)]]

    run(go())


def test_prompt_mentions_the_display_once():
    line = ("- After open_app the screenshot follows the app to its display. "
            "If feedback says it has no visible window, do not open it again.\n")
    assert SYSTEM_PROMPT.count(line) == 1


# ------------------------------------------------------- results of the client

@pytest.mark.parametrize("line", ['open_app "Dia"', "tile main"])
def test_a_command_that_moves_the_display_ends_on_its_frame(line):
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            job = asyncio.create_task(s._run_direct_commands([parse_line(line)], s.generation))
            await answer(ws, await next_command(ws), {"display": str(D2)})
            await asyncio.sleep(0.1)
            assert not job.done()
            await show(ws, s, 2, D2)
            assert await asyncio.wait_for(job, 0.5) == [f"{line} (ok)"]

    run(go())


@pytest.mark.parametrize("observed", [
    None, {}, {"display": str(D1)}, {"display": "x"}, {"display": ""}, {"display": None}, {"display": "-1"},
    {"display": "4294967296"}, {"display": [1]}, {"display": float("inf")}, "display", ["display"],
])
def test_same_missing_or_malformed_displays_cost_no_wait(observed):
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            job = asyncio.create_task(s._run_direct_commands([parse_line('open_app "Dia"')], s.generation))
            await answer(ws, await next_command(ws), observed)
            result, took = await timed(job)
            assert result == ['open_app "Dia" (ok)'] and took < 0.3 and s.want_display is None

    run(go())


def test_an_unplugged_display_delays_open_app_by_one_second_at_most():
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            job = asyncio.create_task(s._run_direct_commands([parse_line('open_app "Dia"')], s.generation))
            await answer(ws, await next_command(ws), {"display": str(D2)})
            result, took = await timed(job)
            assert result == ['open_app "Dia" (ok)'] and 0.9 <= took < 1.5

    run(go())


# ------------------------------------------------------------- AX elements

def snapshot(title="Reply", **kw):
    return dict(app="Mail", elements=[dict(BUTTON, title=title)], truncated=False, **kw)


@pytest.mark.parametrize("title, decider", [
    ("Reply", FakeDecider()),  # Tier 0: the exact name
    ("Answer", FakeDecider({"target": "1. Answer button"})),  # Tier 1: the decider's choice
])
@pytest.mark.parametrize("ax_display, arrives, clicks", [
    (D2, False, False), (D2, True, True), (D1, False, True), (None, False, True),
])
def test_ax_clicks_need_a_frame_of_their_display(monkeypatch, title, decider, ax_display, arrives, clicks):
    seen = planner(monkeypatch, 'done "ok"\n')
    monkeypatch.setattr("skydrift.server.session.get_decider", lambda *_: decider)

    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            extra = {} if ax_display is None else {"display": ax_display}
            await ws_send(ws, "input.text.final", text="click Reply",
                          ax_snapshot=snapshot(title, **extra), **extra)
            if arrives:
                await asyncio.sleep(0.1)
                await show(ws, s, 2, D2)
            cmd = await next_command(ws)
            if clicks:
                assert cmd["line"] == "click 40 20" and not seen
                assert cmd["target"]["display"] == (ax_display or D1)
                await answer(ws, cmd)
            else:  # the planner answers instead
                assert cmd["line"] == 'done "ok"' and len(seen) == 1

    run(go())


def test_an_ax_snapshot_without_an_utterance_display_still_never_clicks(monkeypatch):
    planner(monkeypatch, 'done "ok"\n')

    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.final", text="click Reply", ax_snapshot=snapshot(display=D2))
            assert (await next_command(ws))["line"] == 'done "ok"'

    run(go())


@pytest.mark.parametrize("ax_display, frame_display, label", [
    (D2, D1, ""), (D1, D2, ""), (D1, D1, "Delete"), (None, D1, "Delete"), (D1, None, "Delete"),
])
def test_labels_for_the_safety_gate_stay_on_their_display(ax_display, frame_display, label):
    async def go():
        s = session(D3)  # the newest frame does not matter: the command's own frame does
        frame = Frame(jpeg(), 128, 96, s.clock.now(), meta={} if frame_display is None else {"display": frame_display})
        s.last_ax_elements, s.last_ax_display = [dict(BUTTON, title="Delete")], ax_display
        cmd = parse_line("click 40 20")
        verdict = await WireGate(s, FakeDecider({"risk": 0})).assess(cmd, frame)
        assert cmd.target_label == label
        assert verdict.action == ("confirm" if label else "allow")

    run(go())


def test_the_display_of_a_snapshot_is_stored_and_replaced_with_it():
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D2)
            for display, stored in ((D2, D2), (None, None), ("2", None)):
                job = asyncio.create_task(s.ax_query())
                q = await ws_until(ws, "ax.query")
                extra = {} if display is None else {"display": display}
                await ws_send(ws, "ax.result", query_id=q["query_id"], **snapshot(**extra))
                assert len(await job) == 1 and s.last_ax_display == stored
            # The live resolver gets no points for a screen it does not see.
            job = asyncio.create_task(s.ax_query())
            q = await ws_until(ws, "ax.query")
            await ws_send(ws, "ax.result", query_id=q["query_id"], **snapshot(display=D1))
            assert await job == [] and s.last_ax_display == D1

    run(go())


# ------------------------------------------------------- stale and scrolling

@pytest.mark.parametrize("line", ["click 4 6", "double 4 6", "move 4 6", "drag 1 1 9 9", "scroll 4 6 0 100", "inspect 1 1 9 9"])
def test_a_point_on_another_display_is_stale_at_once(line):
    old = Frame(jpeg(), 128, 96, 1.0, seq=1, meta={"display": D1})
    new = Frame(jpeg(), 128, 96, 1.1, seq=2, meta={"display": D2})
    same = Frame(jpeg("red"), 128, 96, 1.1, seq=2, meta={"display": D1})
    cmd = parse_line(line)
    assert stale(cmd, old, new, 1.1)
    assert not stale(cmd, old, same, 1.1)  # same display: 1.5 s of grace as before
    assert not stale(cmd, old, old, 99)
    assert stale(cmd, old, same, 3.0) is (cmd.verb != "inspect")  # inspect only looks, so a changed picture is fine
    assert not stale(parse_line("press tab"), old, new, 1.1)


def test_only_spoken_scrolls_are_anchored():
    fp = FastPath()
    for text in ("scroll down", "a little more", "back up"):
        assert fp.match(text, center=(64, 48)).commands[0].anchor == "window", text
    assert fp.match("zoom in").commands[0].anchor == ""
    planned = parse_line("scroll 500 500 0 300")
    assert planned.anchor == "" and grid_to_frame(planned, 128, 96).anchor == ""


@pytest.mark.parametrize("anchored", [True, False])
def test_an_anchored_scroll_survives_a_slow_gate_and_a_moving_screen(monkeypatch, anchored):
    check = WireGate.check

    async def slow(self, cmd, frame=None, context=""):
        for i, color in enumerate(COLORS[1:]):  # a video plays for 2 s
            await asyncio.sleep(0.5)
            put(self.s, D1 if i < 2 else D2, color=color)
        return await check(self, cmd, frame, context)

    monkeypatch.setattr(WireGate, "check", slow)

    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            cmd = FastPath().match("scroll down", center=(64, 48)).commands[0] if anchored else parse_line("scroll 64 48 0 360")
            job = asyncio.create_task(s._run_direct_commands([cmd], s.generation))
            if anchored:
                sent = await next_command(ws)
                assert sent["anchor"] == "window" and sent["line"] == "scroll 64 48 0 360"
                await answer(ws, sent)
                assert await job == ["scroll 64 48 0 360 (ok)"]
            else:
                assert await job == ["scroll 64 48 0 360 (error: stale_target)"]

    run(go())


@pytest.mark.parametrize("text, extra", [
    ("scroll down", {}), ("copy that", {}), ("type see you at five", dict(focused_is_text=True, app_name="Notes")),
])
def test_scrolls_shortcuts_and_dictation_never_wait_for_a_display(monkeypatch, text, extra):
    async def never(self, *a, **kw):
        raise AssertionError("waited for a display")

    monkeypatch.setattr(Session, "on_display", never)

    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 1, D1)
            await ws_send(ws, "input.text.final", text=text, display=D2, **extra)
            kind, data = await next_event(ws, "computer.commands", "error")
            assert kind == "computer.commands", data
            await answer(ws, data["cmds"][0])
            assert s.job is None

    run(go())


# ---------------------------------------------------------------- overlays

def test_drawings_name_the_frame_they_belong_to():
    async def go():
        async with ws_client() as (ws, s):
            await show(ws, s, 41, D2)
            lines = ['box 10 20 30 40 "Here"', 'label 5 6 "Note"', "inspect 1 2 30 40"]
            job = asyncio.create_task(s._run_direct_commands([parse_line(x) for x in lines], s.generation))
            for _ in lines:
                assert (await ws_until(ws, "ink.draw"))["frame_seq"] == 41
            await answer(ws, await next_command(ws))
            assert await job == [f"{x} (ok)" for x in lines]

    run(go())


# -------------------------------------------------------------- old clients

def test_a_client_without_the_new_fields_behaves_as_before(monkeypatch):
    seen = planner(monkeypatch, 'open_app "Dia"\n', "click 40 20\n", 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await show(ws, s, 1)
            await ws_send(ws, "input.text.final", text="click Reply", ax_snapshot=snapshot())
            cmd = await next_command(ws)
            assert cmd["line"] == "click 40 20" and "anchor" not in cmd
            await answer(ws, cmd)

            await ws_until(ws, "computer.label.updated", label="Listening")
            t0 = time.monotonic()
            await ws_send(ws, "input.text.append", text="clean up my inbox")
            for title in ("Reply", "Delete"):
                q = await ws_until(ws, "ax.query")
                await ws_send(ws, "ax.result", query_id=q["query_id"], **snapshot(title))
                if title == "Reply":
                    await answer(ws, await next_command(ws))
            kind, data = await next_event(ws, "confirm.request", "computer.commands")
            assert kind == "confirm.request" and "[Delete]" in data["summary"]  # labels still reach the gate
            assert time.monotonic() - t0 < 0.9
            assert MAYBE_OLD not in "".join(seen) and s.want_display is None

    run(go())
