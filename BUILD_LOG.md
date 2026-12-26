# Build log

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
