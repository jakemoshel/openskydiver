"""Hands-free app speech must be judged before changing the active generation."""
import asyncio

import pytest

from skydrift.config import Config
from skydrift.fastpath import FastPath
from skydrift.router import hands_free_request
from skydrift.server.planner_policy import PlannerPolicy
from skydrift.server.session import Session


@pytest.mark.parametrize("text", [
    "What did you think of that email?", "Morgan, can you text Casey?", "Can you pass me the salt?", "What are you doing tonight?",
    "Did you see that game?", "Can you open the door?", "Where did you get coffee?",
    "He said. Can you open Gmail?", "Don't do this. Can you open Gmail?",
])
def test_side_conversation_is_not_a_prompt(text):
    assert hands_free_request(text, FastPath(), app="Messages") is None


@pytest.mark.parametrize("text", [
    "Go to LinkedIn.", "Actually, go to LinkedIn.", "All right, go to iPhone mirroring.",
    "Show me the other one.", "Can you go to text messages?", "Can you summarize this email?",
    "Go to the text with Alex.", "Hey OpenSkyDiver, the second one.", "Minimize my messages.",
    "Open a new tab.", "What's on my screen?", "Read the selected text.",
    "Type hello. Are you coming to lunch?", "Open Chrome and then go to Gmail.",
])
def test_clear_requests_keep_their_content(text):
    assert hands_free_request(text, FastPath()) == text


def test_conversation_either_side_of_a_request():
    fp = FastPath()
    assert hands_free_request("We should make a new one. Can you go to text messages?", fp) == "Can you go to text messages?"
    assert hands_free_request("Can you open Gmail? Are you coming to lunch?", fp) == "Can you open Gmail?"


def test_ambient_speech_does_not_invalidate_work_and_followup_runs_once(monkeypatch):
    async def run():
        s = Session(Config(provider="codex:fixture", decider="local"), planner_policy=PlannerPolicy(""))
        old = s.job = asyncio.create_task(asyncio.Event().wait())
        original = s.generation
        requests, errors = [], []

        async def start(text, **kwargs):
            requests.append(text)

        async def emit(kind, **data):
            if kind == "error":
                errors.append(data)
            return True

        monkeypatch.setattr(s, "start", start)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await s._barge_in({"deliberate": False})
            s._hear({"text": "Can you pass me the salt?", "app_name": "Messages", "focused_is_text": True})
            await asyncio.sleep(0)
            assert not old.done() and s.generation == original and not requests
            s._hear({"text": "Go to LinkedIn."})
            s._hear({"text": "Morgan, can you text Casey?"})
            async with asyncio.timeout(2):
                while not requests:
                    await asyncio.sleep(0.01)
            assert old.cancelled()
            assert requests == ["Go to LinkedIn."] and not errors
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("replaced", [True, False])
def test_verification_errors_belong_only_to_current_request(monkeypatch, replaced):
    from types import SimpleNamespace

    async def run():
        s = Session(Config(provider="fake", decider="local"))
        task = s.tasks.add("Read this email", activate=True)
        s.current = task.id
        errors = []

        async def emit(kind, **data):
            if kind == "error":
                errors.append(data["code"])
            return True

        async def finish(text):
            if replaced:
                s.generation += 1
            return SimpleNamespace(status="unverified", error="", summary="unverified")

        monkeypatch.setattr(s, "emit", emit)
        try:
            await s.plan(SimpleNamespace(run=finish), task)
            assert errors == ([] if replaced else ["unverified"])
            assert task.id in s.stopped
        finally:
            await s.close()

    asyncio.run(run())


def test_deliberate_hold_bypasses_ambient_filter_and_replaces_running_work(monkeypatch):
    async def run():
        s = Session(Config(provider="codex:fixture", decider="local"), planner_policy=PlannerPolicy(""))
        old = s.job = asyncio.create_task(asyncio.Event().wait())
        requests = []

        async def start(text, **kwargs):
            requests.append(text)

        async def emit(*args, **kwargs):
            return True

        monkeypatch.setattr(s, "start", start)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await s._barge_in({"deliberate": True})
            assert old.cancelled()
            s._hear({"text": "The second one.", "deliberate": True})
            async with asyncio.timeout(2):
                while not requests:
                    await asyncio.sleep(0.01)
            assert requests == ["The second one."]
        finally:
            await s.close()

    asyncio.run(run())
