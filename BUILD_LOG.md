# Build log

## 2026-12-27 · Browser follow-ups and hands-free previews

A replay of two spoken requests opened Chrome and sent an ambiguous service name to the planner. Explicit app launches still use the native launcher. The browser test file passed. Hands-free previews now use the same wake setting as final speech. The Swift suite passed with 395 tests reported. Command receipt and outcome events omit arguments, and concurrent app log writers append at the end of the file.

## 2026-12-27 · Speaking feedback and diagnostics

Held and wake-addressed speech now shows local Parakeet previews in a two-line pill. Stable quick commands can finish after 650 ms and longer punctuated requests after 1.1 seconds. Unfinished requests keep the two-second window. The popover links to history and Voice settings links to the local log. Voice events record timing, cancellation and delivery without audio or words.

The Swift suite passed (394 tests reported) and 2,302 Python tests passed. Timing and display checks used synthetic input.

## 2026-12-27 · Multichannel microphone conversion

Two capture attempts delivered digital silence. A synthetic 48 kHz tone using the built-in microphone’s three unknown channel labels also converted to zeros. Explicitly selecting input channel zero restored the tone in the 16 kHz speech and 24 kHz live formats. The stereo and discrete three-channel regression cases passed. A live call still needs a user-initiated mic check.

## 2026-12-27 · Detect stalled microphone capture

A simulated microphone that started without delivering buffers left the engine listening indefinitely. Hands-free capture now retries once with a fresh audio engine if input stalls before speech or starts with digital silence. Interrupted speech is discarded. Persistent loss reports an error. Local diagnostics record the first signal and speech detection without words or audio.

Swift reported 391 tests with two opt-in skips. Synthetic tests covered a missing stream, digital silence, recovery, stale callbacks and a stalled hold. The cause of the live call symptom remains unconfirmed.

## 2026-12-27 · Shorter planner input and local browser commands

The standard pixel prompt with observed turns fell from 2,728 to 1,409 cl100k_base tokens against 9012514. All 28 command signatures and the consent and credential instructions remain. This proxy excludes screenshots and user context. Live DeepSeek quality and billing were not measured.

Eight browser phrases previously classified for visual planning produced the intended local key commands in 800 offline WebSocket trials (100 per phrase). Median transcript-to-command times ranged from 0.25 to 0.30 ms and p95 from 0.28 to 0.34 ms. No input reached a real browser.

Page preparation skips an extra control query unless a pending launch requires window verification. With a simulated 10 ms client delay across 100 trials each, median/p95 preparation fell from 22.51/22.76 to 11.31/11.40 ms. The normal pre-turn control refresh and secure field check remain. All 2,300 Python tests passed.

## 2026-12-27 · Launch events and repeated page reads

Unconfirmed launches now wake on foreground and frame events. In 100 simulated handoffs with the right app already in front and a changed frame arriving immediately after the wait began, median/p95 frame-to-resume time fell from 51.15/51.26 ms to 0.033/0.049 ms. This measures polling overhead only.

The planner keeps the newest copy of each distinct 6,000-character page excerpt. It still gets the current full page. On the sixth identical synthetic page read, the page hint shrank from 36,147 to 6,063 characters (7,359 to 1,235 tokens using cl100k_base as a proxy). The 202 focused tests passed.

## 2026-12-27 · Reuse complete MLX readings on release

Hold to Talk and manual commit can reuse a successful Parakeet reading from the same utterance when it covers every sample. A control tail, failed reading or extra audio still requires final recognition. The offline dictation benchmark now uses an explicit command.

On this M4, a Swift test fed synthetic speech to the installed MLX worker, waited for a full preview and timed key release to the transcript callback. Against 46bd187, 100 trials per phrase after warmup gave median/p95 in milliseconds of 36.965/40.089 → 0.069/0.092 for “scroll down” and 76.809/80.765 → 0.074/0.105 for “find the latest report in my downloads folder”. These trials isolate exact matches. They exclude live microphone timing, real Accessibility queries, cloud planning and screen updates. Python passed 2,292 tests. Swift reported 388 tests with two opt-in skips.

## 2026-12-27 · Simpler settings

Removed the connection controls, read-only routing details and duplicate speech status. Added help for voice controls, clearer labels and recovery for incompatible connection settings. Agent setup uses the installed executable. An occupied local port reproduced the missing recovery option before the fix. The Swift suite passed with two opt-in desktop tests skipped.

## 2026-12-27 · Voice visibility and browser routing

Settings → Voice now remembers whether to show Start between sessions. It defaults to visible. Added page navigation, tab recovery and spoken number variants. Ambiguous tab references no longer launch apps. Verified immediate visibility and persistence in Swift, plus spoken command dispatch through a dry-run WebSocket.

## 2026-12-27 · Local browser commands and spoken stop

Added browser-only navigation phrases and excluded numbered tabs from app launches. During active work, queued speech now gets another recognition pass as soon as the recognizer is free. Long speech checks the addressed stop tail after each audio chunk. Documented the Parakeet MLX and DeepSeek Gateway setup.

The Python suite passed. Swift reported 388 tests with three opt-in skips. Nine Safari phrases each produced one expected key command over a dry-run WebSocket. Live microphone latency remains unmeasured.

## 2026-12-26 · Mac runner capacity

CI tests and builds the preview on one Mac. Linux rechecks the checksum and publishes after all checks pass. The retry workflow only requests another Mac when GitHub reports an allocation failure before any step ran, up to three attempts total. Actionlint passed. A dry run matched three historical allocation failures and skipped a successful run.

## 2026-12-26 · Daily update check

The app checks at 5 PM local time and shows the same Update and Later choices only for a newer build. Added a schedule test across the spring daylight saving change.

## 2026-12-26 · Check before updating

Check for Updates now shows Update and Later when a newer build is available. Source builds check the remote commit without changing the checkout. The signed build and 384 Swift tests passed.

## 2026-12-26 · Update App

The menu bar popover, both menus and Settings share one Update App action. Disk image installs verify the preview before relaunching. Source installs build a clean fast-forward of upstream main in a staging folder. Verified that a dirty checkout stops before fetching and a current checkout skips the build. The Swift suite passed 384 tests.

## 2026-12-26 · Light native interface

OpenSkyDiver now launches in light mode. The command panel, settings, setup, and callouts share white surfaces, zinc borders, and dark primary actions.

The TypeSafe Jev adapter was removed. Saved app selections use the built-in rules. A custom System One server takes its key from `SYSTEMONE_API_KEY`.

## 2026-12-26

- Added local circles for named controls and restricted visual guidance to annotations and read-only planner actions. Speech previews prepare Accessibility context and leave guidance to the final transcript. Added voice-model regression checks in [Decision models](docs/decision-models.md#after-changing-the-speech-model).
- Made the planner prompt spell out the minimal command format and add elapsed action time to screenshot context. The parser rejects streamed typing with an unfinished quoted payload.

- Routed complete common-app requests through the native launcher before cloud planning. Added command-only corrections for app names reproduced with the installed Phonon Nano worker.
- Verified held-voice app aliases and duplicate rejection with the macOS Swift suite. Replayed the observed transcripts through the Python session tests.
- Published the experimental Phonon-2 MLX command adapter on Hugging Face. Held-out synthetic exact matches were 120/128 for desktop commands and 64/96 for app commands. The app continues to use Phonon Nano by default.
- Added curved arrows and connectors for screen annotations and varied the hand-drawn strokes across marks.

## 2026-12-26 · Task controls

The brain rejects malformed task IDs before changing the selected task. All 17 server tests passed, including a WebSocket regression for boolean, fractional and malformed string IDs.

## 2026-12-26 · Shared task queue

Task creation now reserves the SQLite writer before checking for active work. A two-connection regression reproduced the lost selection. All 20 task store and safety tests passed after the fix.

## 2026-12-26 · Held-key cleanup test

The simulated client now checks and acknowledges release all after a denied shortcut. The 17 server tests took 0.29 seconds locally, down from 30.40 seconds.

## 2026-12-26 · Gemini Live disconnects

Both receive paths report the peer's close code or 1006 if the connection vanished without a close frame. All 67 Gemini and provider regression tests passed with deprecations treated as errors.

## 2026-12-26 · Restart Live after disconnect

A provider close now releases the live session and stops media processing before reporting the disconnect. A fake provider reproduced the blocked restart. All 50 live, audio and frame tests passed.

## 2026-12-26 · Realtime close event

OpenAI Realtime reports a missing close frame as 1006 and emits the closed event without accessing a deprecated property. All 15 live tests passed with deprecations treated as errors.

## 2026-12-26 · Literal text in Live commands

Live resolves screen references only in the coordinate argument. Typed mentions and label text stay intact. The regression reproduced a mention turning into pixel coordinates. All 17 focused tests passed.

## 2026-12-26 · Live command cancellation

Live requires a successful result before sending the next command. A cancelled or missing typing result now prevents a following Enter. All 97 Live, stop barrier and review tests passed.

## 2026-12-26 · Live batch limit

The existing 12-command limit now rejects a larger request before any action runs. The regression covers both 12 and 13 commands. All 18 Live tests passed.

## 2026-12-26 · Partial transcript test timing

The voice test now waits for all queued samples before releasing the first transcription. A 12 ms delay per fake detector step reproduced the failure and passed with the new synchronization. Removed the delay and verified all 489 Swift tests.
