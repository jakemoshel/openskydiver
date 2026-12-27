# Set up OpenSkyDiver for a Mac user

OpenSkyDiver is a menu bar app for voice control and on-screen guidance. Swift handles permissions, speech, screen capture, Accessibility and overlays. The Python service handles planning, routing and safety checks. Some internal names still use Skydrift.

## Reference Mac configuration

Parakeet v3 (8-bit MLX) handles speech on the Mac. The local timing gate checks readiness. The configured cloud planner is DeepSeek V4.1 Flash through Vercel AI Gateway (`vercel-ai-gateway:deepseek/deepseek-v4.1-flash`). Verify the running worker and provider before diagnosing latency. Preserve each installation’s consent and model choices.

## Shipping changes for Jake

Ship authorized, verified changes directly to `jakemoshel/openskydiver` on `main` by default. Use a local branch or worktree when it helps isolate the work. Before pushing, fetch upstream `main`, review the diff, run the relevant checks, and confirm the push will fast-forward. Push with `git push origin HEAD:main` after verifying that `origin` points to the upstream repository. Confirm the remote commit and check CI. If GitHub blocks the push, report the rule and keep the verified commit available. Open a pull request for Jake only when he asks for one. Outside contributors should follow the pull request process in [CONTRIBUTING.md](CONTRIBUTING.md).

## Required local update after code changes

After changing the app, its Python brain, or runtime configuration, rebuild and update the OpenSkyDiver copy Jake actually uses on this Mac before handing back. This applies to local working-tree changes and merged changes. A passing test, a source-only patch, or a staged preview does not satisfy this requirement.

1. Identify the active bundle, its signing identity, and the registered brain. Preserve the previous bundle for rollback and keep existing settings and permissions.
2. Finish any active task, quit the app normally, install the verified replacement at its existing path, and reopen that copy. For a source install, register the updated brain. For a bundled install, update its embedded brain too.
3. Verify the installed signature, the running bundle path, the connected brain and the changed behavior. In the handoff, state what was installed and verified. If an active task, system permission prompt, signing issue or other concrete blocker prevents completion, identify the exact remaining step and why.

## 1. Check the Mac and the checkout

Run these in the repo root. If you still need the source, clone https://github.com/jakemoshel/openskydiver.git into a stable, space-free local path outside synced folders. Do not replace a working checkout.

```sh
uname -m
sw_vers -productVersion
xcode-select -p
swift --version
git status --short
command -v uv || python3 --version
```

Use Apple Silicon, macOS 14 or newer, Swift 6, Git and either uv or Python 3.11+. If developer tools are missing, run `xcode-select --install` and let the user finish Apple's installer. Use uv for the optional MLX profile.

Check whether OpenSkyDiver is already running and whether `~/Library/Application Support/Skydrift/brain.json` exists. Both `make app` and `make brain-only` register the current checkout in that file. If it points elsewhere, preserve the working install and confirm which checkout should own the service before switching it. For an isolated build use `SKYDRIFT_SIGN_ID=- app/scripts/bundle.sh` from the root. That builds only the app. It leaves the service registration alone.

## 2. Build and launch

```sh
make app
codesign --verify --deep --strict app/build/OpenSkyDiver.app
.venv/bin/python -m skydrift.cli --version
open app/build/OpenSkyDiver.app
```

The first source build may ask for a local signing certificate. The user handles Keychain prompts. Keep the checkout and its virtual environment in place. The source build needs them on the next launch. Never disable Gatekeeper, reset privacy grants, or grant access through automation.

## 3. Hand the permission prompts to the user

Explain one permission at a time. On the first setup screen, choose **Allow** for the features the user wants. The user must approve the prompts in macOS.

| Permission | What it enables | If declined |
| --- | --- | --- |
| Accessibility | Find controls, click, scroll and type | Desktop actions are limited |
| Screen Recording | Read screen content and place visual guidance | Screenshot-based guidance is limited |
| Microphone | Speak requests | Type in the menu bar panel instead |

If a prompt was dismissed, use **Open Settings** beside that permission. In System Settings → Privacy & Security, enable the exact app that was launched. If missing, reveal the bundle with **Show in Finder** and add it where macOS offers a plus button. Follow the macOS relaunch prompt. Recheck **Permissions…** from the app menu. Do not quit an active task without the user's consent.

Download speech recognition if voice is wanted. On the second screen, choose a cloud planner, connect an account or key, and confirm the disclosure. The planner must be ready to finish setup. Credentials belong in the app’s private connection flow.

## 4. Verify a first task

Run `make doctor` locally. The terminal's grants may differ from the app's grants. Check the app's own permission rows. With the user's consent, try typing “Open Calculator” in the menu bar panel, then “Circle the black box” with a clear target visible. Confirm the mark appears without clicking it. Esc twice stops an active task. Check Settings → Model Logs for the route and duration. Do not paste private screen data or transcripts in issues.

Optional accelerated decisions are described in [local MLX setup](docs/local-mlx.md). Ask before large downloads. Start whichever optional servers you configured before the app and verify their health responses. These models handle bounded local actions. General and multi-step requests require a consented cloud planner.

## 5. Troubleshoot and hand back

- If the service fails after a move, rebuild from the intended checkout and verify the registered root and Python executable.
- If ports 8000 or 8001 are occupied, identify their owners. Reuse compatible servers or coordinate with the user. Do not kill unrelated listeners.
- If test fixture scripts report “No such file or directory”, check for spaces in the Python shebang. Run the tests from a short local path.
- Report the app path, verification results, outstanding user prompts, optional downloads and how to stop anything you started.

## Update or roll back

Follow [Install or update OpenSkyDiver](docs/install-update.md) for the user’s install type. Verify the app version and signature after the update. Keep the previous release available until the new copy runs.

## Development checks

For code changes, follow [How to Contribute](coding-agents.md).

Run `make test-python` and `app/scripts/test.sh`. Follow [DESIGN.md](DESIGN.md) and keep JSON Render output inside the existing TypeScript catalog. Keep routing and timing in the established task and action entry points. For early execution, verify wait and ready decisions, cancellation, stale-frame rejection and no duplicate drawing on the final transcript. Preserve safety checks. Keep model weights, user settings, captures, keys and transcripts out of Git.

## Language boundaries

- The JSON Render overlay uses TypeScript. Keep model output constrained to its existing catalog.
- Swift owns the macOS capture, Accessibility, shortcuts, and overlay windows. Python owns the model workers and task routing. Keep these boundaries when improving the UI or latency. Consider Rust only for an isolated bottleneck after profiling identifies it.
