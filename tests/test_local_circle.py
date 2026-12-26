import asyncio
import json
from io import BytesIO

import pytest
from PIL import Image

from skydrift.config import Config
from skydrift.decide.base import Answer
from skydrift.server.session import Session
from skydrift.types import Frame


def test_named_circle_uses_ax_without_requesting_a_planner(monkeypatch):
    async def run():
        s = Session(Config(decider="local"))
        s.ring.push(Frame(b"jpg", 640, 480, 0, meta={"display": 1}))
        ink = []

        async def emit(kind, /, **data):
            if kind == "ink.draw":
                ink.append(data)
            return True

        async def no_planner(*args, **kwargs):
            raise AssertionError("exact local circle called the planner")

        monkeypatch.setattr(s, "emit", emit)
        monkeypatch.setattr(s, "start", no_planner)
        try:
            s._prepare_speech({"text": "circle the Search button", "app_pid": 7})
            assert s._speech_plan is None
            await s._process_utterance({
                "text": "circle the Search button", "app_pid": 7, "display": 1,
                "ax_snapshot": {"display": 1, "frame": [640, 480], "elements": [
                    {"role": "AXButton", "title": "Search", "x": 10, "y": 20, "w": 80, "h": 30},
                ]},
            }, s.generation)
            assert [(event["shape"], event["rect"]) for event in ink] == [
                ("circleAnnotation", [10, 20, 80, 30]),
            ]
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("text", "shape"), [
    ("Draw a circle around Search", "circleAnnotation"),
    ("Draw a rectangle around Search", "rect"),
    ("Draw an ellipse around Search", "circleAnnotation"),
    ("Draw an oval around Search", "circleAnnotation"),
    ("Draw a square around Search", "square"),
    ("Draw a triangle around Search", "triangle"),
    ("Draw a diamond around Search", "diamond"),
])
@pytest.mark.parametrize("view_changed", [False, True])
def test_drawing_final_reuses_only_current_prepared_controls(monkeypatch, text, shape, view_changed):
    async def run():
        s = Session(Config(provider="none", decider="local"))
        s.state["frontmost_app"] = "Fixture"
        frame = s.ring.push(Frame(b"before", 640, 480, 0, meta={"display": 1}))
        queries = []
        done = asyncio.Event()
        drawn = []

        async def snapshot():
            x = 10 if not queries else 50
            queries.append(x)
            return {"display": 1, "frame": [640, 480], "elements": [
                {"role": "AXButton", "title": "Search", "x": x, "y": 20, "w": 80, "h": 30},
            ]}

        async def emit(kind, /, **data):
            if kind == "ink.draw":
                drawn.append((data["shape"], data["rect"]))
                done.set()
            return True

        monkeypatch.setattr(s, "_fetch_ax_snapshot", snapshot)
        monkeypatch.setattr(s, "emit", emit)
        try:
            s._prepare_command_context(frame)
            await s._command_context[3]
            if view_changed:
                s.ring.push(Frame(b"after", 640, 480, 1, meta={"display": 1}))
            await s.receive(json.dumps({"type": "input.text.final", "data": {
                "text": text, "deliberate": True, "app_name": "Fixture", "display": 1,
            }}))
            await asyncio.wait_for(done.wait(), timeout=1)
            assert queries == ([10, 50] if view_changed else [10])
            assert drawn == [(shape, [queries[-1], 20, 80, 30])]
        finally:
            await s.close()

    asyncio.run(run())


def test_uncertain_circle_uses_local_vision_and_drops_stale_result(monkeypatch):
    async def run():
        s = Session(Config(decider="local"))
        jpeg = BytesIO()
        Image.new("RGB", (640, 480), "white").save(jpeg, format="JPEG")
        f = s.ring.push(Frame(jpeg.getvalue(), 640, 480, 0, meta={"display": 1}))
        calls = []

        class Vision:
            async def decide(self, questions, *, text, images):
                assert images[0].seq == f.seq
                assert images[0].jpeg != f.jpeg
                option = questions[0].options[0]
                assert option == "marker 1"
                s.ring.push(Frame(b"changed", 640, 480, 1, meta={"display": 1}))
                return [Answer("target", "choice", choice=option, probabilities={option: 1})]

        async def record(*args, **kwargs):
            calls.append(args)

        monkeypatch.setattr(s, "vision_decider", Vision)
        monkeypatch.setattr(s, "_run_direct_commands", record)
        try:
            snapshot = {"display": 1, "elements": [
                {"role": "AXButton", "title": "Search", "x": 10, "y": 20, "w": 80, "h": 30},
            ]}
            assert not await s._circle_named_control("the blue button", snapshot, s.generation, "circle the blue button")
            assert calls == []
        finally:
            await s.close()

    asyncio.run(run())


def test_black_box_uses_native_controls_before_rectangle_detection(monkeypatch):
    async def run():
        s = Session(Config(provider="none", decider="local"))
        s.ring.push(Frame(b"jpg", 640, 480, 0, meta={"display": 1}))
        snapshot = {"display": 1, "frame": [640, 480], "elements": [
            {"role": "AXButton", "title": "Black box", "x": 10, "y": 20, "w": 80, "h": 30},
        ]}
        ink = []

        async def emit(kind, /, **data):
            if kind == "ink.draw":
                ink.append(data["rect"])
            return True

        detector_calls = []

        def detect(_):
            detector_calls.append(True)
            return [100, 200, 80, 30]

        monkeypatch.setattr("skydrift.server.session.dark_rectangle", detect)
        monkeypatch.setattr(s, "emit", emit)
        try:
            request = {"text": "circle the black box", "explicit": True, "ax_snapshot": snapshot}
            await s._process_utterance(request, s.generation)
            assert ink == [[10, 20, 80, 30]]
            assert not detector_calls
            request["ax_snapshot"] = {**snapshot, "elements": []}
            await s._process_utterance(request, s.generation)
            assert ink[-1] == [100, 200, 80, 30]
            assert len(detector_calls) == 1
        finally:
            await s.close()

    asyncio.run(run())


def test_plain_language_task_uses_the_same_local_circle(monkeypatch):
    async def run():
        s = Session(Config(decider="local"))
        s.ring.push(Frame(b"jpg", 640, 480, 0, meta={"display": 1}))
        ink = []

        async def snapshot():
            return {"display": 1, "elements": [
                {"role": "AXButton", "title": "Search", "x": 10, "y": 20, "w": 80, "h": 30},
            ]}

        async def emit(kind, /, **data):
            if kind == "ink.draw":
                ink.append(data["rect"])
            return True

        async def no_cloud(*args, **kwargs):
            raise AssertionError("local annotation went to the planner")

        monkeypatch.setattr(s, "_fetch_ax_snapshot", snapshot)
        monkeypatch.setattr(s, "emit", emit)
        monkeypatch.setattr("skydrift.server.dispatch.SessionBrain.run", no_cloud)
        try:
            await s.start("Circle the Search button")
            await s.job
            assert ink == [[10, 20, 80, 30]]
        finally:
            await s.close()

    asyncio.run(run())
