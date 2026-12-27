"""Desktop planner integration with synthetic screens and an offline provider."""
import asyncio

import pytest

from skydrift.config import Config
from skydrift.fastpath import FastPath
from skydrift.router import hands_free_request
from skydrift.server import session
from skydrift.server.planner_policy import PlannerPolicy
from skydrift.task_context import Exchange, TaskContext
from skydrift.types import Frame


@pytest.mark.parametrize("text", [
    "Make it shorter.", "And add a sentence about pricing.", "The second one.",
    "Now put that into a table.", "Can you do the same for the next one?",
    "And the third one too.", "What about the other one?", "Use the other one instead.",
    "Make that a little more formal.", "Actually, just the first two.", "Add that to the draft.",
])
def test_elliptical_speech_needs_recent_context(text):
    assert hands_free_request(text, FastPath()) is None
    assert hands_free_request(text, FastPath(), recent=True) == text


@pytest.mark.parametrize("text", [
    "Can you show me your screen?", "Can you read my messages when you get home?",
    "Scroll down is what I said to him.", "What was that notification on your phone?",
    "Morgan, can you open Notes?", "What's the website name?", "I need to get coffee.",
    "Can you close the window, it's cold.", "You should open a new tab.",
    "Try saying hey Open Sky Diver, open Gmail.", "Hey guys, can you click that?",
])
def test_background_conversation_never_becomes_an_answer(text):
    for answering in [True, False]:
        assert hands_free_request(text, FastPath(), recent=True, answering=answering) is None


def test_mixed_conversation_has_one_target():
    fp = FastPath()
    assert hands_free_request("What's the website? Go to example.com. Go to example.com. Yeah.", fp) == "Go to example.com."
    assert hands_free_request("Check my calendar. I'll see you later.", fp) == "Check my calendar."
    assert hands_free_request("We should leave. Hey OpenSkyDiver, open Notes.", fp) == "Hey OpenSkyDiver, open Notes."
    assert hands_free_request("I was talking. Open Gmail. Open Notes.", fp) is None
    assert hands_free_request("Do not do this. Open Notes.", fp) is None
    literal = "Type hello there. I need to get coffee."
    assert hands_free_request(literal, fp) == literal


def test_context_is_bounded_and_stays_with_one_goal_and_provider():
    ctx = TaskContext()
    assert not ctx.begin(Exchange(0, "Draft a reply", status="done"), "a")
    for i in range(1, 8):
        ctx.begin(Exchange(i, f"Make it shorter {i}", status="done"), "a")
    assert [x.t for x in ctx.turns] == [0, 6, 7]
    assert not ctx.begin(Exchange(8, "Check my calendar"), "a")
    assert not ctx.begin(Exchange(9, "Make it shorter"), "b")
    assert not ctx.begin(Exchange(101, "Make it shorter"), "b")
    ctx.clear()
    assert not ctx.recent(102, "b")


def test_interrupted_and_contradicted_results_are_not_facts():
    ctx = TaskContext()
    ctx.begin(Exchange(0, "Show my notifications"), "a")
    hint = ctx.begin(Exchange(1, "Read the first one", status="done", outcome="incorrect", review="contradicted"), "a")
    assert "interrupted" in hint
    hint = ctx.begin(Exchange(2, "Summarize it"), "a")
    assert "incorrect" not in hint and "contradicted" in hint


def test_desktop_followup_reaches_planner_with_related_context_only(monkeypatch):
    async def run():
        spec = "codex:fixture"
        policy = PlannerPolicy(spec)
        policy.verified_spec = spec
        s = session.Session(Config(provider=spec, decider="local"), planner_policy=policy)
        requests = []

        class Provider:
            name = spec
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                requests.append(messages[-1].content)
                yield 'done "Draft ready"\n'

        async def emit(kind, **data):
            assert kind != "error", data
            return True

        local = []

        async def direct(commands, generation, *, request, **kwargs):
            local.append(request)
            return []

        def chatter(text):
            before = s.generation
            s._hear({"text": text, "app_name": "Notes"})
            assert s.generation == before

        async def submit(text):
            s.ring.push(Frame(b"fixture", 80, 60, s.clock.now(), seq=len(requests)+1, meta={"display": 1}))
            before = len(requests)
            s._hear({"text": text, "app_name": "Notes"})
            async with asyncio.timeout(3):
                while len(requests) == before or s._task_running():
                    await asyncio.sleep(.01)
            assert len(requests) == before + 1

        monkeypatch.setattr(session, "get_provider", lambda *_: Provider())
        monkeypatch.setattr(s, "emit", emit)
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        try:
            # Final transcripts from a three-voice replay, including two
            # speakers merged into a single utterance at the end.
            chatter("Where are we going for dinner?")
            await submit("Draft a reply about the project deadline.")
            chatter("Did you see my email yesterday?")
            chatter("Can you show me your screen?")
            await submit("Make it shorter.")
            assert "project deadline" in requests[-1] and "Draft ready" in requests[-1]
            assert "your screen" not in requests[-1]
            assert requests[-1].startswith("Task: Make it shorter.")
            chatter("We should get some coffee.")
            await submit("And include the price too.")
            assert "project deadline" in requests[-1] and "Make it shorter" in requests[-1]
            assert len(requests) == 3
            for fragment in ("going for dinner", "see my email", "your screen", "get some coffee"):
                assert all(fragment not in prompt for prompt in requests)
            await submit("Check my calendar for tomorrow.")
            assert "project deadline" not in requests[-1]
            s._hear({"text": "What are you doing later? Can you open Gmail?", "app_name": "Notes"})
            async with asyncio.timeout(3):
                while not local:
                    await asyncio.sleep(.01)
            assert local == ["Can you open Gmail?"]
            assert len(requests) == 4
            await s.stop_spoken()
            assert not s.task_context.turns
        finally:
            await s.close()

    asyncio.run(run())


def test_navigation_changes_subject_without_sharing_the_local_target():
    ctx = TaskContext()
    ctx.begin(Exchange(1, "Draft a private note"), "a")
    ctx.navigated(2, "a")
    hint = ctx.begin(Exchange(3, "The second one."), "a")
    assert "current view" in hint and "private note" not in hint


def test_answer_includes_only_the_current_question_and_accepted_goal():
    ctx = TaskContext()
    ctx.begin(Exchange(1, "Find the file", status="asked", said="Which folder?"), "a")
    hint = ctx.begin(Exchange(2, "Downloads"), "a", answering=True)
    assert "Find the file" in hint and "Which folder?" in hint
    assert not ctx.begin(Exchange(3, "Check my email"), "a", answering=True)


@pytest.mark.parametrize("text", [
    "Add a line about the deadline.", "Translate it into Spanish.", "Translated into Spanish.",
    "Include another column.", "Tell them the new date.", "In bullet points.",
])
def test_followup_phrasings(text):
    assert hands_free_request(text, FastPath(), recent=True) == text
    ctx = TaskContext()
    ctx.begin(Exchange(1, "Draft the update"), "a")
    assert "Draft the update" in ctx.begin(Exchange(2, text), "a")


def test_mixed_replay_and_addressed_message():
    fp = FastPath()
    assert hands_free_request("What are you doing later? Can you open Gmail?", fp, recent=True) == "Can you open Gmail?"
    for tail in ("Hey Sam, can you help?", "Can you pick me up later?", "I love this app."):
        assert hands_free_request("Open Gmail. " + tail, fp) == "Open Gmail."
    assert hands_free_request("Hey man", fp, answering=True) is None
    literal = "Hey OpenSkyDiver, write a message. I need to leave soon."
    assert hands_free_request(literal, fp) == literal
