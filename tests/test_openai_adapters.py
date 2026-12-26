import json
from contextlib import contextmanager
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock, patch

import httpx

from skydrift.decide.base import Question
from skydrift.decide.openai_decisions import OpenAIDecisions
from skydrift.decide.structured import StructuredDecider
from skydrift.providers.base import Frame, Message, ToolSpec
from skydrift.providers.openai_realtime import OpenAIRealtime
from skydrift.providers.openai_responses import OpenAIResponses

FRAME = Frame(b"abc", 2, 1, 0)
QUESTIONS = [
    Question("done", "predicate", "Open?"),
    Question("target", "choice", "Which?", ["a", "b"]),
    Question("risk", "score", "Risk?", levels=3),
]


@contextmanager
def mock_http(handler):
    client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    # Every adapter uses the pooled client from providers._http.
    with patch("skydrift.decide.openai_decisions.client", return_value=client), patch(
        "skydrift.providers.openai_responses.client", return_value=client
    ):
        yield client


class AdapterTests(IsolatedAsyncioTestCase):
    async def test_decisions_batch(self):
        calls = []

        def handle(request):
            calls.append(request)
            return httpx.Response(
                200,
                json={
                    "answers": [
                        {"name": "risk", "type": "score", "score": 1.25},
                        {
                            "name": "target",
                            "type": "choice",
                            "choice": "a",
                            "probabilities": [
                                {"value": "a", "probability": 0.8},
                                {"value": "b", "probability": 0.2},
                            ],
                        },
                        {"name": "done", "type": "predicate", "probability": 0.3},
                    ]
                },
            )

        with mock_http(handle):
            result = await OpenAIDecisions(api_key="test").decide(
                QUESTIONS, text="test", state={"a": 1}, images=[FRAME]
            )
        (request,) = calls
        self.assertEqual(request.url.path, "/v1/decisions")
        body = json.loads(request.content)
        self.assertEqual(
            body["input"][0]["content"][1], {"type": "input_json", "data": {"a": 1}}
        )
        self.assertEqual(body["questions"][1]["choices"][0]["value"], "a")
        self.assertEqual(len(body["questions"][2]["levels"]), 3)
        self.assertEqual(result[0].probability, 0.3)
        self.assertEqual(result[1].probabilities, {"a": 0.8, "b": 0.2})
        self.assertEqual(result[2].score, 1.25)
        self.assertGreater(result[0].latency_ms, 0)

    async def test_invalid_and_empty(self):
        d = OpenAIDecisions()
        self.assertEqual(await d.decide([]), [])
        for qs in (QUESTIONS * 2, [Question("x", "score", "?", levels=11)]):
            with self.assertRaises(ValueError):
                await d.decide(qs)

    async def test_structured(self):
        class Fake:
            name = "local"

            async def stream(self, messages, *, images, max_tokens):
                self.images = images
                yield '```json\n{"answers":['
                yield '{"name":"done","type":"predicate","probability":0.2}]}\n```'

        fake = Fake()
        result = await StructuredDecider(fake).decide(QUESTIONS[:1], images=[FRAME])
        self.assertEqual(fake.images, [FRAME])
        self.assertEqual(result[0].probability, 0.2)

    async def test_refusal_and_malformed_answers(self):
        for row in (
            {"type": "refusal"},
            {"probability": 2},
            {"probability": False},
            {"name": "wrong"},
        ):
            with mock_http(
                lambda _: httpx.Response(
                    200, json={"answers": [{"name": "done", **row}]}
                )
            ):
                with self.assertRaises(ValueError):
                    await OpenAIDecisions(api_key="test").decide(
                        QUESTIONS[:1], text="test"
                    )

    async def test_responses_incremental(self):
        class Stream(httpx.AsyncByteStream):
            async def __aiter__(self):
                yield b'data: {"type":"response.output_text.delta","delta":"one"}\n\n'
                yield b'data: {"type":"response.failed"}\n\n'

        def handle(request):
            body = json.loads(request.content)
            self.assertEqual(body["input"][-1]["content"][-1]["type"], "input_image")
            self.assertEqual(body["tools"][0]["name"], "test")
            return httpx.Response(200, stream=Stream())

        with mock_http(handle):
            stream = OpenAIResponses(api_key="test").stream(
                [Message("user", "Hi")],
                images=[FRAME],
                tools=[ToolSpec("test", "Test")],
            )
            self.assertEqual(await anext(stream), "one")
            with self.assertRaises(RuntimeError):
                await anext(stream)

    async def test_responses_reuses_developer_prefix_and_reports_cache_usage(self):
        def handle(request):
            body = json.loads(request.content)
            self.assertEqual(body["input"][0], {"role": "developer", "content": "Stable planner rules"})
            self.assertFalse(body["store"])
            event = {
                "type": "response.completed",
                "response": {"usage": {"input_tokens": 2000, "input_tokens_details": {"cached_tokens": 1024}}},
            }
            return httpx.Response(200, text="data: " + json.dumps(event) + "\n\n")

        with mock_http(handle):
            provider = OpenAIResponses(api_key="test")
            messages = [Message("system", "Stable planner rules"), Message("user", "Fresh task")]
            self.assertEqual([part async for part in provider.stream(messages)], [])
            self.assertEqual(provider.timing.cached_input_tokens, 1024)

    async def test_realtime(self):
        async def audio():
            yield b"abcd"
            yield b"efgh"

        ws = AsyncMock()
        ws.recv.side_effect = [
            '{"type":"response.output_text.delta","delta":"OK"}',
            '{"type":"response.done","response":{"status":"completed"}}',
        ]
        with patch("skydrift.providers.openai_realtime.connect") as connect:
            connect.return_value.__aenter__.return_value = ws
            stream = OpenAIRealtime(api_key="test").stream(
                [], images=[FRAME], audio=audio()
            )
            self.assertEqual([x async for x in stream], ["OK"])
        events = [json.loads(call.args[0]) for call in ws.send.await_args_list]
        self.assertEqual(events[1]["item"]["content"][0]["type"], "input_image")
        self.assertEqual(
            [e["type"] for e in events[2:]],
            ["input_audio_buffer.append"] * 2
            + ["input_audio_buffer.commit", "response.create"],
        )
