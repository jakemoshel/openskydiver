"""The desktop must see an answer or failure before returning to listening."""
import asyncio

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.server.planner_policy import PlannerPolicy
from skydrift.types import Frame


@pytest.mark.parametrize("scenario", ["answer", "said", "question", "empty", "timeout", "superseded"])
def test_desktop_response_is_visible_once(monkeypatch, scenario):
    async def run():
        spec = "codex:fixture"
        policy = PlannerPolicy(spec)
        policy.verified_spec = spec
        s = session.Session(Config(provider=spec, decider="local"), planner_policy=policy)
        events = []

        async def emit(kind, **data):
            events.append((kind, data))
            return True

        class Provider:
            name = spec
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                if scenario == "timeout":
                    await asyncio.Future()
                if scenario == "superseded":
                    s.generation += 1
                if scenario == "empty":
                    yield "  "
                elif scenario == "question":
                    yield 'say "Which message?"\n'
                else:
                    if scenario == "said":
                        yield 'say "The meeting is Friday."\n'
                    yield 'done "The meeting is Friday."\n'

        monkeypatch.setattr(session, "get_provider", lambda *_: Provider())
        monkeypatch.setattr(s, "emit", emit)
        s.ring.push(Frame(b"fixture", 80, 60, s.clock.now(), seq=1, meta={"display": 1}))
        if scenario == "timeout":
            s.cfg.max_seconds = .08
        try:
            await s.start("Summarize this email.", said=True)
            await asyncio.wait_for(s.job, timeout=3)
            replies = [data["text"] for kind, data in events if kind == "say"]
            errors = [data for kind, data in events if kind == "error"]
            assert s.status == "Listening"
            if scenario == "superseded":
                assert not errors and not replies
            elif scenario in ("timeout", "empty"):
                assert not replies and len(errors) == 1
                assert ("timed out" if scenario == "timeout" else "no usable") in errors[0]["message"]
                assert policy.verified_spec == spec
            else:
                assert not errors
                assert replies == ["Which message?" if scenario == "question" else "The meeting is Friday."]
                assert (s.asked_at is not None) == (scenario == "question")
                assert events.index(("say", {"text": replies[0]})) < events.index(
                    ("computer.label.updated", {"label": "Listening"}))
        finally:
            await s.close()

    asyncio.run(run())
