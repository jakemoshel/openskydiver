import asyncio

from skydrift.act.executor import ExecResult, Executor
from skydrift.act.quartz import DryRunBackend
from skydrift.brain import Brain, BrainConfig, timing_table
from skydrift.capture.ring import FrameRing
from skydrift.clock import SessionClock
from skydrift.config import Config
from skydrift.decide.fake import FakeDecider
from skydrift.providers import DisabledPlanner
from skydrift.providers.fake import FakeProvider
from skydrift.safety.gate import SafetyGate
from skydrift.safety.killswitch import KillSwitch
from skydrift.server.dispatch import WireSink
from skydrift.server.session import Session
from skydrift.types import DisplayGeometry, Frame

DISPLAY = DisplayGeometry(1, 0, 0, 1512, 982, 2.0)


def make(script, decider=None, delay=0.0, **cfg):
    clock = SessionClock()
    ring = FrameRing()
    ring.push(Frame(b"\xff\xd8jpeg", 1280, 831, clock.now(), display=DISPLAY))
    backend = DryRunBackend()
    ks = KillSwitch()
    provider = FakeProvider(script=script, chunk=5, delay_s=delay)
    decider = decider or FakeDecider({"risk": 0, "step_done": 0.9})
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=Executor(backend, clock, ks),
        gate=SafetyGate(decider),
        clock=clock,
        killswitch=ks,
        config=BrainConfig(**{"max_turns": 3, **cfg}),
        printer=lambda msg: None,
    )
    return brain, provider, backend, decider


def test_open_ended_task_observes_each_action_and_runs_past_the_normal_limit(monkeypatch):
    async def run():
        moves = 24
        brain, _, _, _ = make("", dry_run=False, cloud_completion_review=True)
        initial = brain.ring.newest()
        actions = []
        observed = []

        class Planner:
            name = "fixture"
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                step = len(observed)
                assert len(images) == 1
                assert images[0].seq == initial.seq + step
                assert "Win this chess game" in messages[1].content
                observed.append(images[0])
                if step:
                    assert messages[-1].role == "user" and messages[-1].content == ""
                    assert "click 5 5 (ok)" in messages[1].content
                    assert "Post-action observation is enabled" in messages[1].content
                    assert "ms after the last screen-changing action" in messages[1].content
                if step == moves:
                    yield 'done "Checkmate"\n'
                else:
                    if step == 0:
                        yield "observe_after_"
                        yield "action\n"
                    yield "click 5 5\nclick 99 99\n"
                    raise AssertionError("An opted-in turn must close after its first action.")

        async def execute(command, frame):
            posted = brain.clock.now()
            if command.verb == "click":
                assert command.args["x"] == 5 and frame is observed[-1]
                actions.append(command)
                brain.ring.push(Frame(f"board-{len(actions)}".encode(), frame.width, frame.height, posted - 0.01))
                await asyncio.sleep(0)
                brain.ring.push(Frame(f"updated-{len(actions)}".encode(), frame.width, frame.height, brain.clock.now()),
                                seq=frame.seq + 1)
            return ExecResult(command, posted_t=posted)

        brain.provider = Planner()
        monkeypatch.setattr(brain.executor, "execute", execute)
        async with asyncio.timeout(brain.cfg.max_seconds) as deadline:
            brain.task_timeout = deadline
            start_deadline = deadline.when()
            result = await brain.run("Win this chess game")
            assert deadline.when() > start_deadline + 1000
        assert result.status == "done"
        assert len(actions) == moves
        assert result.turns == moves + 1
        assert all(frame.jpeg.startswith(b"updated-") for frame in observed[1:])

    asyncio.run(run())


def test_planner_context_reports_when_the_screen_predates_an_app_open(monkeypatch):
    brain, provider, _, _ = make(
        ['open_app "Calculator"\n', 'done "Opened Calculator"\n'],
        dry_run=False, verify_done=False, app_response_timeout_s=0,
    )
    frame = brain.ring.newest()

    async def execute(command, frame):
        return ExecResult(command, posted_t=frame.t + 0.125)

    monkeypatch.setattr(brain.executor, "execute", execute)
    result = asyncio.run(brain.run("Open Calculator"))
    assert result.status == "done"
    first_prompt, second_prompt = [call["messages"][1].content for call in provider.calls]
    assert "last screen-changing action" not in first_prompt
    assert "Screenshot observed 125 ms before the last screen-changing action." in second_prompt


def test_open_ended_task_never_resends_a_pre_action_frame(monkeypatch):
    async def run():
        brain, provider, _, _ = make("observe_after_action\nclick 5 5\n",
                                     dry_run=False, cloud_completion_review=True, app_response_timeout_s=0.01)

        async def execute(command, frame):
            posted = brain.clock.now()
            brain.ring.push(Frame(b"late delivery, captured earlier", frame.width, frame.height, posted - 0.01))
            return ExecResult(command, posted_t=posted)

        monkeypatch.setattr(brain.executor, "execute", execute)
        result = await brain.run("Configure this app")
        assert result.status == "error"
        assert result.error == "No fresh screen frame arrived after the last action."
        assert len(provider.calls) == 1

    asyncio.run(run())


def test_credential_handoff_circles_current_frame_and_ends_silently(monkeypatch):
    brain, provider, backend, decider = make(
        'circle 10 20 100 50 handoff\nsay "What is your code?"\nclick 50 35\n',
        dry_run=False, verify_done=True,
    )
    initial = brain.ring.newest()
    actions = []

    async def execute(command, frame):
        actions.append((command.verb, command.args, frame))
        return ExecResult(command, posted_t=brain.clock.now())

    monkeypatch.setattr(brain.executor, "execute", execute)
    result = asyncio.run(brain.run("Open account settings"))

    assert [(verb, frame) for verb, _, frame in actions] == [("circle", initial)]
    assert actions[0][1]["handoff"] is True
    assert result.status == "asked" and not result.summary
    assert len(provider.calls) == 1
    assert not backend.posted
    assert not any("step_done" in call["questions"] for call in decider.calls)


def test_disabled_planner_stops_without_calling_the_screen_verifier():
    brain, _, backend, _ = make("", decider=FakeDecider({"step_done": 0.08}))
    brain.provider = DisabledPlanner()
    result = asyncio.run(brain.run("What are my messages?"))
    assert result.status == "error"
    assert result.error == "Planner is off. Choose one in Settings → Models."
    assert result.turns == 0 and result.commands == 0
    assert not backend.posted


def test_commands_dispatch_while_model_is_still_streaming():
    script = "click 10 10\n" + "x" * 200 + "\ndone \"ok\"\n"
    brain, provider, backend, _ = make(script, delay=0.005)
    result = asyncio.run(brain.run("test"))
    assert result.status == "done"
    first = result.timings[0]
    # The click was dispatched long before the provider finished streaming.
    assert first.dispatched_t is not None
    assert provider.timing.done_at is not None
    assert brain.clock.from_mono(provider.timing.done_at) - first.dispatched_t > 0.1
    assert [e.kind for e in backend.posted][:3] == ["mouse_move", "mouse_down", "mouse_up"]


def test_context_carries_held_modifiers_and_confirmed_commands():
    scripts = ["hold shift\nclick 5 5\n", 'release shift\ndone "ok"\n']
    brain, provider, backend, _ = make(scripts)
    result = asyncio.run(brain.run("select things"))
    assert result.status == "done" and result.turns == 2
    second_ctx = provider.calls[1]["messages"][1].content
    assert "Held modifiers: shift" in second_ctx
    assert "click 5 5 (ok, simulated, would ask user)" in second_ctx
    assert "Mode: dry-run" in second_ctx
    assert brain.executor.held.describe() == "none"


def test_rejected_lines_feed_back_and_risky_commands_are_flagged():
    scripts = ["click 99999 1\n", 'type "pay now"\ndone "x"\n']
    decider = FakeDecider({"risk": 4})
    brain, provider, backend, _ = make(scripts, decider=decider)
    result = asyncio.run(brain.run("t"))
    ctx2 = provider.calls[1]["messages"][1].content
    assert "rejected 'click 99999 1'" in ctx2
    typed = [t for t in result.timings if t.command.startswith("type")][0]
    assert typed.extra["verdict"] == "confirm" and typed.extra["risk"] == 1.0
    assert "risk" in decider.calls[0]["questions"]


def test_live_mode_denies_unconfirmed_risky_action():
    brain, provider, backend, _ = make(['type "delete everything"\ndone "x"\n'], decider=FakeDecider({"risk": 4}))
    brain.cfg.dry_run = False
    brain.gate.live = True  # no confirm callback -> deny
    result = asyncio.run(brain.run("t"))
    assert backend.posted == []
    assert result.timings[0].extra["verdict"] == "deny"


def test_kill_switch_stops_run():
    brain, provider, backend, _ = make(["click 1 1\n" * 50], delay=0.01)

    async def go():
        async def kill():
            await asyncio.sleep(0.05)
            brain.killswitch.trigger("test")

        asyncio.create_task(kill())
        return await brain.run("t")

    result = asyncio.run(go())
    assert result.status == "stopped"
    assert len(result.timings) < 50


def test_step_done_verification_and_timing_table():
    brain, provider, backend, decider = make(['done "finished"\n'])
    result = asyncio.run(brain.run("t"))
    assert result.summary == "finished"
    assert any("step_done" in c["questions"] for c in decider.calls)
    table = timing_table(result.timings)
    assert "obs" in table and "done" in table


def test_no_commands_produces_feedback():
    brain, provider, backend, _ = make(["I think I should click.\n", 'done "ok"\n'])
    asyncio.run(brain.run("t"))
    assert "no valid command lines" in provider.calls[1]["messages"][1].content


def test_note_and_task_commands_update_store():
    brain, provider, backend, _ = make(['note "the button is blue"\ntask add "second job"\ndone "ok"\n'])
    asyncio.run(brain.run("first job"))
    titles = [t.title for t in brain.tasks.list()]
    assert titles == ["first job", "second job"]
    assert brain.tasks.notes() == ["the button is blue"]


def test_done_with_low_step_done_is_unverified_in_dry_run():
    brain, provider, backend, _ = make(['done "searched"\n'], decider=FakeDecider({"risk": 0, "step_done": 0.0}))
    result = asyncio.run(brain.run("t"))
    assert result.status == "unverified" and result.verified_p == 0.0
    assert "step_done p=0.00" in result.error and "dry-run" in result.error
    assert len(provider.calls) == 1


def clicks(backend):
    return [e for e in backend.posted if e.kind == "mouse_down"]


def test_early_step_done_ends_task_before_the_next_turn_acts():
    # The model would click again; step_done already sees the task complete.
    scripts = ["click 10 10\n", 'click 20 20\ndone "x"\n']
    decider = FakeDecider({"risk": 0, "step_done": 0.9}, delay_s=0.05)
    brain, provider, backend, _ = make(scripts, decider=decider, app_response_timeout_s=0.05)
    brain.cfg.dry_run = False
    result = asyncio.run(brain.run("t"))
    assert result.status == "done" and result.verified_p == 0.9 and result.turns == 1
    assert "step_done" in result.summary
    # The second turn streamed (overlapped) but its click was held, then dropped.
    assert len(provider.calls) == 2
    assert len(clicks(backend)) == 1
    assert [t.command for t in result.timings] == ["click 10 10"]


def test_early_step_done_below_threshold_lets_the_turn_act():
    scripts = ["click 10 10\n", 'click 20 20\ndone "x"\n']
    decider = FakeDecider({"risk": 0, "step_done": 0.6}, delay_s=0.05)
    brain, provider, backend, _ = make(scripts, decider=decider, app_response_timeout_s=0.05)
    brain.cfg.dry_run = False
    result = asyncio.run(brain.run("t"))
    assert result.status == "done" and result.turns == 2 and result.summary == "x"
    assert len(clicks(backend)) == 2


def test_early_step_done_is_off_in_dry_run_and_when_disabled():
    scripts = ["click 10 10\n", 'done "x"\n']
    for dry, thr in ((True, 0.8), (False, None)):
        brain, provider, backend, decider = make(scripts, app_response_timeout_s=0.05, early_done_threshold=thr)
        brain.cfg.dry_run = dry
        result = asyncio.run(brain.run("t"))
        assert result.turns == 2 and result.summary == "x"


def test_small_changes_never_trigger_needs_replan():
    brain, *_ = make(["done \"x\"\n"])
    f = Frame(b"", 1000, 500, 0.0)
    f.meta["changed_rect"] = []
    assert brain._small_change(f)
    f.meta["changed_rect"] = [0, 0, 50, 50]
    assert brain._small_change(f)
    f.meta["changed_rect"] = [0, 0, 400, 300]
    assert not brain._small_change(f)
    del f.meta["changed_rect"]
    assert not brain._small_change(f)


def test_a_new_window_is_never_a_small_change():
    brain, *_ = make(["done \"x\"\n"])
    base = Frame(b"", 1000, 500, 0.0)
    base.meta["windows"] = 1
    f = Frame(b"", 1000, 500, 1.0)
    f.meta.update(changed_rect=[10, 10, 40, 20], windows=1)
    assert brain._small_change(f, base)
    f.meta["windows"] = 2  # a small dialog opened
    assert not brain._small_change(f, base)
    g = Frame(b"", 1000, 560, 1.0)  # the captured area grew
    g.meta.update(changed_rect=[10, 10, 40, 20], windows=1)
    assert not brain._small_change(g, base)


def test_done_with_low_step_done_keeps_going_in_live_mode():
    scripts = ['done "too early"\n', 'done "really done"\n']
    brain, provider, backend, _ = make(scripts, decider=FakeDecider({"risk": 0, "step_done": 0.1}), max_turns=2)
    brain.cfg.dry_run = False
    result = asyncio.run(brain.run("t"))
    assert len(provider.calls) == 2
    assert "not done yet" in provider.calls[1]["messages"][1].content
    assert result.status == "unverified" and "no turns left" in result.error


def test_done_stops_reading_and_ignores_trailing_actions():
    brain, provider, backend, _ = make('done "ready"\nclick 5 5\n')
    provider.chunk = 1024
    result = asyncio.run(brain.run("finish"))
    assert result.status == "done"
    assert not backend.posted


def test_cancel_watch_reacts_without_polling():
    import threading
    import time

    async def go(mode: str) -> float:
        brain, provider, _, _ = make('done "ok"\n')
        cancelled = asyncio.Event()
        cancel_t = [0.0]

        async def cancel():
            cancel_t[0] = time.perf_counter()
            cancelled.set()

        provider.cancel = cancel
        task = asyncio.create_task(brain._cancel_watch())
        await asyncio.sleep(0.01)
        if mode == "interrupt":
            t0 = time.perf_counter()
            brain.interrupt("user input")
        elif mode == "killswitch":
            t0 = time.perf_counter()
            brain.killswitch.trigger("Esc pressed twice")
        else:
            t_holder = [0.0]

            def fire():
                t_holder[0] = time.perf_counter()
                brain.killswitch.trigger("Esc pressed twice")

            th = threading.Thread(target=fire)
            th.start()
            th.join()
            t0 = t_holder[0]
        await asyncio.wait_for(cancelled.wait(), timeout=1.0)
        await task
        return (cancel_t[0] - t0) * 1000

    for mode in ("interrupt", "killswitch", "killswitch_thread"):
        latency_ms = asyncio.run(go(mode))
        assert latency_ms < 25.0, f"{mode} took {latency_ms:.2f} ms"


def test_cross_thread_interrupt_sets_flag_immediately():
    import threading

    async def go() -> tuple[bool, bool]:
        brain, provider, _, _ = make('done "ok"\n')
        cancelled = asyncio.Event()

        async def cancel():
            cancelled.set()

        provider.cancel = cancel
        task = asyncio.create_task(brain._cancel_watch())
        await asyncio.sleep(0.01)

        seen_immediately = [False]
        done = threading.Event()

        def fire():
            brain.interrupt("user input")
            seen_immediately[0] = brain.interrupted.is_set()
            done.set()

        th = threading.Thread(target=fire)
        th.start()
        done.wait(timeout=1.0)
        # Even before yielding to the event loop, is_set() must already be True.
        visible_before_yield = brain.interrupted.is_set()
        await asyncio.wait_for(cancelled.wait(), timeout=1.0)
        await task
        th.join()
        return seen_immediately[0], visible_before_yield

    seen_in_thread, visible_before_yield = asyncio.run(go())
    assert seen_in_thread and visible_before_yield


def test_replan_watch_reacts_to_frame_push_without_polling():
    import time

    async def go() -> tuple[float, bool]:
        decider = FakeDecider({"risk": 0, "step_done": 0.9, "needs_replan": 0.9}, supports_images=True)
        brain, *_ = make('done "ok"\n', decider=decider)
        brain.task = "click button"
        request_t = brain.clock.now()
        task = asyncio.create_task(brain._replan_watch(request_t))
        await asyncio.sleep(0.01)

        # Small change should be ignored without calling needs_replan.
        small = Frame(b"small", 1280, 831, brain.clock.now() + 0.001, changed=True)
        small.meta["changed_rect"] = [0, 0, 10, 10]
        brain.ring.push(small)
        await asyncio.sleep(0.01)
        assert not any("needs_replan" in c["questions"] for c in decider.calls)

        # Large change should wake _replan_watch immediately and interrupt the turn.
        big = Frame(b"big", 1280, 831, brain.clock.now() + 0.02, changed=True)
        big.meta["changed_rect"] = [0, 0, 900, 600]
        t0 = time.perf_counter()
        brain.ring.push(big)
        await asyncio.wait_for(task, timeout=1.0)
        return (time.perf_counter() - t0) * 1000, brain.interrupted.is_set()

    latency_ms, interrupted = asyncio.run(go())
    assert interrupted
    assert latency_ms < 40.0, f"_replan_watch took {latency_ms:.2f} ms"


def test_replan_watch_ignores_superseded_changed_frame_behind_heartbeat():
    async def go() -> bool:
        decider = FakeDecider({"risk": 0, "step_done": 0.9, "needs_replan": 0.9}, supports_images=True)
        brain, *_ = make('done "ok"\n', decider=decider)
        brain.task = "click button"
        request_t = brain.clock.now()
        task = asyncio.create_task(brain._replan_watch(request_t))
        await asyncio.sleep(0.01)

        # Push a changed frame immediately followed by an unchanged heartbeat before the loop wakes.
        stale = Frame(b"stale", 1280, 831, brain.clock.now() + 0.001, changed=True)
        stale.meta["changed_rect"] = [0, 0, 900, 600]
        heartbeat = Frame(b"hb", 1280, 831, brain.clock.now() + 0.002, changed=False)
        brain.ring.push(stale)
        brain.ring.push(heartbeat)
        await asyncio.sleep(0.02)

        called = any("needs_replan" in c["questions"] for c in decider.calls)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        return called

    assert not asyncio.run(go())


def test_replan_watch_catches_frame_pushed_before_watcher_starts():
    async def go() -> bool:
        decider = FakeDecider({"risk": 0, "step_done": 0.9, "needs_replan": 0.9}, supports_images=True)
        brain, *_ = make('done "ok"\n', decider=decider)
        brain.task = "click button"
        request_t = brain.clock.now()
        # Frame arrives after request_t, before _replan_watch begins executing.
        early = Frame(b"early", 1280, 831, request_t + 0.01, changed=True)
        early.meta["changed_rect"] = [0, 0, 900, 600]
        brain.ring.push(early)
        await asyncio.wait_for(brain._replan_watch(request_t), timeout=1.0)
        return brain.interrupted.is_set()

    assert asyncio.run(go())


def test_planner_points_with_overlay_strokes_only(monkeypatch):
    async def run():
        brain, _, _, _ = make(
            'point "Click Save"\nclick 210 150 "Save"\n'
            'arrow 400 240 210 150\nline 75 30 300 30\ndone "Marked Save"\n',
            dry_run=False,
        )
        session = Session(Config(provider="none", decider="local"))
        published = []

        async def emit(event, /, **payload):
            assert event == "ink.draw"
            published.append((payload["kind"], payload["shape"], payload["params"], payload["frame_seq"]))
            return True

        monkeypatch.setattr(session, "emit", emit)
        brain.executor = WireSink(session)
        try:
            result = await brain.run("Point to Save")
            assert result.status == "done"
            assert "point \"Click Save\" (skipped: annotation only)" in brain.confirmed
            assert "click 210 150 \"Save\" (skipped: annotation only)" in brain.confirmed
            seq = brain.ring.newest().seq
            assert published == [
                ("arrow", "arrow", {"x": 400, "y": 240, "x2": 210, "y2": 150}, seq),
                ("line", "line", {"x": 75, "y": 30, "x2": 300, "y2": 30}, seq),
            ]
        finally:
            await session.close()

    asyncio.run(run())


def test_visual_guidance_blocks_planner_actions(monkeypatch):
    for task in ("show me where to click", "which button should I use?", "point me to Settings",
                 "draw an arrow from Search to Filters", "show me the Search button"):
        brain, _, _, _ = make('click 50 35\npress cmd+t\ncircle 10 20 100 50\ndone "Marked"\n',
                              dry_run=False, max_turns=1)
        actions = []

        async def execute(command, frame):
            actions.append(command.verb)
            return ExecResult(command, posted_t=brain.clock.now())

        monkeypatch.setattr(brain.executor, "execute", execute)
        asyncio.run(brain.run(task))
        assert actions == ["circle", "done"], task


def test_desktop_empty_plans_have_one_retry_and_never_claim_success():
    async def run():
        for output in ("", "   \n", "Invalid prose.", "click 99999 1\n", 'say "  "\n',
                       "done\n", 'done ""\nclick 20 20\n', "observe_after_action\n",
                       'done "unterminated', 'say "unfinished', r'done "escaped\"'):
            for chunk in (1, 5, 128):
                brain, provider, backend, _ = make(output, cloud_completion_review=True, dry_run=False)
                provider.chunk = chunk
                result = await brain.run("Summarize the page")
                assert result.status == "error", (output, chunk, result)
                assert "no usable command or answer" in result.error
                assert len(provider.calls) == result.turns == 2
                assert not result.commands and not backend.posted
                assert "no valid command lines" in provider.calls[1]["messages"][1].content

    asyncio.run(run())


def test_empty_plan_retry_budget_resets_on_progress():
    brain, provider, _, _ = make(["", 'note "Found a result"\n', "bad output", 'done "A result"\n'],
                                  cloud_completion_review=True, max_turns=4)
    result = asyncio.run(brain.run("Find a result"))
    assert result.status == "done" and result.summary == "A result"
    assert len(provider.calls) == 4
    assert brain.tasks.notes() == ["Found a result"]


def test_empty_plan_last_turn_is_an_explicit_error():
    brain, provider, _, _ = make("", cloud_completion_review=True, max_turns=1)
    result = asyncio.run(brain.run("Read this page"))
    assert result.status == "error" and "no usable command" in result.error
    assert len(provider.calls) == 1


def test_completion_after_an_action_or_reply_never_retries_that_action():
    async def run():
        for script in (['say "The price is $5."\ndone\n'], ['click 10 10\n', 'done ""\n'],
                       ['say "The price is $5."\ndone "The price is $5."\n']):
            brain, provider, _, _ = make(script, cloud_completion_review=True)
            result = await brain.run("Check the price")
            assert result.status == "done" and result.commands == 2
            assert result.turns == len(provider.calls) == len(script)

    asyncio.run(run())
