# Models and plans

| What you have | Setting | What you need |
|---|---|---|
| ChatGPT Plus, $20 a month | `codex:` | [Codex CLI](https://developers.openai.com/codex/cli/), then sign in to ChatGPT from the app (stored in isolated `~/.skydrift/codex-home`, shows live quota) |
| Claude Max, Ultra, or Team | `anthropic:claude-opus-5-5` | An [API key](https://platform.claude.com/settings/keys). These plans include [monthly API credits](https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers) |
| Claude Pro or Max | [Your own agent](#your-own-agent) | [Claude Code](https://claude.com/claude-code) |
| Google Antigravity | [Your own agent](#your-own-agent) | The [Antigravity CLI](https://antigravity.google/docs/mcp) |
| DeepSeek Flash | `deepseek:` | `DEEPSEEK_API_KEY` |
| Google Gemini | `gemini:<model>` | `GEMINI_API_KEY` |
| Gemini Live: continuous voice and screen | `gemini-live:gemini-4-live` | `GEMINI_API_KEY` |
| OpenRouter | `openrouter:<model>` | `OPENROUTER_API_KEY` |
| Vercel AI Gateway | `vercel-ai-gateway:deepseek/deepseek-v4.1-flash` | `AI_GATEWAY_API_KEY` |
| OpenAI API | `openai:<model>` | `OPENAI_API_KEY` |
| Anthropic API | `anthropic:<model>` | `ANTHROPIC_API_KEY` |
| Optional Ollama planner (CLI) | `ollama:qwen3-vl:2b` | [Ollama](https://ollama.com/) and `ollama pull qwen3-vl:2b` |

The planner must accept images. LM Studio, vLLM, and any OpenAI-compatible server also work, with `lmstudio:`, `vllm:`, and `openai-compatible:`. To try a setting from the terminal without sending any input:

```bash
.venv/bin/skydrift run --provider ollama:qwen3-vl:2b --decider local --text "open Safari"
```

## Your own agent

Claude Code, Codex, and Antigravity can each use OpenSkyDiver as a tool over MCP (the Model Context Protocol, a standard way to give an agent tools). The agent plans on your plan, and OpenSkyDiver sees the screen and acts. You stay signed in to the agent, and OpenSkyDiver never sees that login.

`make app` installs the `skydrift` command inside this folder, so give the agent the full path. Run the line for your agent from this folder, or copy it from **Settings > Model**:

```bash
claude mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
codex mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
agy mcp add skydrift "$PWD/.venv/bin/skydrift" mcp
```

On its own, the MCP server only plans: it stays in dry run and sends no input. When `OpenSkyDiver.app` is running, `skydrift mcp` automatically finds the app's active local control socket (`~/.skydrift/control-active.sock`) even when the app uses a random port, and the app's mode, safety gate, and confirmations still apply. A task runs in the app's current mode unless the call names another one. If you run a brain manually on a fixed port, pass `-e SKYDRIFT_PORT=<port>`.

## Why there is no "sign in with Claude" or "sign in with Google" button

Anthropic and Google don't allow another app to run on a personal Claude or Antigravity login, and Google has suspended accounts for it. With the commands above, the vendor's own program uses your login, and OpenSkyDiver is only a tool it calls.

To use Claude or Gemini inside the app, add an API key in **Settings > Model**.

## Gateway prompt caching

The Gateway adapter requests automatic prompt caching and reports cache-read input tokens when the chosen provider supplies that field. Static command instructions are the reusable prefix. The current task and screenshots follow it. Each planner turn is a separate API request. A Token Pass key may route to a provider without cache hits, and the app does not treat an omitted usage field as a cache miss.

## Planner startup and prompt context

The macOS app recognizes speech and checks readiness locally. A finalized request that matches a built-in action, like “Open Calculator,” runs on the Mac through the normal safety checks. Exact Accessibility targets can also stay local. Open-ended requests and unresolved targets go directly to the connected cloud planner, which requires setup and consent before it receives a request or screen context.

Every planner request starts with the stable command rules, then adds the current task, the newest screenshot and bounded recent history. The current request and fresh feedback, including requested page text, keep their full content. Ollama can reuse its loaded runner's prompt prefix. OpenAI receives the stable rules in a leading developer message, Claude marks the system rules with an ephemeral cache breakpoint, and Vercel keeps its gateway caching option. Cache reads depend on provider limits and the supplied prefix. Inspect reported cache-read tokens in the task timing log when the provider returns them.
