# Security

OpenSkyDiver can see your screen and control your mouse and keyboard. Treat it like any tool with those powers.

## Reporting a vulnerability

Report privately: [open a private security advisory](https://github.com/jakemoshel/openskydiver/security/advisories/new) on this repository. Do not open a public issue for vulnerabilities.

## What the project does to protect you

- **The app acts by default.** OpenSkyDiver.app starts in Drive mode, which uses your real pointer and keyboard. Background mode works inside one app you pick. The terminal command is different: `skydrift run` is a dry run and injects nothing unless you pass `--live`.
- **Safety gate.** Every command from every source (shortcuts, dictation, the planner, a live session, or MCP) passes one gate before it runs. It asks you before a click on a control it knows is named "Delete", "Send", "Buy", or similar, and before quitting, closing, pasting, dragging, pressing Return outside a search field, or typing into a terminal or System Settings. It refuses text such as `sudo` and `rm -rf`. A decision model can make a verdict stricter, never looser.
- **No answer means no.** In the app, a confirmation expires after 10 seconds and the command does not run. Approving one takes a click.
- **Kill switch.** Esc twice within 1 s stops everything and releases held keys. In Drive mode, moving the mouse or typing also stops the current action, and a request that was still being worked out does not start afterwards. `--live` in the terminal refuses to start if the listen-only input tap cannot be installed.
- **No remote telemetry.** Timing logs are local JSONL files under `runs/`. The terminal command writes them; the app's brain does so only when `log_sessions` is on. Nothing is sent anywhere except to the model and decision providers you configure, and the update check.
- **Updates.** While running, the app checks daily at 5 PM local time and whenever you choose Check for Updates. Source builds check the upstream main commit. Only choosing Update fetches and builds it locally. A disk image install checks GitHub releases. It installs one only when you choose to, after checking the download against the release's SHA-256 file. The checksum comes from the same release, so it catches a damaged download, not a tampered release. The preview is not notarized.
- **No keys in files.** The app keeps API keys in your login Keychain. The terminal command reads them from environment variables at call time. Config files only name the variable. Logs record variable names, never values. Provider error messages are reduced to the error text.
- **Local connections only.** The app starts its brain on `127.0.0.1` with a new random token at every launch. MCP uses a socket that only your macOS user can open.
- **Pinned dependencies.** Exact versions in `pyproject.toml`.

## What you should know

- The gate reads control names from macOS accessibility data. In an app that provides none, it cannot see that a planner's click lands on "Delete". The decision model then judges the risk, and the default model and the built-in rules only see the task and the command. Watch those tasks, or use dry run.
- Screenshots of your screen are sent to the planner you choose, and to a cloud decision model if you pick one. Use local models (`ollama:` or `lmstudio:` as the planner, and the default decision model or the built-in rules) if that is not acceptable.
- `runs/*.jsonl` contains the prompts, typed text, and model output. Keep it private.
- In the terminal, exclude apps from capture with `--exclude-app <bundle id>` (for example, a password manager).
- Grant Screen Recording, Accessibility, and Input Monitoring only to OpenSkyDiver.app, or to the terminal you run it from.
