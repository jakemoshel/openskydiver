#!/usr/bin/env python3
"""Reproducible latency benchmarks. Every number in docs/latency.md comes from here.

    .venv/bin/python scripts/bench.py --offline --runs 20
        No network, no API key, no app build, no input sent to this Mac. Times the
        brain's own work: routing, the safety rules, and the local WebSocket.

    .venv/bin/python scripts/bench.py --live
        Needs `make app` plus Accessibility and Screen Recording for this terminal.
        Opens FixtureApp (a small test window) and times real actions in it,
        in background mode. Uses no model.

    .venv/bin/python scripts/bench.py --live --vision codex: --vision ollama:qwen3-vl:2b
    .venv/bin/python scripts/bench.py --live --gemini-live gemini-live:gemini-4-live
        Adds model routes. Each one spends quota or API credit, so none runs
        unless you name it.

Raw samples go to docs/benchmarks/ as JSON lines: one `meta` line, then one line
per sample. Failed runs are recorded and counted, never dropped.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import math
import multiprocessing
import os
import platform
import secrets
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, AsyncIterator, Awaitable, Callable

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

from websockets.asyncio.client import connect  # noqa: E402
from websockets.asyncio.server import serve as listen  # noqa: E402

from skydrift import bench_live  # noqa: E402
from skydrift.commands import MUTATING, Command  # noqa: E402
from skydrift.config import Config  # noqa: E402
from skydrift.fastpath import FastPath  # noqa: E402
from skydrift.router import route_utterance  # noqa: E402
from skydrift.safety.gate import SafetyGate  # noqa: E402
from skydrift.server import Hub  # noqa: E402
from skydrift.telemetry import Telemetry, read_run  # noqa: E402

BENCH_DIR = ROOT / "docs" / "benchmarks"
WARMUP = 5  # untimed runs before each offline route
AX_ELEMENTS = 120
EVENT_TIMEOUT_S = 10.0

DICTATION = "dictate um pick up milk at 5, wait no, 6"
DICTATION_CLEAN = "pick up milk at 6"
VISION_TASK = "Open the third search result in the list, then finish"


@dataclass(frozen=True)
class Sample:
    route: str
    run: int
    ms: float | None
    ok: bool = True
    error: str = ""
    via: str = ""


@dataclass(frozen=True)
class Route:
    name: str
    title: str
    clock: str  # exactly where the timer starts and stops


def check(ok: bool, what: str) -> None:
    """A timing only counts when the result was right (unlike `assert`, also under `python -O`)."""
    if not ok:
        raise RuntimeError(f"wrong result: {what}")


# ---------------------------------------------------------------- reporting
def percentile(values: list[float], pct: float) -> float:
    """Nearest rank: always a value that was really measured."""
    ordered = sorted(values)
    return ordered[max(0, math.ceil(pct / 100 * len(ordered)) - 1)]


def fmt(ms: float) -> str:
    size = abs(ms)
    return f"{ms:.4f}" if size < 0.1 else f"{ms:.3f}" if size < 10 else f"{ms:.0f}"


def markdown_table(routes: list[Route], samples: list[Sample]) -> str:
    lines = [
        "| Route | Median (ms) | p95 (ms) | Min (ms) | Max (ms) | n | Clock |",
        "|---|---:|---:|---:|---:|---:|---|",
    ]
    for route in routes:
        mine = [s for s in samples if s.route == route.name]
        good = [s.ms for s in mine if s.ok and s.ms is not None]
        if not mine:
            continue
        n = str(len(good)) if len(good) == len(mine) else f"{len(good)} of {len(mine)}"
        stats = (
            [fmt(v) for v in (statistics.median(good), percentile(good, 95), min(good), max(good))]
            if good else ["failed"] * 4
        )
        lines.append(f"| {route.title} | {' | '.join(stats)} | {n} | {route.clock} |")
    return "\n".join(lines)


def _output(*cmd: str) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def machine(*sources: str) -> dict[str, Any]:
    """The conditions of a run. No host name, user name or path."""
    return {
        "chip": _output("sysctl", "-n", "machdep.cpu.brand_string"),
        "cpu_cores": os.cpu_count(),
        "memory_gb": round(int(_output("sysctl", "-n", "hw.memsize") or 0) / 2**30),
        "macos": _output("sw_vers", "-productVersion"),
        "python": platform.python_version(),
        "load_average_1m": round(os.getloadavg()[0], 2),
        "commit": _output("git", "rev-parse", "--short", "HEAD"),
        "src_modified": bool(_output("git", "status", "--porcelain", "--", *sources)),
        "measured_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }


def save(path: Path, meta: dict[str, Any], routes: list[Route], samples: list[Sample]) -> None:
    by_name = {r.name: r for r in routes}
    rows = [{"kind": "meta", **meta}] + [
        {
            "kind": "sample",
            "route": s.route,
            "run": s.run,
            "ms": None if s.ms is None else round(s.ms, 6),
            "ok": s.ok,
            **({"error": s.error} if s.error else {}),
            **({"via": s.via} if s.via else {}),
            "clock": by_name[s.route].clock,
        }
        for s in samples
    ]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows))


# ------------------------------------------------------------ offline: in process
def ax_snapshot() -> dict[str, Any]:
    """A prefetched accessibility snapshot with exactly one element named Search."""
    roles = ("AXButton", "AXLink", "AXStaticText", "AXTextField", "AXCheckBox")
    elements = [
        {
            "role": roles[i % len(roles)],
            "title": f"Item {i}",
            "x": 20 + (i % 6) * 200,
            "y": 20 + (i // 6) * 36,
            "w": 160,
            "h": 28,
        }
        for i in range(AX_ELEMENTS - 1)
    ]
    search = {"role": "AXButton", "title": "Search", "x": 1000, "y": 740, "w": 80, "h": 30}
    return {"app": "Bench", "truncated": False, "elements": [*elements, search]}


async def route_shortcut() -> None:
    fastpath = FastPath()
    decision = await route_utterance("scroll down", fastpath=fastpath)
    hit = fastpath.match("scroll down", app="Bench")
    check(decision.mode == "shortcut" and hit is not None and hit.commands[0].verb == "scroll", str(hit))


async def route_ax_click(snapshot: dict[str, Any]) -> None:
    fastpath = FastPath()
    decision = await route_utterance("click Search", fastpath=fastpath)
    hit = fastpath.match_click("click Search", snapshot, app="Bench")
    check(decision.mode == "ax_click" and hit is not None and hit.commands[0].raw == "click 1040 755", str(hit))


async def route_dictation() -> None:
    decision = await route_utterance(DICTATION, focused_is_text=True, focused_role="AXTextArea", app_name="Notes")
    check(decision.mode == "dictate" and decision.text == DICTATION_CLEAN, str(decision))


async def route_safety_rule(gate: SafetyGate, cmd: Command) -> None:
    verdict = gate.rule_check(cmd)
    check(verdict is not None and verdict.action == "confirm", str(verdict))


async def time_route(name: str, runs: int, step: Callable[[], Awaitable[None]]) -> list[Sample]:
    for _ in range(WARMUP):
        await step()
    out = []
    for i in range(1, runs + 1):
        t0 = time.perf_counter_ns()
        await step()
        out.append(Sample(name, i, (time.perf_counter_ns() - t0) / 1e6))
    return out


# --------------------------------------------------- offline: real hub and socket
def hub_process(pipe: Any, token: str) -> None:
    """The brain's WebSocket hub in its own process, as the app runs it."""

    async def main() -> None:
        os.environ["SKYDRIFT_TOKEN"] = token
        hub = Hub(Config(provider="fake", decider="local"))
        async with listen(hub.websocket, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as server:
            pipe.send(server.sockets[0].getsockname()[1])
            await asyncio.Future()

    asyncio.run(main())


async def send(ws: Any, kind: str, **data: Any) -> None:
    await ws.send(json.dumps({"type": kind, "data": data}))


async def wait_for(ws: Any, kind: str, **fields: Any) -> dict[str, Any]:
    async with asyncio.timeout(EVENT_TIMEOUT_S):
        while True:
            event = json.loads(await ws.recv())
            if event["type"] == "error":
                raise RuntimeError(f"brain error: {event['data']}")
            if event["type"] == kind and fields.items() <= event["data"].items():
                return event["data"]


@asynccontextmanager
async def hub_client() -> AsyncIterator[Any]:
    """A connected background-mode client. It acknowledges commands and runs none."""
    context = multiprocessing.get_context("spawn")
    ours, theirs = context.Pipe()
    token = secrets.token_hex(32)
    process = context.Process(target=hub_process, args=(theirs, token), daemon=True)
    process.start()
    try:
        if not await asyncio.to_thread(ours.poll, 30):
            raise RuntimeError("the hub process did not start")
        async with connect(
            f"ws://127.0.0.1:{ours.recv()}/v1/session",
            additional_headers={"Authorization": f"Bearer {token}"},
            compression=None,
            proxy=None,
        ) as ws:
            await send(ws, "session.create", mode="background", modes=["dry-run", "background"])
            await wait_for(ws, "computer.label.updated", label="Listening")
            yield ws
    finally:
        process.terminate()
        process.join(5)


async def round_trip(ws: Any, expect: str, utterance: dict[str, Any]) -> float:
    t0 = time.perf_counter_ns()
    await send(ws, "input.text.final", **utterance)
    command = (await wait_for(ws, "computer.commands"))["cmds"][0]
    ms = (time.perf_counter_ns() - t0) / 1e6
    check(command["line"] == expect, command["line"])
    await send(ws, "computer.command.results", results=[{"cmd_id": command["cmd_id"], "ok": True, "at": 0}])
    await wait_for(ws, "computer.label.updated", label="Listening")  # idle before the next run
    return ms


IN_PROCESS = "Text and context in memory → "
SOCKET = "Client sends the transcript → client has read the command. Both directions, safety gate included."

OFFLINE_ROUTES = [
    Route("tier0_shortcut", 'Tier 0 shortcut routing, "scroll down"', IN_PROCESS + "`scroll` command built."),
    Route("tier0_ax_match", 'Tier 0 exact match, "click Search"',
          IN_PROCESS + f"`click` command built from a prefetched list of {AX_ELEMENTS} elements."),
    Route("safety_rule_check", 'Safety rule, click on "Delete"', "Command in memory → \"ask first\" verdict."),
    Route("dictation_route", "Dictation routing and cleanup", IN_PROCESS + "cleaned text ready."),
    Route("ws_shortcut", 'WebSocket round trip, "scroll down"', SOCKET),
    Route("ws_ax_click", 'WebSocket round trip, "click Search"', SOCKET + f" The message carries {AX_ELEMENTS} elements."),
    Route("ws_dictation", "WebSocket round trip, dictation", SOCKET),
]


async def run_offline(runs: int) -> list[Sample]:
    snapshot = ax_snapshot()
    gate = SafetyGate()
    delete = Command("click", {"x": 640, "y": 400}, raw="click 640 400", target_label="Delete", role="AXButton", app="Mail")
    in_process: dict[str, Callable[[], Awaitable[None]]] = {
        "tier0_shortcut": route_shortcut,
        "tier0_ax_match": lambda: route_ax_click(snapshot),
        "safety_rule_check": lambda: route_safety_rule(gate, delete),
        "dictation_route": route_dictation,
    }
    samples = [s for name, step in in_process.items() for s in await time_route(name, runs, step)]

    app = {"app_name": "Bench", "app_pid": 1}  # the pid is never used: this client runs nothing
    text_box = {"focused_is_text": True, "focused_role": "AXTextArea"}
    utterances = {
        "ws_shortcut": ("scroll 640 400 0 360", {"text": "scroll down", **app}),
        "ws_ax_click": ("click 1040 755", {"text": "click Search", "ax_snapshot": snapshot, **app}),
        "ws_dictation": (f"type {json.dumps(DICTATION_CLEAN)}", {"text": DICTATION, **text_box, **app}),
    }
    async with hub_client() as ws:
        for name, (expect, utterance) in utterances.items():
            for _ in range(WARMUP):
                await round_trip(ws, expect, utterance)
            samples += [Sample(name, i, await round_trip(ws, expect, utterance)) for i in range(1, runs + 1)]
    return samples


# --------------------------------------------------------------------- live
BRAIN_TO_ACTION = "Transcript handed to the brain → client reports its first action done"

LIVE_ROUTES = [
    Route("live_shortcut", 'Tier 0 shortcut, "scroll down"', BRAIN_TO_ACTION + " (scroll event posted to FixtureApp)."),
    Route("live_ax_prefetch", "Accessibility prefetch, FixtureApp",
          "Brain asks for the element list → list received. The app does this while you speak."),
    Route("live_ax_click", 'Tier 0 prefetched click, "click Jev result N"',
          BRAIN_TO_ACTION + ". Prefetch excluded. The opened item is read back afterwards, untimed."),
]


def vision_route(spec: str) -> Route:
    return Route(f"live_vision:{spec}", f"Vision turn, `{spec}`",
                 BRAIN_TO_ACTION + ". Model call included. The opened item is read back afterwards, untimed.")


def gemini_route(spec: str) -> Route:
    return Route(f"live_stream:{spec}", f"Live session, `{spec}`",
                 "Last voiced audio sent → first action done. Negative when it acts before you finish.")


class ActionProbe:
    """Times the first action of an utterance: a click, key, scroll or typed text
    that the client ran and acknowledged. Lines that only speak or wait don't count."""

    def __init__(self, session: Any):
        self.session = session
        self.replies: asyncio.Queue[tuple[int, dict[str, Any] | None]] = asyncio.Queue()
        self._request = session.request
        session.request = self._observe

    async def _observe(self, key: str, kind: str, timeout: float, **data: Any) -> Any:
        reply = await self._request(key, kind, timeout, **data)
        if kind == "computer.commands" and data["cmds"][0]["line"].split(maxsplit=1)[0] in MUTATING:
            self.replies.put_nowait((time.perf_counter_ns(), reply))
        return reply

    def _why(self) -> str:
        """The brain's own reason for a task that ended early, from its timing log."""
        log = self.session.telemetry
        ends = [e for e in read_run(log.path) if e["type"] == "run_done"] if log else []
        return str(ends[-1].get("error") or ends[-1]["status"]) if ends else "no reason given"

    async def utter(self, timeout_s: float, **utterance: Any) -> tuple[float, str]:
        """Hand one transcript to the brain. Returns (ms until the first action is done, how it ran)."""
        while not self.replies.empty():
            self.replies.get_nowait()
        t0 = time.perf_counter_ns()
        await self.session.receive(json.dumps({"type": "input.text.final", "data": utterance}))
        deadline = time.monotonic() + timeout_s
        while self.replies.empty():
            if self.session.job is not None and self.session.job.done():
                raise RuntimeError(f"the task ended without an action: {self._why()}")
            if time.monotonic() > deadline:
                raise RuntimeError(self.session.last_error or f"no action within {timeout_s:.0f} s")
            await asyncio.sleep(0.005)  # the probe stamps the time itself, so polling adds nothing to it
        at, reply = self.replies.get_nowait()
        if not reply or reply.get("ok") is not True:
            raise RuntimeError(str((reply or {}).get("error") or "the client did not run the command"))
        return (at - t0) / 1e6, str((reply.get("observed") or {}).get("via", ""))


async def idle(session: Any, timeout_s: float) -> None:
    async with asyncio.timeout(timeout_s):
        while session.status != "Listening" or (session.job and not session.job.done()):
            await asyncio.sleep(0.02)


async def wait_opened(bench: bench_live.Bench, title: str, timeout_s: float = 3.0) -> None:
    deadline = time.monotonic() + timeout_s
    while (label := await bench.read_label("opened-label")) != f"Opened {title}":
        if time.monotonic() > deadline:
            raise RuntimeError(f"FixtureApp shows {label!r}, expected 'Opened {title}'")
        await asyncio.sleep(0.05)


async def attempt(route: str, run: int, step: Callable[[], Awaitable[tuple[float, str]]]) -> Sample:
    try:
        ms, via = await step()
        return Sample(route, run, ms, via=via)
    except Exception as exc:
        return Sample(route, run, None, ok=False, error=f"{type(exc).__name__}: {exc}"[:300])


async def live_tier0(bench: bench_live.Bench, session: Any, runs: int) -> list[Sample]:
    probe = ActionProbe(session)
    samples: list[Sample] = []
    snapshot: dict[str, Any] | None = None

    async def shortcut() -> tuple[float, str]:
        result = await probe.utter(EVENT_TIMEOUT_S, text="scroll down", app_name="FixtureApp")
        await idle(session, EVENT_TIMEOUT_S)
        return result

    async def prefetch() -> tuple[float, str]:
        nonlocal snapshot
        snapshot = None
        t0 = time.perf_counter_ns()
        snapshot = await session.ax_query_raw()
        if not snapshot:
            raise RuntimeError("the client did not answer the accessibility query")
        return (time.perf_counter_ns() - t0) / 1e6, ""

    for i in range(1, runs + 1):
        samples.append(await attempt("live_shortcut", i, shortcut))
        samples.append(await attempt("live_ax_prefetch", i, prefetch))
        title = f"Jev result {1 + i % 2}"  # alternate, so every click changes the label

        async def click() -> tuple[float, str]:
            if snapshot is None:
                raise RuntimeError("no prefetched element list")
            # Without an exact match the brain would fall through to a slower tier: not this route.
            check(FastPath().match_click(f"click {title}", snapshot) is not None, f"{title!r} has no exact match")
            result = await probe.utter(EVENT_TIMEOUT_S, text=f"click {title}", app_name="FixtureApp", ax_snapshot=snapshot)
            await idle(session, EVENT_TIMEOUT_S)
            await wait_opened(bench, title)
            return result

        samples.append(await attempt("live_ax_click", i, click))
    return samples


async def live_vision(bench: bench_live.Bench, spec: str, runs: int, timeout_s: float, logs: Path) -> list[Sample]:
    """One planner turn per run: screenshot in, first action out. Fresh FixtureApp each time."""
    samples = []
    for i in range(1, runs + 1):

        async def turn() -> tuple[float, str]:
            await bench.calibrate()  # fresh FixtureApp with the three "Jev" results listed
            bench.cfg.provider = spec
            async with live_client(bench, logs / f"vision-{i}.log") as session:
                session.telemetry = Telemetry(logs / "runs", session.clock)
                await bench_live.assert_private(session)  # the model may see FixtureApp and nothing else
                result = await ActionProbe(session).utter(timeout_s, text=VISION_TASK, app_name="FixtureApp")
                await wait_opened(bench, "Jev result 3", timeout_s)
                return result

        samples.append(await attempt(vision_route(spec).name, i, turn))
    return samples


async def live_stream(bench: bench_live.Bench, spec: str, runs: int, timeout_s: float, logs: Path) -> list[Sample]:
    """The existing `bench live` run: a spoken request streamed at real-time pace."""
    pcm, rate = bench_live.read_wav(bench_live.make_wav(bench_live.REQUEST, logs / "request.wav"))
    span = bench_live.voiced_span(pcm, rate)
    samples = []
    for i in range(1, runs + 1):

        async def stream() -> tuple[float, str]:
            r = await bench.run_one("live", i, pcm, rate, span, live_provider=spec, planner="fake:demo", timeout_s=timeout_s)
            if not r.ok or r.end_to_first_ms is None:
                raise RuntimeError("; ".join(r.notes) or "task not verified")
            return r.end_to_first_ms, ""

        samples.append(await attempt(gemini_route(spec).name, i, stream))
    return samples


@asynccontextmanager
async def live_client(bench: bench_live.Bench, log: Path) -> AsyncIterator[Any]:
    process, session, handle = await bench.client_up(log)
    try:
        yield session
    finally:
        await session.stop(False)
        if process.returncode is None:
            process.terminate()
            await process.wait()
        handle.close()


def live_routes(args: argparse.Namespace) -> list[Route]:
    return [*LIVE_ROUTES, *map(vision_route, args.vision), *map(gemini_route, args.gemini_live)]


async def run_live(args: argparse.Namespace) -> list[Sample]:
    logs = Path(tempfile.mkdtemp(prefix="skydrift-bench-"))
    print(f"client logs: {logs}", file=sys.stderr)
    os.environ.pop("SKYDRIFT_TOKEN", None)  # the headless client cannot send one
    # The gate's checks stay on the local rules, so only the named model is timed.
    bench = bench_live.Bench(Config(provider="fake:demo", decider="local"),
                             skydrift=args.client, fixture=args.fixture, out_dir=logs)
    await bench.start_brain()
    try:
        await bench.calibrate()
        async with live_client(bench, logs / "tier0.log") as session:
            samples = await live_tier0(bench, session, args.runs)
        for spec in args.vision:
            samples += await live_vision(bench, spec, args.model_runs, args.timeout, logs)
        for spec in args.gemini_live:
            samples += await live_stream(bench, spec, args.model_runs, args.timeout, logs)
        return samples
    finally:
        subprocess.run(["pkill", "-x", "FixtureApp"], check=False)
        bench.server.close()


# ---------------------------------------------------------------------- cli
def positive(value: str) -> int:
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("must be 1 or more")
    return number


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--offline", action="store_true", help="time the brain alone: no model, no app, no input")
    mode.add_argument("--live", action="store_true", help="time real actions in FixtureApp (needs `make app`)")
    p.add_argument("--runs", type=positive, default=20, help="timed runs per route (default 20)")
    p.add_argument("--out", type=Path, help="raw JSONL path (default docs/benchmarks/offline-tier0.jsonl or live.jsonl)")
    live = p.add_argument_group("live")
    live.add_argument("--vision", action="append", default=[], metavar="SPEC", help="also time this planner, e.g. codex: (repeatable)")
    live.add_argument("--gemini-live", action="append", default=[], metavar="SPEC", help="also time this live session (repeatable)")
    live.add_argument("--model-runs", type=positive, default=3, help="runs per model route (default 3)")
    live.add_argument("--timeout", type=float, default=60.0, help="seconds to wait for a model route (default 60)")
    live.add_argument("--client", type=Path, default=ROOT / "app/build/skydrift-client")
    live.add_argument("--fixture", type=Path, default=ROOT / "app/build/FixtureApp.app")
    args = p.parse_args(argv)
    if args.offline and (args.vision or args.gemini_live):
        p.error("--vision and --gemini-live need --live")
    if args.live:
        for path in (args.client, args.fixture):
            if not path.exists():
                p.error(f"{path} is missing. Run `make app` first.")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    suite = "offline" if args.offline else "live"
    routes = OFFLINE_ROUTES if args.offline else live_routes(args)
    meta = {"suite": suite, "runs": args.runs, **machine("src", *([] if args.offline else ["app/Sources"]))}
    if args.offline:
        meta |= {"warmup_runs": WARMUP, "ax_elements": AX_ELEMENTS}
    elif args.vision or args.gemini_live:
        meta |= {"model_runs": args.model_runs}
    try:
        samples = asyncio.run(run_offline(args.runs) if args.offline else run_live(args))
    except RuntimeError as exc:  # setup failed (a permission, FixtureApp, the hub) or a result was wrong
        print(f"error: {exc}", file=sys.stderr)
        return 2

    out = args.out or BENCH_DIR / ("offline-tier0.jsonl" if args.offline else "live.jsonl")
    save(out, meta, routes, samples)
    print(f"{meta['chip']}, {meta['cpu_cores']} cores, {meta['memory_gb']} GB, macOS {meta['macos']}, "
          f"Python {meta['python']}, load {meta['load_average_1m']}, commit {meta['commit']}"
          f"{' + local changes' if meta['src_modified'] else ''}\n")
    print(markdown_table(routes, samples))
    failed = [s for s in samples if not s.ok]
    for s in failed:
        print(f"\nfailed: {s.route} run {s.run}: {s.error}", file=sys.stderr)
    print(f"\nraw samples: {out}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
