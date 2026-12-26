# Build log

## 2026-12-26

- Made the planner prompt spell out the minimal command format and add elapsed action time to screenshot context. The parser rejects streamed typing with an unfinished quoted payload.

- Routed complete common-app requests through the native launcher before cloud planning. Added command-only corrections for app names reproduced with the installed Phonon Nano worker.
- Verified held-voice app aliases and duplicate rejection with the macOS Swift suite. Replayed the observed transcripts through the Python session tests.
- Published the experimental Phonon-2 MLX command adapter on Hugging Face. Held-out synthetic exact matches were 120/128 for desktop commands and 64/96 for app commands. The app continues to use Phonon Nano by default.
