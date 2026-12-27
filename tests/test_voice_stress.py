"""Replay competing microphone events through the desktop session, fully offline."""
import asyncio
import json

import pytest

from skydrift.config import Config
from skydrift.server.planner_policy import PlannerPolicy
from skydrift.server.session import Session


async def send(s, kind, **data):
    await s.receive(json.dumps({"type": kind, "data": data}))


async def drain(s):
    async with asyncio.timeout(2):
        while s._queued_utterance is not None or s._active_utterance_step is not None:
            await asyncio.sleep(0)


@pytest.mark.parametrize("phase", ["queued", "claimed", "waiting_for_action"])
def test_background_speech_during_handoff_keeps_the_original_request(monkeypatch, phase):
    async def run():
        s = Session(Config(provider="codex:fixture", decider="local"), planner_policy=PlannerPolicy(""))
        entered, release = asyncio.Event(), asyncio.Event()
        calls, errors = [], []

        async def direct(commands, generation, **kwargs):
            entered.set()
            await release.wait()
            calls.extend(c.raw for c in commands)
            return []

        async def emit(kind, **kwargs):
            if kind == "error":
                errors.append(kwargs)
            return True

        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await send(s, "input.text.final", text="Open Chrome.")
            generation = s.generation
            if phase == "claimed":
                # The worker took the request, but routing has not run yet.
                await asyncio.sleep(0)
                assert s._active_utterance_step is not None and not entered.is_set()
            elif phase == "waiting_for_action":
                await asyncio.wait_for(entered.wait(), 2)
            for remark in ("We should get coffee.", "Are you coming to lunch?", "Can you show me your screen?"):
                await send(s, "input.barge_in", deliberate=False)
                await send(s, "input.text.final", text=remark)
            release.set()
            await drain(s)
            assert not errors
            assert calls == ['open_app "Google Chrome"']
            assert s.generation == generation
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("redirect", ["held", "addressed", "stop"])
def test_real_interrupt_still_wins_during_local_action(monkeypatch, redirect):
    async def run():
        s = Session(Config(provider="codex:fixture", decider="local"), planner_policy=PlannerPolicy(""))
        calls, errors = [], []

        async def direct(commands, generation, **kwargs):
            if commands[0].args["app"] == "Google Chrome":
                entered.set()
                await release.wait()
            calls.extend(c.raw for c in commands)
            return []

        async def emit(kind, **kwargs):
            if kind == "error":
                errors.append(kwargs)
            return True

        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "emit", emit)
        try:
            for i in range(40):
                entered, release = asyncio.Event(), asyncio.Event()
                await send(s, "input.text.final", text="Open Chrome.")
                await asyncio.wait_for(entered.wait(), 2)
                await send(s, "input.barge_in", deliberate=redirect == "held")
                if redirect == "stop":
                    await send(s, "computer.input.nack", scope="escape")
                else:
                    await send(s, "input.text.final", text="Open Notes.", deliberate=redirect == "held")
                release.set()
                await drain(s)
                assert not errors
                assert calls == ([] if redirect == "stop" else ['open_app "Notes"'] * (i + 1))
        finally:
            await s.close()

    asyncio.run(run())


def test_unacknowledged_held_shortcut_reports_uncertainty_without_replaying(monkeypatch):
    from skydrift.types import Frame

    async def run():
        s = Session(Config(provider="codex:fixture", decider="local"), planner_policy=PlannerPolicy(""))
        s.mode, s.modes, s.consent = "drive", {"dry-run", "drive"}, True
        s.state["frontmost_app"] = "Safari"
        actions, notices, fallbacks = [], [], []

        async def dispatch(commands, generation, **kwargs):
            actions.extend(c.raw for c in commands)
            raise TimeoutError("fixture lost acknowledgement")

        async def emit(kind, **kwargs):
            if kind in ("say", "error"):
                notices.append(kwargs.get("text") or kwargs.get("message"))
            return True

        monkeypatch.setattr(s, "_run_direct_commands", dispatch)
        monkeypatch.setattr(s, "_hear", fallbacks.append)
        monkeypatch.setattr(s, "emit", emit)
        try:
            ids = {"utterance_id": 1, "app_pid": 23}
            await send(s, "input.barge_in", deliberate=True, display=4, app_name="Safari", **ids)
            s.ring.push(Frame(b"fixture", 800, 600, s.clock.now(), meta={"display": 4}))
            await send(s, "input.text.preview", text="open Notes", stable_prefix="open Notes",
                       resolved_app="Notes", gate_only=True, shortcut_only=True, **ids)
            await asyncio.wait({s._shortcut_probe}, timeout=2)
            for _ in range(2):
                await send(s, "input.text.final", text="Open Notes.", deliberate=True, **ids)
                await asyncio.gather(*s._judging)
            assert actions == ['open_app "Notes"']
            assert not fallbacks
            assert len(notices) == 1 and notices[0] and "fixture" not in notices[0]
        finally:
            await s.close()

    asyncio.run(run())
