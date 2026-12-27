"""Unit & regression tests for provider network/encoding performance fixes."""
from __future__ import annotations

import asyncio
import base64
import io
import json
import ssl
import time
from unittest.mock import AsyncMock, patch

import pytest
from PIL import Image
from websockets.exceptions import ConnectionClosedError
from websockets.frames import Close

from skydrift.providers import _http, codex_sub, gemini_live, openai_realtime
from skydrift.providers.base import Frame, Message, ProviderError
from skydrift.providers.gemini_live import GeminiLiveSession, LiveSessionConfig


def _make_jpeg_frame(width: int, height: int) -> Frame:
    img = Image.new("RGB", (width, height), color=(64, 128, 192))
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=80)
    return Frame(jpeg=buf.getvalue(), width=width, height=height, t=0.0)


@pytest.mark.filterwarnings("error::DeprecationWarning")
@pytest.mark.parametrize(("frame", "code"), [(Close(1011, "internal error"), 1011), (None, 1006)])
def test_gemini_live_dropped_connection_is_capped_with_exponential_backoff(frame, code):
    """Transient 1011 drop loop must cap at max_reconnects and back off exponentially."""
    attempts = 0
    sleep_delays: list[float] = []

    def fake_connect(*args, **kwargs):
        nonlocal attempts
        attempts += 1
        ws = AsyncMock()
        ws.recv.side_effect = [
            json.dumps({"setupComplete": {}}),
            ConnectionClosedError(frame, None),
        ]
        cm = AsyncMock()
        cm.__aenter__.return_value = ws
        return cm

    async def fake_sleep(delay: float) -> None:
        sleep_delays.append(delay)

    async def _run():
        cfg = LiveSessionConfig(
            max_reconnects=3,
            reconnect_base_delay_s=0.25,
            reconnect_max_delay_s=1.0,
        )
        sess = GeminiLiveSession(
            model="gemini-4-live",
            api_key="k",
            base_url="http://localhost",
            config=cfg,
        )
        sess.state.resumption_handle = "handle-1"
        sess.state.resumption_handle_at = time.monotonic()

        with (
            patch("skydrift.providers.gemini_live.connect", side_effect=fake_connect),
            patch("skydrift.providers.gemini_live.asyncio.sleep", side_effect=fake_sleep),
        ):
            await sess.connect()
            with pytest.raises(ProviderError, match=rf"closed \(code={code}\)"):
                await sess.recv_message()

    asyncio.run(_run())
    # 1 initial connect + 3 reconnect attempts = 4 total connects
    assert attempts == 4
    assert len(sleep_delays) == 3
    # Jitter factor is in [0.5, 1.0] of base * 2**k (0.25, 0.5, 1.0)
    assert 0.125 <= sleep_delays[0] <= 0.25
    assert 0.25 <= sleep_delays[1] <= 0.50
    assert 0.50 <= sleep_delays[2] <= 1.00


def test_gemini_live_consecutive_drops_reset_after_healthy_message_and_goaway_is_immediate():
    """Healthy messages reset the consecutive drop counter; proactive goAway does not sleep."""
    sleep_delays: list[float] = []

    def make_ws(messages):
        ws = AsyncMock()
        ws.recv.side_effect = list(messages)
        cm = AsyncMock()
        cm.__aenter__.return_value = ws
        return cm

    cms = [
        make_ws([
            json.dumps({"setupComplete": {}}),
            ConnectionClosedError(Close(1011, "drop-1"), None),
        ]),
        make_ws([
            json.dumps({"setupComplete": {}}),
            json.dumps({"goAway": {"timeLeft": "30s"}}),
        ]),
        make_ws([
            json.dumps({"setupComplete": {}}),
            json.dumps({"serverContent": {"outputTranscription": {"text": "ok"}}}),
        ]),
    ]

    async def fake_sleep(delay: float) -> None:
        sleep_delays.append(delay)

    async def _run():
        cfg = LiveSessionConfig(max_reconnects=1, reconnect_base_delay_s=0.25)
        sess = GeminiLiveSession(
            model="gemini-4-live",
            api_key="k",
            base_url="http://localhost",
            config=cfg,
        )
        sess.state.resumption_handle = "handle-1"
        sess.state.resumption_handle_at = time.monotonic()

        with (
            patch("skydrift.providers.gemini_live.connect", side_effect=cms),
            patch("skydrift.providers.gemini_live.asyncio.sleep", side_effect=fake_sleep),
        ):
            await sess.connect()
            msg1 = await sess.recv_message()
            assert "goAway" in msg1
            assert sess._consecutive_drops == 0
            # Next recv_message rotates proactively due to goAway without sleeping
            msg2 = await sess.recv_message()
            assert msg2["serverContent"]["outputTranscription"]["text"] == "ok"

    asyncio.run(_run())
    # Exactly one backoff sleep (from the 1011 drop), zero for proactive goAway
    assert len(sleep_delays) == 1


def test_gemini_live_send_json_wakes_immediately_after_rotation():
    """_send_json() waits on an Event instead of polling every 100 ms."""
    ws_new = AsyncMock()
    ws_new.recv.side_effect = [json.dumps({"setupComplete": {}})]

    def fake_connect(*args, **kwargs):
        cm = AsyncMock()

        async def enter():
            await asyncio.sleep(0.012)
            return ws_new

        cm.__aenter__.side_effect = enter
        return cm

    async def _run():
        sess = GeminiLiveSession(model="gemini-4-live", api_key="k", base_url="http://localhost")
        sess.state.resumption_handle = "handle-1"
        sess.state.resumption_handle_at = time.monotonic()

        with patch("skydrift.providers.gemini_live.connect", side_effect=fake_connect):
            rot_task = asyncio.create_task(sess._rotate())
            await asyncio.sleep(0.001)
            t0 = time.perf_counter()
            await sess._send_json({"realtimeInput": {"text": "ping"}})
            elapsed_ms = (time.perf_counter() - t0) * 1000
            await rot_task
        return elapsed_ms

    elapsed_ms = asyncio.run(_run())
    # Old 100 ms sleep poll took ~101 ms; Event wakeup should complete well under 60 ms.
    assert elapsed_ms < 60.0
    assert any("ping" in call.args[0] for call in ws_new.send.await_args_list)


def test_gemini_live_send_audio_waits_during_drop_backoff_instead_of_hitting_closed_socket():
    """During on_drop backoff, _ws must be cleared before sleeping so concurrent sends wait for reconnect."""
    ws_dead = AsyncMock()
    ws_dead.send.side_effect = ConnectionClosedError(Close(1011, "dead"), None)
    ws_new = AsyncMock()
    ws_new.recv.side_effect = [json.dumps({"setupComplete": {}})]

    cm_new = AsyncMock()
    cm_new.__aenter__.return_value = ws_new

    async def _run():
        cfg = LiveSessionConfig(max_reconnects=2, reconnect_base_delay_s=0.03)
        sess = GeminiLiveSession(model="gemini-4-live", api_key="k", base_url="http://localhost", config=cfg)
        sess.state.resumption_handle = "handle-1"
        sess.state.resumption_handle_at = time.monotonic()
        sess._ws = ws_dead
        sess._ready_event.set()

        with patch("skydrift.providers.gemini_live.connect", return_value=cm_new):
            rot_task = asyncio.create_task(sess._rotate(on_drop=True))
            await asyncio.sleep(0.002)  # inside backoff sleep
            # Must not touch ws_dead; must wait for ws_new and succeed.
            await sess.send_audio(b"\x01\x02")
            assert await rot_task is True

    asyncio.run(_run())
    ws_dead.send.assert_not_awaited()
    assert any("audio" in call.args[0] for call in ws_new.send.await_args_list)


def test_gemini_live_send_json_unblocks_on_close():
    async def _run():
        sess = GeminiLiveSession(model="gemini-4-live", api_key="k", base_url="http://localhost")
        sess._ready_event.clear()

        async def close_soon():
            await asyncio.sleep(0.01)
            await sess.close()

        closer = asyncio.create_task(close_soon())
        t0 = time.perf_counter()
        with pytest.raises(ProviderError, match="not connected"):
            await sess._send_json({"realtimeInput": {"text": "ping"}})
        elapsed_ms = (time.perf_counter() - t0) * 1000
        await closer
        return elapsed_ms

    assert asyncio.run(_run()) < 100.0


def test_ssl_context_is_cached_across_connects():
    """Both gemini_live and openai_realtime reuse a single module-level SSLContext."""
    seen_gemini_ssl: list[ssl.SSLContext | None] = []
    seen_oai_ssl: list[ssl.SSLContext | None] = []

    def fake_gemini_connect(*args, **kwargs):
        seen_gemini_ssl.append(kwargs.get("ssl"))
        ws = AsyncMock()
        ws.recv.side_effect = [json.dumps({"setupComplete": {}})]
        cm = AsyncMock()
        cm.__aenter__.return_value = ws
        return cm

    def fake_oai_connect(*args, **kwargs):
        seen_oai_ssl.append(kwargs.get("ssl"))
        ws = AsyncMock()
        ws.recv.side_effect = [json.dumps({"type": "response.done", "response": {"status": "completed"}})]
        cm = AsyncMock()
        cm.__aenter__.return_value = ws
        return cm

    async def _run():
        with patch("skydrift.providers.gemini_live.connect", side_effect=fake_gemini_connect):
            for _ in range(3):
                s = GeminiLiveSession(model="gemini-4-live", api_key="k")
                await s.connect()
                await s.close()

        with patch("skydrift.providers.openai_realtime.connect", side_effect=fake_oai_connect):
            for _ in range(3):
                p = openai_realtime.OpenAIRealtime(api_key="k")
                async for _ in p.stream([Message("user", "hi")]):
                    pass

    asyncio.run(_run())
    assert len(seen_gemini_ssl) == 3
    assert isinstance(seen_gemini_ssl[0], ssl.SSLContext)
    assert seen_gemini_ssl[0] is seen_gemini_ssl[1] is seen_gemini_ssl[2]

    assert len(seen_oai_ssl) == 3
    assert isinstance(seen_oai_ssl[0], ssl.SSLContext)
    assert seen_oai_ssl[0] is seen_oai_ssl[1] is seen_oai_ssl[2]


def test_receive_turn_concurrent_barge_in_cancel_and_timeout():
    """Calling session.cancel() while blocked in ws.recv() exits cleanly without leaking cancellation."""
    started_recv = asyncio.Event()
    never = asyncio.Event()

    async def blocking_recv():
        started_recv.set()
        await never.wait()
        return json.dumps({"serverContent": {"turnComplete": True}})

    async def _run_cancel():
        ws = AsyncMock()
        ws.recv.side_effect = blocking_recv
        sess = GeminiLiveSession(model="gemini-4-live", api_key="k")
        sess._ws = ws

        async def cancel_when_blocked():
            await started_recv.wait()
            await sess.cancel()

        canceller = asyncio.create_task(cancel_when_blocked())
        chunks = [c async for c in sess.receive_turn()]
        await canceller
        # Ensure current task cancellation count was cleanly restored.
        assert asyncio.current_task().cancelling() == 0
        return chunks

    assert asyncio.run(_run_cancel()) == []

    async def _run_timeout():
        ws = AsyncMock()

        async def slow_recv():
            await asyncio.sleep(5.0)
            return "{}"

        ws.recv.side_effect = slow_recv
        sess = GeminiLiveSession(
            model="gemini-4-live",
            api_key="k",
            config=LiveSessionConfig(recv_timeout_s=0.02),
        )
        sess._ws = ws
        with pytest.raises(ProviderError, match="timed out"):
            async for _ in sess.receive_turn():
                pass

    asyncio.run(_run_timeout())


def test_http_client_uses_extended_keepalive_expiry():
    async def _run():
        await _http.aclose_all()
        try:
            c = _http.client("https://api.example.com")
            assert _http.DEFAULT_LIMITS.keepalive_expiry == 120.0
            assert c._transport._pool._keepalive_expiry == 120.0
        finally:
            await _http.aclose_all()

    asyncio.run(_run())


def test_codex_encode_frame_early_exit_and_downscale():
    small_frame = _make_jpeg_frame(1024, 640)
    with patch.object(codex_sub.Image, "open", side_effect=AssertionError("should not decode <= 1024px frame")):
        assert codex_sub.encode_frame(small_frame) == small_frame.data_url()

    large_frame = _make_jpeg_frame(2560, 1600)
    data_url = codex_sub.encode_frame(large_frame)
    assert data_url.startswith("data:image/jpeg;base64,")
    raw = base64.b64decode(data_url.split(",", 1)[1])
    with Image.open(io.BytesIO(raw)) as out:
        assert out.size == (1024, 640)
        assert out.format == "JPEG"


def test_codex_stream_encodes_multiple_frames_in_order():
    frames = [_make_jpeg_frame(1024, 640), _make_jpeg_frame(1280, 800), _make_jpeg_frame(800, 600)]
    captured_input: list[dict] = []

    class FakeServer:
        async def require_usable(self):
            pass

        async def take_thread(self, model, instructions):
            return "t1"

        def subscribe(self, thread_id):
            q = asyncio.Queue()
            q.put_nowait(("turn/completed", {"turnId": "turn1", "turn": {"id": "turn1", "status": "completed"}}))
            return q

        def unsubscribe(self, thread_id, q):
            pass

        def warm_thread(self, model, instructions):
            pass

        def call(self, method, params):
            if method == "turn/start":
                captured_input.extend(params["input"])
            fut = asyncio.get_running_loop().create_future()
            fut.set_result({"turn": {"id": "turn1"}})
            return fut

        async def reply(self, fut, method):
            return await fut

    async def _run():
        with patch.object(codex_sub, "app_server", AsyncMock(return_value=FakeServer())):
            p = codex_sub.CodexProvider("gpt-5")
            async for _ in p.stream([Message("user", "look")], images=frames):
                pass

    asyncio.run(_run())
    image_items = [item for item in captured_input if item.get("type") == "image"]
    assert len(image_items) == 3
    assert image_items[0]["url"] == frames[0].data_url()
    assert image_items[2]["url"] == frames[2].data_url()
    # Second frame was 1280x800 and should have been resized to 1024x640
    raw1 = base64.b64decode(image_items[1]["url"].split(",", 1)[1])
    with Image.open(io.BytesIO(raw1)) as im1:
        assert im1.size == (1024, 640)
