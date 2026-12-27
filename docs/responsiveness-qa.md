# OpenSkyDiver responsiveness: what to measure

The capture sender holds at most one screenshot pair in flight and one fresh waiting frame. It does not queue speech or control messages behind a list of obsolete screenshots. A frame already on the socket still has to finish.

A good interaction isn't one number. Measure **time to first intended action**, **time from a new instruction to cancellation**, and **time from last action to a finished result** separately. A cursor or overlay update is not proof that macOS performed the action.

## Browser and stop checks

In Safari with three tabs, say “switch to tab three” and verify one local Cmd-3 and no planner call. Repeat with “go to the first tab”. In Terminal, neither phrase should launch an app or send a numbered shortcut.

During active work, queue a second audio chunk while the first is being transcribed. Stop recognition should resume when the first result returns, even without further microphone input. Beyond the preview limit, check the bounded tail every 256 ms of new audio and require explicit address. This interval excludes recognition time.

## Expected paths

| Example | What a good run does | Negative test |
| --- | --- | --- |
| “Hey OpenSkyDiver, open Notes” in hands-free Drive mode | On repeated, matching local partials, the explicit wake and exact built-in app name can route a single reversible action while audio and capture continue. No new planner/timing-model call is needed. | Normal conversation, unknown apps, secure/text focus, no Drive consent, stale display or unsupported servers do not take the early path. |
| “Hey OpenSkyDiver, scroll down” in hands-free Drive mode | A bounded local scroll runs only with a current, suitable window on the intended display; the same final utterance does not repeat it. | Switch apps, change displays, or change the phrase before the queued command. The stale scroll must not land elsewhere. |
| Hold to Talk while a task is running | The old run yields immediately to deliberate input. With a negotiated local shortcut lane, holding the key is the explicit address: two matching exact shortcuts can start before release without an optional timing model. The rest of the request is routed after release with current app context. | Press to speak, stay silent, or change your mind before releasing; late callbacks must not revive the previous task. |
| “Stop” or corrective “no” while a task is active | The Mac's existing hard stop cancels the current and queued commands as soon as a local partial identifies the stop. A deliberate held “no, open Notes instead” can preserve only that utterance, then requires the exact supported final, the matching stop acknowledgment, and current safe context. Otherwise use a fresh request to redirect. | “Open Stopwatch” and “type no” aren't stops. No leftover click, held modifier, repeat action, or old approval should survive a stop. The spoken route is for on-device voice; Esc twice is the universal fallback. |
| Open an app, then act in it | Show “Opened” only when a window was observed; otherwise show an honest status. Later action uses fresh app/window context, not the previous app's screen. | Slow start, minimized/no window, separate display, app not found, or activation redirected to another app must not turn into a blind click or keystroke. |
| Finish after the last action | One bounded app-response budget per action, no second full wait for the same response. A late completion check must not overwrite a stopped task. | Unchanged view, prompt rendered after a delay, stopped during verification, and verifier disagreement remain distinct outcomes. |
| Local vision fallback | Model Logs can identify an attempted vision decision and a bounded reason it fell back, without storing raw visual or speech content. | A missing local setup, unavailable response, low confidence, or invalid candidate isn't recorded as a successful local result. A cloud planner isn't the same component as a local decision model. |

## Mac experiments

Run against a harmless test screen, such as the bundled FixtureApp or a blank Notes window, with approved input and screen permissions. Use the same input mode, model setup, and device for before/after. Measure cold first interaction separately from warm repeats.

1. **Voice vs typed:** use the same simple shortcut in each, then compare utterance start/last word, first action, and Done. Repeat with and without an explicit wake. Record which path ran.
2. **Launch:** use a warm app, then a cold app, then a minimized app and another display. Record launch request, acknowledged activation, first eligible captured window, first next action, and Done. Some apps do not open a window on activation.
3. **Interruption:** stop while the planner is thinking, while a local preview is pending, while an approval is displayed, and after an app launch but before the follow-up action. Redirect with Hold to Talk or start a fresh request after a hard stop.
4. **Model routing:** check Local and Cloud in Model Logs. A deterministic shortcut should need neither. Compare local decision, local vision fallback, and planner latency without assuming weights are installed.
5. **Completion:** compare the actual task status in History with how long an overlay stays visible. A display dwell after Done is not action-loop latency.

Use the repo's [latency benchmarks](latency.md) for repeatable samples. A captured session file can include private context; share only redacted timing or model-call metadata. Do not add the separate benchmark rows together or claim a multiplier until measured end to end.


For a shareable summary, run `python3 scripts/latency-report.py /path/to/s_SESSION.jsonl` on the Mac. It reads only the session file you choose and prints timing metadata, never transcripts, commands, model names, or payloads. It reports Mac speech timings, session-wide local/cloud action-model calls (first token separately from total when recorded), matched server dispatch/ACK delays, and same-task-ID terminal states separately. The upper-tail p95 appears only with at least 20 samples. An ACK is not an OS post or app redraw; the log cannot safely join a spoken request to its first action or completion. In the preview release, Model Logs can group tagged calls by task. For the optional local Nano service, see [Local decisions on Apple Silicon](local-mlx.md).

### Required cloud planning

Check typed and finalized spoken requests with a mocked provider and a synthetic, scoped frame. Exact commands and literal dictation should stay local. A blocked multi-step request should produce no desktop action. Verify that changing the recipient or revoking consent cancels active work, clears queued input, and requires approval before a new request. Use synthetic data and explicit authorization for any live provider test.
