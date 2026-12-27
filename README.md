# OpenSkyDiver

<img src="docs/assets/openskydiver.png" alt="OpenSkyDiver app icon" width="96" height="96">

**Control your Mac with your voice.**

Ask OpenSkyDiver to open an app, find a control, or mark where to click. On Apple Silicon, the local voice and screen models can prepare supported actions while you speak. General and multi-step requests require a verified cloud planner and your consent.

## Set up with a coding agent

Paste this prompt into Codex, Claude Code, or another coding agent with Terminal access on your Mac. Voice setup requires Apple silicon and macOS 15 or later.

```text
Set up https://github.com/jakemoshel/openskydiver on my Mac.
Follow AGENTS.md to build from source, install Parakeet with
scripts/setup-local-ai.sh --voice-only, and launch the app.
Verify voice input and guide me through permissions and sign-in.
Keep all changes local.
```

You approve macOS permissions and sign in to your planner yourself. The agent can handle the build and setup without an Apple Developer account.

[Install, update, or roll back](docs/install-update.md) · [Set up local models](docs/decision-models.md#local-speech-and-timing) · [Preview releases](https://github.com/jakemoshel/openskydiver/releases)

## Things to say

| Say this | What happens |
|---|---|
| "Open arXiv and search for papers on always-on agents" | The results page opens, with no model call |
| "Open the first paper" | It opens as a web page, which loads faster than the PDF |
| "Split the window and open Excalidraw" | The paper stays on the left, and the canvas opens on the right |
| "Circle the black box" | It marks the dark rectangle on the current display |
| "Draw an arrow from Search to Filters" | It draws a curved arrow between the visible controls |
| "Show my pull requests in vLLM" | Your own pull requests open on GitHub |
| "Tweet that I am talking to my Mac" | The post is filled in and waits for you |
| "How do I export this as a PDF?" | It points at the right button on your screen |

## Manual installation from source

For manual setup, use an Apple silicon Mac with macOS 14+, Apple’s Command Line Tools, Git, and uv. Parakeet MLX requires macOS 15 or later. Clone into a local development directory outside file-sync folders.

```bash
git clone https://github.com/jakemoshel/openskydiver.git
cd openskydiver
make app
scripts/setup-local-ai.sh --voice-only
open app/build/OpenSkyDiver.app
```

The source build is locally signed or ad hoc signed. It is not notarized. An agent can build and launch it, but you grant Microphone, Screen Recording, and Accessibility in System Settings. Follow macOS's approval flow if it blocks the first launch. Enter any provider key in OpenSkyDiver's Model settings.

For Parakeet v3 (8-bit MLX) and the Local Gate Model, run `scripts/setup-local-ai.sh` and then `scripts/run-local-ai.sh`. See [local model setup](docs/decision-models.md#local-speech-and-timing). Model weights are downloaded separately under their publishers' terms.

### First run

1. Choose **Allow** beside each feature you want. Accessibility enables clicks and typing. Screen Recording enables visual guidance. Microphone is optional for speaking. Approve each request in macOS and reopen the app if asked.
2. Check that Parakeet is ready if you want to speak. Choose a cloud planner in **Settings → Models**, connect your account or key, and review what the provider can receive.
3. Open the menu bar panel and type **Open Calculator**. Try **Circle the black box** with a dark rectangle visible. Press **Esc twice** to stop an active task.

Use **Permissions…** in the app menu to revisit setup. If access is missing, check **Settings → System** and run `make doctor`. [Agent instructions and troubleshooting](AGENTS.md)

To build the installer yourself, run `make dmg` (it needs uv). It writes `app/build/OpenSkyDiver.dmg`, which carries its own Python.

## How it works

```mermaid
flowchart LR
    A["Speech or typed request"] --> B["Local routing"]
    B --> C["Exact single command"]
    B --> V["Type exact words from a say request"]
    V --> S["Ask before sending the draft"]
    S --> I
    B --> G["Resolve a screen control"]
    B --> H["Consented cloud planner for general and multi-step requests"]
    C --> I["Native safety gate"]
    G --> I
    H --> I
    I --> J["Mac executes the verified command"]
```

Parakeet transcribes speech locally and Engine checks readiness on supported partial requests. In a focused text field, “say …” types your words locally and asks “Should I send it?” A yes only presses Return in a supported chat app when the same field still contains that exact draft. A no leaves the draft in place. Exact shortcuts use native commands. Hold to Talk can switch to a uniquely named installed app as soon as the spoken command stabilizes. Nano can rank Accessibility labels.

For screen-based cloud planning, choose **Whole screen**. The brain sends the submitted text or finalized transcript and a screenshot of the active display for that request. [Cloud planner setup](docs/cloud-planner.md)

## Speed

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-dark.svg">
  <img src="docs/assets/speed-light.svg" alt="Measured on an Apple M4: a shortcut takes 7.6 ms, speech to text 38 ms, the local model 54 ms, and ChatGPT looking at the screen and clicking 2.9 seconds." width="100%">
</picture>

The pause that tells OpenSkyDiver you have finished talking adds about 0.66 seconds. [How each number was measured, with raw samples](docs/latency.md).

### Voice previews

In **Settings → Voice**, turn off **Show Voice tab when idle** to hide Start between sessions. Use the menu bar or your shortcut to start listening. Stop remains visible while listening.

Parakeet v3 (8-bit MLX) transcribes speech locally. In **Hands-free**, a pause submits the request. In **Hold to talk**, releasing the shortcut submits it. With the local timing gate configured, supported actions can prepare during **Hold to talk**.

## Run offline

Exact single commands, literal dictation, and Accessibility targeting can run offline. Set up local speech and timing using the [local model guide](docs/decision-models.md#local-speech-and-timing).

## Use the plan you have

| You have | How it connects |
|---|---|
| ChatGPT Plus or Pro | Sign in from the app. It uses your plan through the Codex CLI |
| Claude Pro or Max | Claude Code uses OpenSkyDiver as its tool. One command |
| Claude Max, Ultra, or Team | Your monthly API credits, with an API key |
| Google Antigravity | The Antigravity CLI uses Skydrift as its tool. One command |
| An API key | OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, or Vercel AI Gateway |

To connect your own agent, run its line from this folder:

```bash
claude mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
codex mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
agy mcp add skydrift "$PWD/.venv/bin/skydrift" mcp
```

The reference setup uses DeepSeek V4.1 Flash (`deepseek/deepseek-v4.1-flash`) through Vercel AI Gateway with local Parakeet MLX speech. In a browser, try “switch to tab three”, “go to the first tab”, “focus the URL bar”, “refresh this tab”, “find on this page” or “open a new window”. You can also say “scroll one page up”, “go to the bottom of this page”, or “restore the last closed tab”. These use local shortcuts. Numbered shortcuts cover positions 1 through 8 because Cmd-9 can mean the last tab.

For Vercel AI Gateway, choose it in **Settings → Models** and enter your Gateway API key there. The CLI reads `AI_GATEWAY_API_KEY` from the environment. Token Pass users can choose a vision model from their available list.

Keep the app open, and ask your agent to use the `skydrift` tools. [Every model and setting](docs/models.md).

Open **Settings → Model Logs** to see recent calls, filter by **Local** or **Cloud**, and check latency and token counts. The records stay on this Mac.

## You stay in control

- <kbd>Esc</kbd> twice stops everything, and so does moving your mouse in Drive mode.
- It asks before it sends, posts, buys, or deletes something. You can turn the questions off in Settings.
- It refuses `sudo`, `rm -rf`, and scripts piped into a shell.
- Keep passwords and private content off screen while using visual guidance.
- With a cloud model, screenshots and the text of a page you ask about go to the provider you pick. With a local model they stay on your Mac.

[All the safety rules, and what leaves your Mac](docs/safety.md).

## Status

Report bugs in [OpenSkyDiver issues](https://github.com/jakemoshel/openskydiver/issues). Include your macOS version, build and a minimal reproduction. Remove private text, screenshots, tokens and paths. Use [private reporting](SECURITY.md) for vulnerabilities.

To contribute, read [CONTRIBUTING.md](CONTRIBUTING.md) and run `make test`. More detail is in [decision models](docs/decision-models.md) and [latency](docs/latency.md).

## License

[MIT](LICENSE). Notices for third-party code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). OpenSkyDiver is an independent project and is not affiliated with OpenAI.

<p align="center"><b>If you like the repo, <a href="https://github.com/jakemoshel/openskydiver">give it a star ⭐</a></b><br>It helps other people find it.</p>
