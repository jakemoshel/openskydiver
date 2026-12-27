# Latency

For the current Parakeet MLX and DeepSeek Gateway setup, run `python3 scripts/latency-report.py SESSION.jsonl` on a local session. Compare local commands and cloud turns separately. The logged pause is a configured threshold. Measure actual last sound to action independently.

The historical benchmark numbers below were measured on one Mac: Apple M4, 10 cores, 16 GB of memory, macOS 27.2.1, at commit `f72478e` on 2026-12-16 (IST). Routes that have not been run say so and give the command that measures them.

## What is measured and what is not

There is no single end-to-end measurement from the end of live microphone speech to the final app repaint. Each stage below is timed separately, so do not add rows together as one combined "time to click" number.

| Stage | Status |
|---|---|
| On-device speech end-of-utterance wait & Parakeet Unified transcription (synthetic `say` clips) | [Measured](#on-device-voice-parakeet-unified) (`n=5` per clip) |
| Transcript → command sent to the app (offline brain & WebSocket) | [Measured](#the-brain-without-a-model) (`n=20`) |
| Transcript → real action posted to FixtureApp (Tier 0 & AX prefetch) | [Measured](#live-routes) (`n=20`) |
| Transcript → first verified action via ChatGPT Plus (`codex:`) | [Measured](#live-routes) (`n=3`) |
| Ollama (`ollama:qwen3-vl:2b`) and Gemini Live (`gemini-live:gemini-4-live`) | Pending live run |
| Live microphone acoustics + target app final redraw | Not measured (depends on mic & app) |

## On-device voice (Parakeet Unified)

Measured on 2026-12-17, when the app moved to this model, with `app/build/skydrift-client bench-voice --runs 5 --version unified --out docs/benchmarks/voice-unified.jsonl` using macOS `say` (`Samantha`) clips padded with 1.5 s of silence and varied start offsets across the 256 ms Silero chunk boundary.

Even though the pause setting is `0.38 s` in 256 ms Silero steps, the real measured wait from the last audible sound to Silero's `.ended` event is **~657–669 ms median** (`554–771 ms` range, depending on chunk alignment and speech tail). Parakeet Unified 0.6B transcribes on the Neural Engine in **34–45 ms**. The model it replaced, Parakeet TDT 0.6B v2, took 38–50 ms on the same clips the same day.

| Clip | Audio (s) | Endpoint wait median (ms) | Endpoint wait max (ms) | Transcribe median (ms) | Transcribe max (ms) | Exact words |
|---|---:|---:|---:|---:|---:|---:|
| Short (`"scroll down"`) | 0.96 | 657 | 759 | 34.5 | 36.6 | 5/5 |
| Medium (`"click the search box..."`) | 2.37 | 669 | 771 | 37.7 | 37.9 | 5/5 |
| Long (`"please open Safari..."`) | 5.76 | 656 | 758 | 45.0 | 45.2 | 5/5 |

- Model load: `111 ms` once macOS has prepared the model for this Mac. The first load after the download takes longer and runs in the background.
- Raw samples: [benchmarks/voice-unified.jsonl](benchmarks/voice-unified.jsonl).

## The brain without a model

Tier 0 is the set of requests the brain handles with local rules and no model call: shortcuts such as `"scroll down"`, dictation cleanup, and clicks on a control whose name matches uniquely.

Measured at commit `f72478e` with Python 3.13.13 (load average 6.43). Each route ran 20 times after 5 untimed warm-up runs.

| Route | Median (ms) | p95 (ms) | Min (ms) | Max (ms) | n |
|---|---:|---:|---:|---:|---:|
| Tier 0 shortcut routing, `"scroll down"` | 0.0074 | 0.0085 | 0.0066 | 0.0089 | 20 |
| Tier 0 exact match, `"click Search"` (120 elements) | 0.0389 | 0.0396 | 0.0377 | 0.0420 | 20 |
| Safety rule, click on `"Delete"` | 0.0018 | 0.0020 | 0.0017 | 0.0020 | 20 |
| Dictation routing and cleanup | 0.0061 | 0.0064 | 0.0060 | 0.0064 | 20 |
| WebSocket round trip, `"scroll down"` | 0.234 | 0.265 | 0.204 | 0.319 | 20 |
| WebSocket round trip, `"click Search"` (120 elements) | 0.377 | 0.406 | 0.358 | 0.564 | 20 |
| WebSocket round trip, dictation | 0.221 | 0.249 | 0.194 | 0.269 | 20 |

Raw samples: [benchmarks/offline-tier0.jsonl](benchmarks/offline-tier0.jsonl).

### What each offline clock covers

| Routes | Starts | Stops | Leaves out |
|---|---|---|---|
| Routing, match, and dictation | The text and its context are in memory | The command, or the cleaned text, is ready | Speech, accessibility prefetch, safety gate, network, and the action |
| Safety rule | The command is in memory | The rule answers `"ask first"` | Your answer, and any decision model |
| WebSocket round trip | The client starts to send the transcript | The client has read the command | Speech, accessibility prefetch, and the action |

- The WebSocket routes run the real session code in a second process over `127.0.0.1`, with the bearer token and the safety gate on. The decision model is the built-in rules (`local`).
- p95 is the nearest-rank value, so it is always a real sample. With 20 runs it is the 19th fastest.

## Live routes

Measured against the release build of `FixtureApp.app` and `skydrift-client` in background mode at commit `f72478e`. For clicks and vision turns, the harness reads FixtureApp's label afterwards and counts a run only when the right item opened.

| Route | Median (ms) | p95 (ms) | Min (ms) | Max (ms) | n | Clock |
|---|---:|---:|---:|---:|---:|---|
| Tier 0 shortcut, `"scroll down"` | 7.634 | 11 | 6.474 | 42 | 20/20 | Transcript handed to brain → client reports scroll posted to FixtureApp |
| Accessibility prefetch, FixtureApp | 4.570 | 11 | 3.731 | 16 | 20/20 | Brain asks for element list → list received (runs in parallel while you speak) |
| Tier 0 prefetched click, `"click Jev result N"` | 8.804 | 12 | 7.803 | 14 | 20/20 | Transcript handed to brain → client reports `ax-press` done (prefetch excluded, verified read-back) |
| ChatGPT Plus vision turn, `codex:` | 2,907 | — | 1,590 | 4,300 | 3/3 | Transcript handed to brain → client reports first verified `ax-press` done (model call included) |
| Ollama, `ollama:qwen3-vl:2b` | Pending | — | — | — | — | Same as above |
| Gemini Live, `gemini-live:gemini-4-live` | Pending | — | — | — | — | Last voiced audio sent → first action done |

- **All 3 individual `codex:` runs** (`docs/benchmarks/live-codex.jsonl`, load average 8.16):
  - Run 1 (cold start, launches Codex + thread): **4,300 ms** (`ax-press`, verified)
  - Run 2 (warm): **1,590 ms** (`ax-press`, verified)
  - Run 3 (warm): **2,907 ms** (`ax-press`, verified)
- Raw samples: [benchmarks/live.jsonl](benchmarks/live.jsonl) and [benchmarks/live-codex.jsonl](benchmarks/live-codex.jsonl).
- FixtureApp uses `"Jev result N"` links for Tier 0 clicks (`"click Search"` is not unique there because both its search field and button share that name).

## Run it yourself

The offline routes need no key, no network, and no app build, and they send no input to your Mac:

```bash
make brain-only
.venv/bin/python scripts/bench.py --offline --runs 20 --out docs/benchmarks/offline-tier0.jsonl
```

The live and voice routes need the release build (`make app`), plus Accessibility and Screen Recording permission for your terminal. Live routes open FixtureApp and act only inside it in background mode:

```bash
make app
.venv/bin/python scripts/bench.py --live --runs 20 --out docs/benchmarks/live.jsonl
app/build/skydrift-client bench-voice --runs 5 --version unified --out docs/benchmarks/voice-unified.jsonl
```

Model routes spend quota or API credit, so each one runs only when named (default 3 model runs; pass `--runs 1` so Tier 0 isn't repeated 20 times):

```bash
# ChatGPT Plus. Sign in from the app first.
.venv/bin/python scripts/bench.py --live --runs 1 --vision codex: --out docs/benchmarks/live-codex.jsonl

# Local model
ollama pull qwen3-vl:2b
.venv/bin/python scripts/bench.py --live --runs 1 --vision ollama:qwen3-vl:2b --out docs/benchmarks/live-ollama.jsonl

# Gemini Live. Needs GEMINI_API_KEY.
.venv/bin/python scripts/bench.py --live --runs 1 --gemini-live gemini-live:gemini-4-live --out docs/benchmarks/live-gemini.jsonl
```

- Each run saves every sample as JSON lines with the machine, commit, and load average.
- Failed runs stay in the file and appear in the sample count (e.g., `2/3`), and exit with status 1.

## Acting while hold-to-talk is active

Parakeet supplies a shared prefix from two successive partial transcripts. The Local Gate Model decides whether the stable request or completed first clause is ready. A known screen annotation uses the overlay. Other ready requests enter the same local rules and planner that handle final speech, including the desktop safety checks. Planner requests keep the newest screenshot, selected text, and recent task exchanges. An identical final transcript acknowledges the existing task. Follow-up clauses wait for the first step, and a changed request stops the in-flight task before asking for the remainder.

The regression checks below use synthetic partials and fake acknowledgements. They verify that dispatch precedes the final transcript and that the final transcript cannot repeat the first clause.

```bash
PYTHONPATH=src .venv/bin/python -m pytest -q tests/test_speech_gate.py tests/test_speech_preview.py tests/test_local_circle.py
swift test --package-path app --filter VoicePartialTests
```

## Rolling screen frames

OpenSkyDiver continuously captures the local display at up to four frames per second. A planner turn sends the newest screenshot by default. Set `frames_per_turn = 3` in the brain configuration for motion-sensitive work that needs a short sequence. That mode sends up to three distinct recent views from the same display and capture geometry, newest last. Identical heartbeat frames are collapsed and older views expire after 1.5 seconds. Hold-to-talk can avoid a speculative cloud request during screen motion when that single-frame request cannot be reused.

## Local model-call records

OpenSkyDiver writes call metadata to the private session JSONL files in `~/Library/Logs/Skydrift/sessions/`. Filter for `model_call_started` and `model_call` to see matched requests, model names, local/cloud location, elapsed time, and outcome. Planner calls include the number of submitted screenshots and the token or cache counters when the provider supplies them. Live video uses one connection record rather than a record for every frame.

The model-call records contain no audio, screenshot, prompt, or API key. The surrounding diagnostic session file can include transcripts and planner context, so share only the filtered records if you need to report a model issue.

```bash
jq -c 'select(.type == "model_call" or .type == "model_call_started")' ~/Library/Logs/Skydrift/sessions/s_*.jsonl
```
