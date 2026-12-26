import asyncio
import json
from io import BytesIO

import pytest
from PIL import Image, ImageDraw

from skydrift.config import Config
from skydrift.live.dark_region import dark_rectangle
from skydrift.server import session
from skydrift.types import Frame


def dark_frame():
    image = Image.new("RGB", (640, 400), "white")
    ImageDraw.Draw(image).rectangle((120, 90, 420, 285), fill="black")
    out = BytesIO()
    image.save(out, format="JPEG")
    return Frame(out.getvalue(), 640, 400, 0)


def test_model_gates_drawing_before_final_and_final_does_not_repeat_it(monkeypatch):
    async def run():
        s = session.Session(Config(decider="local", timing_gate_url="http://127.0.0.1:8001"))
        s.ring.push(dark_frame())
        commands, finals, decisions = [], [], []
        ack = asyncio.Event()

        class Reply:
            def raise_for_status(self):
                pass

            def json(self):
                return {"ready": len(decisions) > 1}

        class Client:
            async def post(self, url, *, json, timeout):
                decisions.append((url, json))
                return Reply()

        async def direct(items, generation, *, request):
            commands.extend(c.verb for c in items)
            await ack.wait()
            return ["circle (ok)"]

        async def event(kind, **data):
            await s.receive(json.dumps({"type": kind, "data": data}))

        monkeypatch.setattr(session, "client", lambda url: Client())
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await event("input.barge_in", deliberate=True)
            for preview in ("open Notes", "scroll down"):
                await event("input.text.preview", text=preview, app_pid=7, gate_only=True, stable_prefix=preview)
            assert decisions == []
            text = "circle the black box"
            await event("input.text.preview", text=text, app_pid=7, gate_only=True, stable_prefix=text)
            await asyncio.wait_for(s._timing_probe, 2)
            assert commands == []
            await event("input.text.preview", text=text, app_pid=7, gate_only=True, stable_prefix=text)
            for _ in range(100):
                if commands:
                    break
                await asyncio.sleep(0.01)
            assert commands == ["circle"] and not finals
            assert decisions[-1][1]["candidates"] == ["Black rectangle"]
            await event("input.text.final", text=text, app_pid=7, deliberate=True)
            ack.set()
            await asyncio.gather(*s._judging)
            assert commands == ["circle"] and finals == []
        finally:
            await s.close()

    asyncio.run(run())


def test_dark_rectangle_has_bounded_coordinates():
    rect = dark_rectangle(dark_frame())
    assert rect is not None
    x, y, w, h = rect
    assert abs(x-120)<10 and abs(y-90)<10 and abs(w-300)<15 and abs(h-195)<15


def test_recent_views_keep_motion_without_duplicate_heartbeats():
    from skydrift.capture.ring import FrameRing

    ring = FrameRing()
    for jpeg, t, display in (
        (b"other display", 1.0, 2),
        (b"first", 1.2, 1), (b"first", 1.3, 1),
        (b"second", 1.4, 1), (b"third", 1.5, 1), (b"third", 1.6, 1),
    ):
        ring.push(Frame(jpeg, 640, 400, t, meta={"display": display}))
    assert [f.jpeg for f in ring.recent_views(3)] == [b"first", b"second", b"third"]
    assert ring.recent_views(3)[-1].t == 1.6
    assert [f.jpeg for f in ring.recent_views(3, max_age=0.25)] == [b"second", b"third"]


def test_cloud_backup_waits_for_final_and_keeps_screen_context(monkeypatch):
    async def run():
        cfg = Config(provider="vercel-ai-gateway:test", decider="local", timing_gate_url="http://127.0.0.1:8001")
        s = session.Session(cfg)
        previous = s.ring.push(Frame(b"older screen", 640, 400, 0))
        latest = s.ring.push(Frame(b"latest screen", 640, 400, 0.1))
        s.exchanges.append(session.Exchange(t=s.clock.now(), request="Review the notes", said="The notes are open."))
        started, release = asyncio.Event(), asyncio.Event()
        requests = []

        class Ready:
            def raise_for_status(self):
                pass

            def json(self):
                return {"ready": True}

        class Client:
            async def post(self, *args, **kwargs):
                return Ready()

        class Planner:
            name = "vercel-ai-gateway:test"
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                requests.append((messages[-1].content, images))
                started.set()
                await release.wait()
                yield 'done "Explained."\n'

        monkeypatch.setattr(session, "client", lambda url: Client())
        monkeypatch.setattr(session, "get_provider", lambda *args: Planner())

        async def event(kind, **data):
            await s.receive(json.dumps({"type": kind, "data": data}))

        try:
            await event("input.barge_in", deliberate=True)
            s.fresh_after = None
            text = "Explain the highlighted paragraph"
            await event("input.text.preview", text=text, stable_prefix=text, app_pid=8,
                        gate_only=True, selected_text="The quarterly benchmark")
            await asyncio.wait_for(s._timing_probe, 2)
            assert not started.is_set()
            await event("input.text.final", text=text + ".", app_pid=8, deliberate=True,
                        selected_text="The quarterly benchmark")
            await asyncio.wait_for(started.wait(), 2)
            context, images = requests[0]
            assert images == [latest] and previous not in images
            assert text in context and "The quarterly benchmark" in context and "Review the notes" in context
            job = s.job
            release.set()
            await asyncio.wait_for(job, 2)
            assert len(requests) == 1
        finally:
            await s.close()

    asyncio.run(run())


def test_model_call_records_only_metadata():
    from skydrift.providers.base import StreamTiming
    from skydrift.telemetry import model_call

    class Planner:
        name = "vercel-ai-gateway:kimi"
        base_url = "https://example.invalid"
        timing = StreamTiming(input_tokens=10, cached_input_tokens=4, output_tokens=2)

    events = []

    def log(kind, **data):
        events.append((kind, data))

    with model_call(log, Planner(), "plan", image_count=1):
        pass
    begin, end = events
    assert begin[0] == "model_call_started" and end[0] == "model_call"
    assert begin[1]["call_id"] == end[1]["call_id"]
    assert end[1]["location"] == "cloud" and end[1]["cached_input_tokens"] == 4
    assert end[1]["images"] == 1
    assert not {"text", "context", "screenshot", "headers", "key"} & end[1].keys()


@pytest.mark.parametrize(("provider", "cloud_first", "scroll_planned"), [
    ("vercel-ai-gateway:test", False, False),
    ("vercel-ai-gateway:test", True, True),
    ("none:", True, False),
])
def test_cloud_role_applies_only_to_submitted_requests(monkeypatch, provider, cloud_first, scroll_planned):
    async def run():
        s = session.Session(Config(provider=provider, decider="local", cloud_first=cloud_first))
        s.ring.push(dark_frame())
        handled = []
        fallback = []

        async def direct(commands, gen, **kwargs):
            handled.extend(command.verb for command in commands)
            return []

        async def start(text, **kwargs):
            fallback.append(text)

        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "start", start)
        try:
            text = "summarize the argument in this document"
            s._prepare_speech({"text": text, "app_pid": 7, "gate_only": True})
            assert s._speech_plan is None

            await s._process_utterance({"text": "scroll down", "explicit": True}, s.generation)
            assert handled == ([] if scroll_planned else ["scroll"])
            previous = ["scroll down"] if scroll_planned else []
            assert fallback == previous

            assert await s._process_utterance(
                {"text": text, "explicit": True}, s.generation, local_only=True
            ) is False
            assert fallback == previous

            await s._process_utterance({"text": text, "explicit": True}, s.generation)
            assert fallback == [*previous, text]
        finally:
            await s.close()

    asyncio.run(run())


def test_command_prefix_prepares_context_without_executing(monkeypatch):
    async def run():
        s = session.Session(Config(decider="local", timing_gate_url="http://127.0.0.1:8001"))
        frame = s.ring.push(dark_frame())
        reads = []

        async def snapshot():
            reads.append(True)
            return {"elements": [{"label": "Black rectangle"}]}

        monkeypatch.setattr(s, "_fetch_ax_snapshot", snapshot)
        try:
            prefixes = ("open", "go", "circle", "show", "close", "mark", "point", "where", "which",
                        "show me", "show me the Search button", "which button should I use?")
            for prefix in prefixes:
                s._deliberate_preview = True
                assert s._gate_speech({"stable_prefix": prefix}, prefix, 7, frame, None)
                assert s._timing_probe is None
                prepared = s._command_context[3]
                assert await s._command_snapshot() == {"elements": [{"label": "Black rectangle"}]}
                assert s._command_context[3] is prepared
                s._cancel_early_action()
                assert s._command_context is None
            assert len(reads) == len(prefixes)
        finally:
            await s.close()

    asyncio.run(run())


def test_navigation_only_prepares_on_an_incomplete_target(monkeypatch):
    async def run():
        s = session.Session(Config(decider="local", timing_gate_url="http://127.0.0.1:8001"))
        s.ring.push(dark_frame())
        calls = []

        async def ready(*args):
            calls.append(args)
            return True

        monkeypatch.setattr(s, "_timing_ready", ready)
        try:
            s._deliberate_preview = True
            for text in ("open", "open my", "go to", "go to the"):
                s._prepare_speech({"text": text, "stable_prefix": text, "app_pid": 7, "gate_only": True})
            assert s._command_context is not None
            assert s._timing_probe is None
            assert not calls
        finally:
            await s.close()

    asyncio.run(run())
