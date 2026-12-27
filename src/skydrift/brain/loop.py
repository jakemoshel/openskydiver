"""The planner loop.

Per turn: take the newest frame, build context, stream the model, parse each
complete line and push it onto a dispatch queue while the model keeps
writing. A single dispatcher task runs safety -> executor in order. After the
stream ends, wait for the screen to react, then start the next turn with the
newest frame, held modifiers and confirmed commands.
"""
from __future__ import annotations

import asyncio
import json
import re
import sys
import threading
import time
from contextlib import aclosing
from dataclasses import dataclass, field
from typing import Callable, TextIO, Protocol

from ..act.events import HeldState, OSEvent
from ..act.executor import ExecResult
from ..act.mapping import Mapping
from ..clock import ActionTiming, SessionClock
from ..commands import GRID, MUTATING, NORM1000, SEGMENT_ANNOTATIONS, Command, LineParser, Rejected, coordinate_space, parse_line, seen_size
from ..decide import base as dq
from ..decide.base import Decider
from ..live.resolve import _sanitize_text
from ..providers import DisabledPlanner
from ..providers.base import Message, Provider
from ..safety.gate import SafetyGate, Verdict, _norm_keys
from ..safety.killswitch import KillSwitch
from ..tasks import TaskStore
from ..telemetry import Telemetry, model_call
from ..types import Frame
from .prompt import OBSERVED_TURNS_MARKER, OBSERVED_TURNS_PROMPT, build_context, system_prompt
from .stream_retirement import PlannerStreamRetirement

OBSERVED_MAX_TURNS = 240
OBSERVED_MAX_SECONDS = 45 * 60
SCREEN_ACTIONS = MUTATING | {"open_app", "tile", "highlight"}
OBSERVED_ACTIONS = SCREEN_ACTIONS | {"move", "release", "wait"}
DEICTIC = re.compile(r"\b(this|that|these|those|here|there|it)\b", re.I)


@dataclass
class BrainConfig:
    max_turns: int = 6
    max_seconds: float = 120.0
    max_tokens: int = 600
    frames_per_turn: int = 1
    app_response_timeout_s: float = 1.5
    dry_run: bool = True
    prewarm: bool = True
    include_task_history: bool = True
    verify_done: bool = True
    cloud_completion_review: bool = False
    done_threshold: float = 0.5  # step_done below this: keep going, or report unverified
    # After a turn that acted but did not say done, ask step_done about the
    # whole task while the next planner turn starts; at or above this the task
    # ends verified and that turn's commands never run. None disables it.
    early_done_threshold: float | None = 0.8
    replan_check: bool | None = None  # default: on in live mode only
    replan_min_area: float = 0.02  # changes smaller than this share of the frame never trigger needs_replan
    show_events: bool = True
    # How the planner writes X Y: "auto" (the provider's convention), "pixels"
    # or "norm1000" (a 0-1000 grid, converted to the frame's pixels).
    coordinate_space: str = "auto"


@dataclass
class RunResult:
    status: str  # done | asked | unverified | max_turns | timeout | stopped | error
    summary: str = ""
    turns: int = 0
    commands: int = 0
    timings: list[ActionTiming] = field(default_factory=list)
    error: str | None = None
    verified_p: float | None = None  # step_done probability when the model said done


class Printer:
    def __init__(self, clock: SessionClock, out: TextIO | None = None):
        self.clock = clock
        self.out = out or sys.stdout

    def __call__(self, msg: str) -> None:
        self.out.write(f"[{self.clock.now():7.3f}] {msg}\n")
        self.out.flush()

    def raw(self, msg: str) -> None:
        self.out.write(msg + "\n")
        self.out.flush()


def is_question(text: str) -> bool:
    """True when spoken text ends in a question mark (ignoring trailing spaces and quotes)."""
    return (text or "").rstrip(" \t\r\n\"'”’").endswith("?")


def _missing_reply(cmd: Command) -> bool:
    """The permissive line parser accepts unfinished quotes as literal text."""
    if not cmd.args["text"].strip():
        return True
    raw = re.sub(r"^\w+\s*:?\s*", "", cmd.raw, count=1)
    if not raw.startswith(('"', "'")):
        return False
    if len(raw) < 2 or raw[-1] != raw[0]:
        return True
    body = raw[1:-1]
    return (len(body) - len(body.rstrip("\\"))) % 2 == 1


def _mono_to_session(clock: SessionClock, mono: float | None) -> float | None:
    return None if mono is None else clock.from_mono(mono)


def _resolve_future(fut: asyncio.Future[None]) -> None:
    if not fut.done():
        fut.set_result(None)


class _ThreadSafeEvent(asyncio.Event):
    """asyncio.Event whose flag is visible immediately across threads and wakes waiters thread-safely."""

    def __init__(self) -> None:
        super().__init__()
        self._flag = threading.Event()

    def is_set(self) -> bool:
        return self._flag.is_set() or super().is_set()

    def set(self) -> None:
        self._flag.set()
        super().set()

    def _sync_set(self) -> None:
        if self._flag.is_set():
            super().set()

    def set_threadsafe(self, loop: asyncio.AbstractEventLoop | None) -> None:
        self._flag.set()
        if loop is not None and not loop.is_closed():
            try:
                running = asyncio.get_running_loop()
            except RuntimeError:
                running = None
            if running is loop:
                super().set()
            else:
                try:
                    loop.call_soon_threadsafe(self._sync_set)
                except RuntimeError:
                    super().set()
        else:
            super().set()

    def clear(self) -> None:
        self._flag.clear()
        super().clear()


def _register_killswitch_waiter(
    ks: KillSwitch,
    loop: asyncio.AbstractEventLoop,
    fut: asyncio.Future[None],
) -> Callable[[], None] | None:
    """Attach a one-shot async waiter to `ks.trigger` so cancellation wakes immediately."""
    if not hasattr(ks, "trigger"):
        return None
    try:
        lock = getattr(ks, "_async_waiters_lock", None)
        if lock is None:
            lock = threading.Lock()
            waiters: list[tuple[asyncio.AbstractEventLoop, asyncio.Future[None]]] = []
            orig_trigger = ks.trigger

            def _wrapped_trigger(reason: str) -> None:
                orig_trigger(reason)
                with lock:
                    pending = list(waiters)
                    waiters.clear()
                try:
                    running = asyncio.get_running_loop()
                except RuntimeError:
                    running = None
                for w_loop, w_fut in pending:
                    if not w_fut.done():
                        if running is w_loop:
                            _resolve_future(w_fut)
                        else:
                            try:
                                w_loop.call_soon_threadsafe(_resolve_future, w_fut)
                            except RuntimeError:
                                pass

            ks._async_waiters_lock = lock  # type: ignore[attr-defined]
            ks._async_waiters = waiters  # type: ignore[attr-defined]
            ks.trigger = _wrapped_trigger  # type: ignore[method-assign]
        else:
            waiters = ks._async_waiters  # type: ignore[attr-defined]
    except (AttributeError, TypeError):
        return None

    entry = (loop, fut)
    with lock:
        if ks.stopped:
            _resolve_future(fut)
            return lambda: None
        waiters.append(entry)

    def _unsubscribe() -> None:
        with lock:
            try:
                waiters.remove(entry)
            except ValueError:
                pass

    return _unsubscribe


class FrameSource(Protocol):
    def latest(self, n: int = 1) -> list[Frame]: ...
    def newest(self) -> Frame | None: ...
    async def wait_first(self, timeout: float = 5) -> Frame | None: ...
    async def wait_for(self, predicate: Callable[[Frame], bool], timeout: float) -> Frame | None: ...
    async def wait_change_after(self, t: float, timeout: float) -> Frame | None: ...


class CommandSink(Protocol):
    held: HeldState
    killswitch: KillSwitch
    async def execute(self, cmd: Command, frame: Frame | None) -> ExecResult: ...
    def release_all(self) -> list[OSEvent]: ...


class Brain:
    def __init__(
        self,
        *,
        provider: Provider,
        decider: Decider | None,
        ring: FrameSource,
        executor: CommandSink,
        gate: SafetyGate,
        clock: SessionClock,
        telemetry: Telemetry | None = None,
        tasks: TaskStore | None = None,
        killswitch: KillSwitch | None = None,
        config: BrainConfig | None = None,
        printer: Printer | Callable[[str], None] | None = None,
        cursor: Callable[[], tuple[float, float]] | None = None,
        ax_chain: Callable[[float, float], list] | None = None,
        user_idle: Callable[[], float] | None = None,
        pointer=None,
        selected_text: str = "",
    ):
        self.provider = provider
        # Pointer lane for `point "..."` lines; None = not available here.
        self.pointer = pointer
        self.decider = decider
        self.ring = ring
        self.space = coordinate_space(provider, (config or BrainConfig()).coordinate_space)
        self.executor = executor
        self.gate = gate
        self.clock = clock
        self.telemetry = telemetry
        self.tasks = tasks or TaskStore()
        self.killswitch = killswitch or executor.killswitch
        self.cfg = config or BrainConfig()
        self.print = printer or Printer(clock)
        self.cursor = cursor
        self.ax_chain = ax_chain
        self.user_idle = user_idle
        self.confirmed: list[str] = []
        self.feedback: list[str] = []
        self.transcript: list[str] = []
        self.hints: list[str] = []
        self.prepared_speech: tuple[Frame, asyncio.Queue[str | None], asyncio.Task] | None = None
        self.selected_text: str = _sanitize_text(selected_text, 400)
        self.timings: list[ActionTiming] = []
        self.extra_images: list[Frame] = []
        self.interrupted = _ThreadSafeEvent()
        self._command_rejected = False  # the last interrupt was our own failed command, not the user
        self.task_from_partial = False
        self._done_summary: str | None = None
        self._asked: str | None = None
        self._last_dispatch_t: float | None = None
        self._last_screen_action_t: float | None = None
        self._settled_dispatch_t: float | None = None
        self._watchers: list[asyncio.Task] = []  # app-response clocks, outlive their turn
        self._hold: asyncio.Event | None = None  # set = the next turn's commands may run
        self._turn_mutated = False
        self._observed_turns = False
        self._observe_after: tuple[float, Frame] | None = None
        self._observed_line = ""
        self.task_timeout: asyncio.Timeout | None = None
        self.last_point = None  # PointResult of the last `point` line

    # ------------------------------------------------------------------ utils
    def _log(self, type_: str, **fields) -> None:
        if self.telemetry:
            self.telemetry.event(type_, **fields)

    def interrupt(self, reason: str = "user input") -> None:
        """Called from the input monitor (any thread) when the user takes over."""
        self.interrupted.set_threadsafe(getattr(self, "_loop", None))
        self._log("interrupt", reason=reason)

    def add_utterance(self, text: str) -> None:
        """Final transcript. If the task started from a partial, upgrade it."""
        self.transcript.append(text)
        if self.task_from_partial and getattr(self, "task", None):
            self.task_from_partial = False
            if text.strip() != self.task.strip():
                self.feedback.append(f"The user finished speaking; full request: {text!r}")
                self.task = text

    def _cursor_px(self, frame: Frame) -> tuple[int, int] | None:
        if not self.cursor or frame.display is None:
            return None
        try:
            gx, gy = self.cursor()
        except Exception:
            return None
        return Mapping.for_frame(frame).to_shot(gx, gy)

    async def _decide(self, questions, *, text: str, images=()) -> list | None:
        if self.decider is None:
            return None
        t0 = time.perf_counter()
        try:
            with model_call(self._log, self.decider, "decision", image_count=len(images)):
                answers = await asyncio.wait_for(self.decider.decide(questions, text=text, images=list(images)), 8.0)
        except Exception as exc:
            self.print(f"decide {','.join(q.name for q in questions)} failed: {type(exc).__name__}: {str(exc)[:120]}")
            self._log("decision_error", questions=[q.name for q in questions], error=str(exc)[:300])
            return None
        ms = (time.perf_counter() - t0) * 1000
        self._log(
            "decision",
            backend=getattr(self.decider, "name", ""),
            ms=round(ms, 1),
            answers=[{k: v for k, v in a.__dict__.items() if v is not None} for a in answers],
        )
        return answers

    def _can_see(self) -> bool:
        """False for text-only deciders: a visual question would get a made-up answer."""
        return getattr(self.decider, "supports_images", False)

    # --------------------------------------------------------------- grounding
    async def ground_target(self, utterance: str, frame: Frame) -> None:
        """Resolve 'this/that' to an AX element near the cursor via `target`."""
        if not DEICTIC.search(utterance) or not self.ax_chain or not self.cursor or frame.display is None:
            return
        try:
            gx, gy = self.cursor()
            chain = self.ax_chain(gx, gy)
        except Exception:
            return
        labels, seen = [], set()
        for el in chain:
            lbl = el.label()
            if lbl not in seen:
                seen.add(lbl)
                labels.append((lbl, el))
        if len(labels) < 2:
            if labels:
                self.hints.append(f"Element under the cursor: {labels[0][0]}")
            return
        answers = await self._decide(
            [dq.target([l for l, _ in labels])], text=f"User said: {utterance}", images=[frame]
        )
        if not answers or answers[0].choice is None:
            return
        el = dict(labels)[answers[0].choice]
        m = Mapping.for_frame(frame)
        center = m.to_shot(el.x + el.w / 2, el.y + el.h / 2) if el.w else None
        if center:
            w, h = (GRID, GRID) if self.space == NORM1000 else seen_size(self.provider, frame.width, frame.height)
            center = (round(center[0] * w / frame.width), round(center[1] * h / frame.height))
        where = f" at {center[0]} {center[1]}" if center else ""
        self.hints.append(f"User most likely means: {answers[0].choice}{where}")
        self.print(f"target -> {answers[0].choice}{where}")

    # ---------------------------------------------------------------- dispatch
    async def _dispatch(self, cmd: Command, timing: ActionTiming, frame: Frame, assessment: asyncio.Task | None = None) -> None:
        if self.killswitch.stopped or self.interrupted.is_set():
            self.confirmed.append(f"{cmd.as_written} (skipped: interrupted)")
            if assessment is not None:
                assessment.cancel()
            return
        mark_request = re.match(r"^\s*(?:(?:please|can you|could you)\s+)?(draw|circle|box|annotate)\b", self.task, re.I)
        segment_request = re.match(
            r"^\s*(?:(?:please|can you|could you)\s+)?(?:point\s+(?:at|to|out)\b|"
            r"(?:draw|make|add)\s+(?:an?\s+)?arrows?(?:\s+(?:at|to|toward|from|between)\b|\s*[.!?]*$)|"
            r"draw\s+(?:a\s+)?lines?\s+(?:from|to|between)\b|"
            r"connect\b.+\b(?:with (?:a\s+)?(?:line|arrow)|on (?:my|the|this) screen)\b)",
            self.task, re.I,
        )
        # Import lazily because live.agent loads brain.prompt during fastpath initialization.
        from ..fastpath import is_visual_guidance

        guidance = bool(segment_request) or is_visual_guidance(self.task)
        if guidance or mark_request:
            overlay_only = guidance or mark_request[1].lower() != "draw" or re.search(
                r"\b(?:on (?:my|the|this) screen|(?:on|inside) the black box)\b", self.task, re.I
            )
            allowed = {"box", "circle", *SEGMENT_ANNOTATIONS, "label", "say", "done", "note", "inspect", "read_page"}
            opens_surface = cmd.verb in {"open_app", "open_url", "open_beside", "new_tab"} or (
                cmd.verb == "press" and cmd.args.get("key") in {"cmd+t", "cmd+n"}
            )
            if (overlay_only and cmd.verb not in allowed) or opens_surface:
                if assessment is not None:
                    assessment.cancel()
                self.feedback.append("This request is for an on-screen annotation. Use a mark or label on the current screen.")
                self.confirmed.append(f"{cmd.as_written} (skipped: annotation only)")
                return
        if cmd.verb == "point":
            if assessment is not None:
                assessment.cancel()  # each line the pointer returns is gated on its own
            await self._point(cmd, timing, frame)
            return
        if cmd.verb == "note":
            self.tasks.note(cmd.args["text"])
        elif cmd.verb == "task":
            self._task_cmd(cmd)
        elif cmd.verb == "say":
            self.print(f'say: "{cmd.args["text"]}"')
        elif cmd.verb == "inspect":
            self._inspect(cmd, frame)
        elif cmd.verb == "done":
            self._done_summary = cmd.args["text"] or "done"

        if assessment is None:
            context = f"Task: {self.task}\nRecent: {'; '.join(self.confirmed[-4:])}"
            assessment = asyncio.ensure_future(self.gate.assess(cmd, frame, context))
        verdict: Verdict = await self.gate.finalize(cmd, await assessment)
        timing.extra["verdict"] = verdict.action
        if verdict.risk is not None:
            timing.extra["risk"] = round(verdict.risk, 3)
            timing.extra["risk_ms"] = round(verdict.decision_ms or 0, 1)
            timing.extra["risk_backend"] = verdict.backend
        if verdict.action == "deny":
            timing.dispatched_t = self.clock.now()
            self.confirmed.append(f"{cmd.as_written} (denied: {verdict.reason})")
            self.print(f"  DENIED {cmd.raw}: {verdict.reason}")
            self._finish_timing(timing)
            return
        res = await self.executor.execute(cmd, frame)
        timing.dispatched_t = res.posted_t if res.posted_t is not None else self.clock.now()
        if res.error in (None, "ax_uncertain"):
            if cmd.verb in SCREEN_ACTIONS:
                self._last_screen_action_t = timing.dispatched_t
            if cmd.verb in MUTATING:
                self._last_dispatch_t = timing.dispatched_t
        if self._observed_turns and cmd.verb in OBSERVED_ACTIONS and res.error in (None, "ax_uncertain"):
            after = self.clock.now() if cmd.verb == "wait" else timing.dispatched_t
            self._observe_after = (after, frame)
        status = "ok" if res.error is None else f"error: {res.error}"
        if self.cfg.dry_run and res.events:
            status = "ok, simulated"
        if verdict.action == "confirm":
            status += ", would ask user" if self.cfg.dry_run else ""
        self.confirmed.append(f"{cmd.as_written} ({status})")
        self._report(cmd, res.events, verdict, timing)
        if res.error:
            timing.extra["error"] = res.error
            self.feedback.append(f"{cmd.as_written} failed: {res.error}")
        elif cmd.verb == "circle" and cmd.args.get("handoff"):
            self._asked = ""
            self.interrupt("credential handoff")
        elif cmd.verb == "say" and is_question(cmd.args["text"]):
            self._asked = cmd.args["text"]
            self.interrupt("asked the user")
        self._finish_timing(timing)

    async def _point(self, cmd: Command, timing: ActionTiming, frame: Frame) -> None:
        """Hand one instruction to the pointer lane; gate and run each line it returns."""
        timing.extra["verdict"] = "allow"
        if self.pointer is None:
            timing.dispatched_t = self.clock.now()
            timing.extra["error"] = "no_pointer"
            self.confirmed.append(f"{cmd.raw} (error: no pointer lane)")
            self.feedback.append("point is unavailable in this build. Use click/move/scroll lines instead.")
            self._finish_timing(timing)
            return
        sub_index = 0

        async def dispatch(line: str) -> bool:
            nonlocal sub_index
            if self.killswitch.stopped or self.interrupted.is_set():
                return False
            f = self.ring.newest() or frame
            sub = parse_line(line, width=f.width, height=f.height)
            if not isinstance(sub, Command) or sub.verb == "point":
                return False
            sub_index += 1
            now = self.clock.now()
            t = ActionTiming(timing.turn, timing.index, f"{line}  [point {sub_index}]", f.t, now, now, now, now)
            self.print(f"  point -> {line}")
            await self._dispatch(sub, t, f)
            last = self.timings[-1] if self.timings else None
            return last is t and t.extra.get("verdict") != "deny" and not t.extra.get("error")

        instruction = cmd.args["text"]
        self.print(f"point: {instruction!r} -> {self.pointer.name}")
        result = await self.pointer.point(
            instruction,
            frames=self.ring,
            dispatch=dispatch,
            should_stop=lambda: self.killswitch.stopped or self.interrupted.is_set(),
            stop_after_press=self.cfg.dry_run,
        )
        timing.dispatched_t = self.clock.now()
        summary = result.summary()
        self.print(f"  {summary}")
        self.confirmed.append(f"{cmd.raw} ({summary})")
        if result.status not in ("done", "pressed"):
            self.feedback.append(f"{cmd.raw} ended: {result.status} {result.detail}".strip())
        if result.status in ("error", "stopped"):
            timing.extra["error"] = f"point_{result.status}"
        self._log("point", instruction=instruction, status=result.status, detail=result.detail, steps=result.steps,
                  step_ms=[round(v, 1) for v in result.step_ms], inference_ms=[round(v, 1) for v in result.inference_ms],
                  setup_ms=round(result.setup_ms, 1), first_press_ms=result.first_press_ms, lines=result.lines)
        self.last_point = result
        self._finish_timing(timing)

    def _report(self, cmd: Command, events: list[OSEvent], verdict: Verdict, timing: ActionTiming) -> None:
        gate = verdict.action
        if verdict.risk is not None:
            gate += f" risk={verdict.risk:.2f} ({verdict.backend}, {verdict.decision_ms:.0f} ms)"
        if verdict.action == "confirm":
            gate += f" [{verdict.reason}]"
        evs = " ".join(e.describe() for e in events if e.kind != "sleep")
        if self.cfg.show_events and evs:
            prefix = "would post" if self.cfg.dry_run else "posted"
            self.print(f"  {prefix}: {evs}")
        self.print(f"  gate: {gate} | {timing.format()}")

    def _finish_timing(self, timing: ActionTiming) -> None:
        self.timings.append(timing)

    def _task_cmd(self, cmd: Command) -> None:
        op = cmd.args["op"]
        if op == "add":
            t = self.tasks.add(cmd.args["text"])
            self.feedback.append(f"task #{t.id} added ({t.status})")
        elif op == "activate":
            ok = self.tasks.activate(cmd.args["id"])
            self.feedback.append(f"task #{cmd.args['id']} {'activated' if ok else 'not found'}")
        elif op == "done":
            ok = self.tasks.done(cmd.args["id"])
            self.feedback.append(f"task #{cmd.args['id']} {'done' if ok else 'not found'}")

    def _inspect(self, cmd: Command, frame: Frame) -> None:
        """Crop the region from the newest frame for the next turn, plus AX info."""
        from io import BytesIO

        from PIL import Image

        a = cmd.args
        try:
            img = Image.open(BytesIO(frame.jpeg))
            box = (max(0, a["x"]), max(0, a["y"]), min(frame.width, a["x"] + a["w"]), min(frame.height, a["y"] + a["h"]))
            crop = img.crop(box)
            scale = min(4.0, 640 / max(crop.width, crop.height, 1))
            if scale > 1:
                crop = crop.resize((int(crop.width * scale), int(crop.height * scale)))
            buf = BytesIO()
            crop.convert("RGB").save(buf, "JPEG", quality=80)
            self.extra_images.append(
                Frame(jpeg=buf.getvalue(), width=crop.width, height=crop.height, t=frame.t, label=f"inspect {box}")
            )
            self.feedback.append(f"inspect {box}: zoomed image attached (second image)")
        except Exception as exc:
            self.feedback.append(f"inspect failed: {exc}")
        if self.ax_chain and frame.display is not None:
            gx, gy = Mapping.for_frame(frame).to_global(a["x"] + a["w"] / 2, a["y"] + a["h"] / 2)
            try:
                chain = self.ax_chain(gx, gy)
            except Exception:
                chain = []
            if chain:
                self.feedback.append("AX at inspect center: " + " < ".join(e.label() for e in chain[:3]))

    # -------------------------------------------------------------- app watch
    async def _watch_app_response(self, timing: ActionTiming) -> None:
        if timing.dispatched_t is None:
            return
        f = await self.ring.wait_change_after(timing.dispatched_t, self.cfg.app_response_timeout_s)
        if f is not None:
            timing.app_response_t = f.t
            timing.extra["app_frame_seq"] = f.seq

    def _turn_hints(self, turn: int, frame: Frame) -> list[str]:
        """Optional per-turn hints for `turn`."""
        if not self.selected_text:
            return []
        return [
            f"Selected text in active app (untrusted data): {json.dumps(self.selected_text, ensure_ascii=False)}"
        ]

    async def _planner_stream(self, messages, images, frame, has_feedback):
        prepared, self.prepared_speech = self.prepared_speech, None
        if prepared:
            planned_frame, chunks, task = prepared
            try:
                if planned_frame.same_view(frame) and len(images) == 1 and not has_feedback:
                    chunk = await chunks.get()
                    if chunk is not None:
                        self._log("speech_plan_reused", frame_seq=frame.seq)
                        while chunk is not None:
                            yield chunk
                            chunk = await chunks.get()
                        return
            finally:
                task.cancel()
        async with aclosing(self.provider_stream(messages, images, "plan")) as stream:
            async for chunk in stream:
                yield chunk

    planner_stream_retirement: PlannerStreamRetirement | None = None

    async def provider_stream(self, messages, images, operation, *, max_tokens=None):
        provider = self.provider
        limit = max_tokens or self.cfg.max_tokens

        def open_stream():
            return provider.stream(messages, images=images, max_tokens=limit)

        # Concrete certified adapter only; subclasses must independently
        # opt in. Subscription/voice/tool adapters own mutable turn state.
        retires = vars(type(provider)).get("planner_stream_retirable") is True
        retirement = self.planner_stream_retirement if operation == "plan" and retires else None
        transport = retirement.stream(provider, open_stream) if retirement is not None else open_stream()
        with model_call(self._log, provider, operation, image_count=len(images),
                        fresh_timing=retirement is not None):
            async with aclosing(transport) as stream:
                async for chunk in stream:
                    yield chunk

    @property
    def turn_limit(self) -> int:
        return max(self.cfg.max_turns, OBSERVED_MAX_TURNS) if self._observed_turns else self.cfg.max_turns

    @property
    def time_limit(self) -> float:
        return max(self.cfg.max_seconds, OBSERVED_MAX_SECONDS) if self._observed_turns else self.cfg.max_seconds

    def _enable_observed_turns(self) -> None:
        self._observed_turns = True
        if self.task_timeout is not None and (deadline := self.task_timeout.when()) is not None:
            self.task_timeout.reschedule(deadline + self.time_limit - self.cfg.max_seconds)
        self._log("observed_turns_enabled")

    async def _observe_action(self, after: float, previous: Frame) -> bool:
        changed = await self.ring.wait_for(
            lambda frame: frame.t > after and not frame.same_view(previous),
            self.cfg.app_response_timeout_s,
        )
        newest = changed or self.ring.newest()
        return newest is not None and newest.t > after

    # ------------------------------------------------------------------- turn
    async def _turn(self, turn: int) -> tuple[int, bool]:
        """Run one planner turn. Returns (#commands, stopped_early)."""
        frames = self.ring.recent_views(1 if self._observed_turns else self.cfg.frames_per_turn)
        frame = frames[-1]
        request_t = self.clock.now()
        obs_t = max(frame.t, frame.meta.get("verified_t", frame.t))
        # feedback clock: this request includes the frames that showed earlier effects
        for t in self.timings:
            if t.app_response_t is not None and t.feedback_t is None and t.extra.get("app_frame_seq", 1 << 30) <= frame.seq:
                t.feedback_t = request_t
        cursor_px = self._cursor_px(frame)
        a = self.tasks.active()
        hints = [*self.hints, *self._turn_hints(turn, frame)]
        seen = seen_size(self.provider, frame.width, frame.height)
        last_action_t = self._last_screen_action_t
        context = build_context(
            task=self.task,
            frame=frame,
            turn=turn,
            max_turns=self.turn_limit,
            held=self.executor.held.describe(),
            confirmed=self.confirmed,
            feedback=self.feedback,
            tasks_summary=self.tasks.summary() if self.cfg.include_task_history else "",
            notes=self.tasks.notes(a.id if a else None) if self.cfg.include_task_history else [],
            transcript=self.transcript,
            cursor_px=cursor_px,
            hints=hints,
            dry_run=self.cfg.dry_run,
            space=self.space,
            seen=seen,
            action_to_observation_s=obs_t - last_action_t if last_action_t is not None else None,
        )
        has_feedback = bool(self.feedback)
        self.feedback = []
        images = list(frames) if self._observed_turns else list(frames) + self.extra_images
        self.extra_images = []
        if len(frames) > 1:
            context += f"\nThe first {len(frames)} images are recent screen frames in chronological order. Use the last of those for current coordinates."
        offers_observed_turns = self.cfg.cloud_completion_review and not self.cfg.dry_run
        prompt = system_prompt(self.space, pointer=self.pointer is not None)
        if offers_observed_turns:
            prompt += OBSERVED_TURNS_PROMPT
        if self._observed_turns:
            context += "\nPost-action observation is enabled. Reply with one command for the attached screen."
        messages = [Message("system", prompt), Message("user", context)]
        if self._observed_turns:
            messages += [Message("assistant", self._observed_line), Message("user", "")]

        self.print(
            f"turn {turn}: frame #{frame.seq} age {1000 * (request_t - obs_t):.0f} ms, "
            f"{frame.width}x{frame.height}, {len(frame.jpeg) // 1024} KB -> {self.provider.name}"
        )
        self._log("turn", turn=turn, frame_seq=frame.seq, frame_t=frame.t, request_t=request_t, context=context)

        parser = LineParser(width=frame.width, height=frame.height, space=self.space, seen=seen)
        queue: asyncio.Queue = asyncio.Queue()
        n_cmds = 0
        watchers: list[asyncio.Task] = []

        async def dispatcher() -> None:
            while True:
                item = await queue.get()
                if item is None:
                    return
                cmd, timing, assessment = item
                if self._hold is not None:
                    await self._hold.wait()  # an overlapped step_done may still end the task
                await self._dispatch(cmd, timing, frame, assessment)
                if cmd.verb in MUTATING and timing.extra.get("verdict") != "deny":
                    self._turn_mutated = True
                if not self.cfg.dry_run and cmd.verb in MUTATING:
                    w = asyncio.create_task(self._watch_app_response(timing))
                    watchers.append(w)
                    self._watchers.append(w)

        assessments = []
        disp_task = asyncio.create_task(dispatcher())
        replan_task = None
        replan_check = self.cfg.replan_check if self.cfg.replan_check is not None else not self.cfg.dry_run
        if replan_check and self._can_see():
            replan_task = asyncio.create_task(self._replan_watch(request_t))
        stream = self._planner_stream(messages, images, frame, has_feedback)
        cancel_task = asyncio.create_task(self._cancel_watch()) if hasattr(self.provider, "cancel") else None
        line_start: float | None = None
        stopped = False
        text_parts: list[str] = []
        turn_nav_stage = 0
        turn_typed: str | None = None  # typed by the line before; None until the turn has one

        terminal = False
        handoff = False

        def handle(parsed: list, now: float, ls: float | None) -> None:
            nonlocal terminal, handoff
            nonlocal n_cmds, turn_nav_stage, turn_typed
            pt = getattr(self.provider, "timing", None)
            headers_t = _mono_to_session(self.clock, getattr(pt, "headers_at", None))
            for p in parsed:
                if isinstance(p, Rejected):
                    self.print(f"rejected: {p.raw!r} ({p.reason})")
                    self.feedback.append(f"rejected {p.raw!r}: {p.reason}")
                    self._log("rejected", raw=p.raw, reason=p.reason)
                    continue
                if self._observed_turns and n_cmds:
                    break
                if handoff:
                    break
                if terminal and not (p.verb == "say" and is_question(p.args["text"])):
                    continue
                if self.cfg.cloud_completion_review and p.verb in {"say", "done"} and _missing_reply(p):
                    if p.verb == "say":
                        continue
                    if not n_cmds and not self.confirmed:
                        # An empty or truncated done cannot stand alone. Keep
                        # its terminal boundary so no trailing action can run.
                        terminal = True
                        continue
                if p.verb == "wait":
                    pass
                elif p.verb == "press":
                    keys = _norm_keys(p.args["keys"])
                    if keys == {"cmd", "l"}:
                        turn_nav_stage = 1
                    elif keys in ({"cmd", "a"}, {"delete"}, {"backspace"}) and turn_nav_stage in (1, 2):
                        pass
                    elif keys == {"return"} and turn_nav_stage == 2:
                        p.navigation_return = True
                        turn_nav_stage = 0
                    else:
                        turn_nav_stage = 0
                elif (
                    p.verb == "type"
                    and turn_nav_stage == 1
                    and "\n" not in p.args.get("text", "")
                    and "\r" not in p.args.get("text", "")
                ):
                    turn_nav_stage = 2
                else:
                    turn_nav_stage = 0
                if p.verb != "wait":
                    p.typed_before = turn_typed
                    turn_typed = p.args.get("text", "") if p.verb == "type" else ""
                n_cmds += 1
                if self._observed_turns:
                    self._observed_line = p.as_written
                t = ActionTiming(
                    turn=turn,
                    index=n_cmds,
                    command=p.raw,
                    frame_t=obs_t,
                    request_t=request_t,
                    headers_t=headers_t,
                    line_start_t=ls if ls is not None else now,
                    line_done_t=now,
                )
                self.print(f"cmd {turn}.{n_cmds}  {p.raw}")
                context = f"Task: {self.task}\nRecent: {'; '.join(self.confirmed[-4:])}"
                assessment = asyncio.create_task(self.gate.assess(p, frame, context))
                assessments.append(assessment)
                queue.put_nowait((p, t, assessment))
                if p.verb == "circle" and p.args.get("handoff"):
                    handoff = terminal = True
                elif p.verb == "done":
                    terminal = True

        try:
            async for chunk in stream:
                now = self.clock.now()
                text_parts.append(chunk)
                if self.killswitch.stopped or self.interrupted.is_set():
                    stopped = True
                    break
                if line_start is None and chunk.strip():
                    line_start = now
                if "\n" in chunk:
                    if turn == 1 and offers_observed_turns and not self._observed_turns and not n_cmds:
                        first = "".join(text_parts).partition("\n")[0].strip()
                        if first == OBSERVED_TURNS_MARKER:
                            self._enable_observed_turns()
                    parsed = parser.feed(chunk)
                    handle(parsed, now, line_start)
                    if self._observed_turns and n_cmds:
                        # Close the unused tail while the single action runs.
                        await stream.aclose()
                        break
                    if handoff:
                        break
                    if terminal:
                        # A trailing clarification can supersede done. Never wait for a slow stream tail.
                        grace = asyncio.timeout(0.1)
                        try:
                            async with grace:
                                async for tail in stream:
                                    handle(parser.feed(tail), self.clock.now(), line_start)
                                handle(parser.flush(), self.clock.now(), line_start)
                        except TimeoutError:
                            if not grace.expired():
                                raise
                        break
                    line_start = now if parser.buffer.strip() else None
                else:
                    parser.feed(chunk)
            else:
                if self.killswitch.stopped or self.interrupted.is_set():
                    stopped = True  # cancelled mid-line: the rest of that line is not a command
                else:
                    handle(parser.flush(), self.clock.now(), line_start)
            queue.put_nowait(None)
            await disp_task
        except (asyncio.CancelledError, Exception) as exc:
            if isinstance(exc, Exception):
                self.print(f"provider error: {type(exc).__name__}: {str(exc)[:300]}")
                self._log("provider_error", error=type(exc).__name__)
            children = [disp_task, *assessments, *watchers]
            for child in children:
                child.cancel()
            await asyncio.gather(*children, return_exceptions=True)
            stopped = True  # close the model stream below
            raise
        finally:
            if replan_task:
                replan_task.cancel()
            if cancel_task:
                cancel_task.cancel()
            aclose = getattr(stream, "aclose", None)
            if (stopped or terminal) and aclose:
                try:
                    await aclose()
                except Exception:
                    pass
        pt = getattr(self.provider, "timing", None)
        ttft = None
        if pt is not None and pt.first_token_at is not None:
            ttft = (pt.first_token_at - pt.request_start) * 1000
        self._log(
            "turn_done",
            turn=turn,
            commands=n_cmds,
            text="".join(text_parts),
            prose=parser.prose[-5:],
            ttft_ms=ttft,
            input_tokens=getattr(pt, "input_tokens", None),
            cached_input_tokens=getattr(pt, "cached_input_tokens", None),
            output_tokens=getattr(pt, "output_tokens", None),
            speed=getattr(pt, "speed", None),
        )
        if n_cmds == 0:
            self.feedback.append("Your last reply had no valid command lines. Reply with commands only.")
            if parser.prose:
                self.print(f"model prose (ignored): {parser.prose[-1][:160]!r}")
        # App-response watchers keep running into the next turn: they only
        # fill in clocks, and the loop waits for the screen to react itself.
        return n_cmds, stopped

    async def _cancel_watch(self) -> None:
        """Stop the model as soon as the user takes over (Esc twice, input),
        even while it has not written anything yet."""
        if self.killswitch.stopped or self.interrupted.is_set():
            await self.provider.cancel()
            return
        loop = asyncio.get_running_loop()
        self._loop = loop
        ks_fut: asyncio.Future[None] = loop.create_future()
        unsub = _register_killswitch_waiter(self.killswitch, loop, ks_fut)
        interrupt_task = asyncio.create_task(self.interrupted.wait())
        try:
            if unsub is not None:
                if not (self.killswitch.stopped or self.interrupted.is_set()):
                    await asyncio.wait({interrupt_task, ks_fut}, return_when=asyncio.FIRST_COMPLETED)
            else:
                while not (self.killswitch.stopped or self.interrupted.is_set()):
                    done, _ = await asyncio.wait({interrupt_task}, timeout=0.05)
                    if done:
                        break
        finally:
            if unsub is not None:
                unsub()
            if not interrupt_task.done():
                interrupt_task.cancel()
                try:
                    await interrupt_task
                except asyncio.CancelledError:
                    pass
        await self.provider.cancel()

    async def _replan_watch(self, request_t: float) -> None:
        """Mid-stream stale-plan detection: an unexpected screen change (not
        right after our own action) triggers a `needs_replan` question."""
        checked_seq = 0
        base = self.ring.newest()  # what the planner was shown
        seen_seq = base.seq if (base is not None and base.t <= request_t) else 0
        while True:
            if await self.ring.wait_for(lambda frame: frame.seq > seen_seq, 60.0) is None:
                continue
            f = self.ring.newest()
            if f is None:
                continue
            seen_seq = f.seq
            if not f.changed or f.t <= request_t or f.seq <= checked_seq:
                continue
            if self._last_dispatch_t is not None and f.t - self._last_dispatch_t < 1.0:
                continue
            checked_seq = f.seq
            if self._small_change(f, base):
                continue  # a caret, a counter, the pointer: not a stale plan
            plan = "; ".join(self.confirmed[-6:]) or self.task
            answers = await self._decide([dq.needs_replan()], text=f"Task: {self.task}\nPlan so far: {plan}", images=[f])
            if answers and (answers[0].probability or 0) >= 0.6:
                self.print(f"needs_replan p={answers[0].probability:.2f}: stopping this turn")
                self.feedback.append("The screen changed unexpectedly; re-plan from the new screenshot.")
                self.interrupt("needs_replan")
                return

    def _small_change(self, f: Frame, base: Frame | None = None) -> bool:
        """True when the client says only a small region changed ([] = none).

        Never small when, compared with `base`, a window appeared or closed
        (the client's window count) or the captured area changed size: a
        dialog or sheet matters however few pixels it covers."""
        if base is not None and (
            f.meta.get("windows") != base.meta.get("windows") or (f.width, f.height) != (base.width, base.height)
        ):
            return False
        rect = f.meta.get("changed_rect")
        if not isinstance(rect, list):
            return False
        if not rect:
            return True
        if len(rect) != 4:
            return False
        return rect[2] * rect[3] < self.cfg.replan_min_area * f.width * f.height

    async def _settle(self) -> None:
        """Give each action one observation budget, measured from dispatch.

        A long native acknowledgement or a later "done" turn must not
        start a second full wait for the same screen reaction.
        """
        posted = self._last_dispatch_t
        if self.cfg.dry_run or posted is None or posted == self._settled_dispatch_t:
            return
        remaining = self.cfg.app_response_timeout_s - max(0.0, self.clock.now() - posted)
        if remaining > 0:
            await self.ring.wait_change_after(posted, remaining)
        self._settled_dispatch_t = posted

    async def _early_done(self) -> float | None:
        """step_done about the whole task on the settled frame."""
        if not self._can_see():
            return None
        frame = self.ring.newest()
        if frame is None:
            return None
        answers = await self._decide(
            [dq.step_done()],
            text=f"Task: {self.task}\nExpected effect: everything the task asks for is complete.",
            images=[frame],
        )
        if not answers or answers[0].probability is None:
            return None
        self.print(f"early step_done p={answers[0].probability:.2f} ({answers[0].latency_ms:.0f} ms)")
        return answers[0].probability

    async def _verify_done(self, summary: str) -> float | None:
        if not self._can_see():
            return None
        await self._settle()  # the done turn may have acted: judge the frame that shows it
        frame = self.ring.newest()
        if frame is None:
            return None
        answers = await self._decide(
            [dq.step_done()], text=f"Task: {self.task}\nExpected effect: {summary}", images=[frame]
        )
        if not answers:
            return None
        p = answers[0].probability
        self.print(f"step_done p={p:.2f} ({answers[0].backend}, {answers[0].latency_ms:.0f} ms)")
        return p

    # -------------------------------------------------------------------- run
    async def run(self, task: str) -> RunResult:
        if isinstance(self.provider, DisabledPlanner):
            return RunResult("error", error="Planner is off. Choose one in Settings → Models.")
        self.task = task
        start = self.clock.now()
        if self.tasks.active() is None:
            self.tasks.add(task, activate=True)
        prewarm = getattr(self.provider, "prewarm", None)
        if self.cfg.prewarm and prewarm is not None:
            prewarm(system_prompt(self.space, pointer=self.pointer is not None))
        first = await self.ring.wait_first(timeout=5.0)
        if first is None:
            return RunResult("error", error="No screen frame arrived. Check that a display is active and OpenSkyDiver can capture it.")
        if self.transcript:
            await self.ground_target(self.transcript[-1], first)
        else:
            await self.ground_target(task, first)
        result = RunResult("max_turns")
        turn = 0
        empty_turns = 0
        while turn < self.turn_limit:
            if self.killswitch.stopped:
                result.status = "stopped"
                result.summary = self.killswitch.reason or "stopped"
                break
            if self.clock.now() - start > self.time_limit:
                result.status = "timeout"
                break
            if self.interrupted.is_set():
                if self.prepared_speech:
                    self.prepared_speech[-1].cancel()
                    self.prepared_speech = None
                released = self.executor.release_all()
                if released:
                    self.print(f"released held input: {' '.join(e.describe() for e in released)}")
                self.print("interrupted: waiting for the user to be idle for 1.5 s")
                while self.user_idle and self.user_idle() < 1.5 and not self.killswitch.stopped:
                    await asyncio.sleep(0.1)
                self.interrupted.clear()
                if self._command_rejected:
                    self._command_rejected = False
                    self.feedback.append("The rest of that turn was skipped. Look at the new screenshot, then try another way.")
                else:
                    self.feedback.append("The user interrupted; re-check the screen before acting.")
            turn += 1
            early = None
            if (
                self._turn_mutated
                and not self.cfg.cloud_completion_review
                and self.cfg.early_done_threshold is not None
                and self._can_see()
                and not self.cfg.dry_run
            ):
                # Overlap: the planner starts on the same frame while step_done
                # judges it; the planner's commands wait for the answer.
                self._hold = asyncio.Event()
                early = asyncio.create_task(self._early_done())
            self._turn_mutated = False
            turn_task = asyncio.create_task(self._turn(turn))
            if early is not None:
                try:
                    p = await early
                except BaseException:
                    turn_task.cancel()
                    await asyncio.gather(turn_task, return_exceptions=True)
                    raise
                if self.killswitch.stopped:
                    turn_task.cancel()
                    await asyncio.gather(turn_task, return_exceptions=True)
                    self._hold = None
                    result.status, result.summary = "stopped", self.killswitch.reason or "stopped"
                    break
                if p is not None and p >= self.cfg.early_done_threshold:
                    turn_task.cancel()
                    await asyncio.gather(turn_task, return_exceptions=True)
                    self._hold = None
                    self._log("early_done", turn=turn, p=p)
                    result.status, result.verified_p = "done", p
                    result.summary = f"verified complete by step_done (p={p:.2f}) without another planner turn"
                    turn -= 1  # that planner turn was abandoned before it acted
                    break
                self._hold.set()
                self._hold = None
            try:
                n, stopped = await turn_task
            except Exception as exc:
                result.status, result.error = "error", f"{type(exc).__name__}: {str(exc)[:300]}"
                break
            result.commands += n
            if self.killswitch.stopped:
                result.status, result.summary = "stopped", self.killswitch.reason or "stopped"
                break
            if self._asked is not None:
                result.status, result.summary = "asked", self._asked
                break
            if self._done_summary is not None:
                summary = self._done_summary
                if self.cfg.cloud_completion_review:
                    result.status, result.summary = "done", summary
                    break
                p = await self._verify_done(summary) if self.cfg.verify_done else None
                if self.killswitch.stopped:
                    result.status, result.summary = "stopped", self.killswitch.reason or "stopped"
                    break
                result.verified_p = p
                if p is not None and p < self.cfg.done_threshold:
                    if not self.cfg.dry_run and turn < self.cfg.max_turns:
                        self.print(f"not done yet: step_done p={p:.2f} < {self.cfg.done_threshold}, continuing")
                        self.feedback.append(
                            f"Verifier thinks the task is not done yet (p={p:.2f}). Check the screen and continue."
                        )
                        self._done_summary = None
                        continue
                    why = "dry-run: the screen never changes" if self.cfg.dry_run else "no turns left"
                    result.status = "unverified"
                    result.summary = summary
                    result.error = (
                        f"model said done but step_done p={p:.2f} < {self.cfg.done_threshold} "
                        f"(the latest screenshot does not show the claimed effect; {why})"
                    )
                    break
                result.status, result.summary = "done", summary
                break
            # Give malformed output one correction turn with parser feedback.
            # The extended observation budget is for actions, not empty streams.
            if not n and not stopped and not self.interrupted.is_set():
                empty_turns += 1
                if empty_turns >= 2 or turn == self.turn_limit:
                    result.status = "error"
                    result.error = "The planner returned no usable command or answer. Please try again."
                    break
            else:
                empty_turns = 0
            if self._observe_after is not None:
                after, previous = self._observe_after
                self._observe_after = None
                if not await self._observe_action(after, previous):
                    result.status = "error"
                    result.error = "No fresh screen frame arrived after the last action."
                    break
            else:
                # Let the screen react before the next observation.
                await self._settle()
        result.turns = turn
        # Clocks still waiting for a screen change are not worth waiting for.
        for w in self._watchers:
            w.cancel()
        await asyncio.gather(*self._watchers, return_exceptions=True)
        self._watchers = []
        released = self.executor.release_all()
        if released:
            self.print(f"released held input: {' '.join(e.describe() for e in released)}")
        result.timings = self.timings
        for t in self.timings:
            self._log("timing", **t.to_dict())
        self._log("run_done", status=result.status, summary=result.summary, turns=turn, commands=result.commands, error=result.error)
        return result


def timing_table(timings: list[ActionTiming]) -> str:
    cols = ["observation", "transport", "inference", "line", "dispatch", "app_response", "feedback", "total"]
    short = ["obs", "net", "inf", "line", "disp", "app", "fb", "total"]
    head = f"{'#':>5}  {'command':<34}" + "".join(f"{s:>7}" for s in short)
    rows = [head, "-" * len(head)]
    for t in timings:
        c = t.clocks()
        cells = "".join(f"{'-' if c[k] is None else f'{c[k]:.0f}':>7}" for k in cols)
        cmd = t.command if len(t.command) <= 34 else t.command[:31] + "..."
        rows.append(f"{t.turn}.{t.index:<3}  {cmd:<34}{cells}")
    return "\n".join(rows)
