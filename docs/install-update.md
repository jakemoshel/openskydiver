# Install or update OpenSkyDiver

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

OpenSkyDiver runs on Apple Silicon with macOS 14 or newer. Choose **Check for Updates…** in the menu bar popover, the app menu, or Settings. You can also check the [public releases](https://github.com/jakemoshel/openskydiver/releases) or use **Watch → Custom → Releases** on GitHub for notifications. For an older release, use the app and disk image filenames listed on that release page.

## Build locally

This path needs Git, Apple's developer tools with Swift 6, and [uv](https://docs.astral.sh/uv/) or Python 3.11 or newer. Run `xcode-select --install` if you need Apple's Command Line Tools. Use an up-to-date Xcode toolchain if the available tools lack Swift 6. Use a local checkout in a stable location, preferably with a short path and no spaces.

```sh
git clone https://github.com/jakemoshel/openskydiver.git
cd openskydiver
make app
codesign --verify --deep --strict app/build/OpenSkyDiver.app
# Optional voice input requires uv and macOS 15 or later.
scripts/setup-local-ai.sh --voice-only
open app/build/OpenSkyDiver.app
```

This builds and signs the app on your Mac. It needs no Apple Developer account. The first build can ask to create a local signing certificate in your login keychain. The app uses the checkout's Python environment, so keep the repository and its environment in place. Only install from one checkout at a time. `make app` registers the checkout's Python service after a successful build.

To **update a source install**, quit OpenSkyDiver once your current task finishes. Confirm `git status --short` is empty or save your local work on a branch. Download the release tags, switch to the new tag named on Releases, and run `make app` again. On the first update from OpenSkyDrive to OpenSkyDiver, open the newly named bundle. On later updates, open the same bundle path and keep the same signing identity so macOS can reuse existing grants. To go back, select your previous tag and rebuild.

```sh
git fetch origin --tags
git tag --list 'v*' --sort=-version:refname
```

If you use local Parakeet speech recognition, run `scripts/setup-local-ai.sh --voice-only` from the updated checkout before reopening the app. This refreshes the separate speech worker in Application Support, including its MLX memory cache limit. Rebuilding the app alone leaves that worker unchanged.

## Update from the menu bar

OpenSkyDiver checks at 5 PM local time while the app is running and your Mac is awake. It only opens the update dialog when a newer version is available. Missed checks wait until the next day. Use **Check for Updates…** any time.

If a newer version is available, choose **Update** to install and relaunch or **Later** to keep working. Source builds fast-forward a clean main branch to the upstream commit and run `make app` in the registered checkout. Save changes first. If you use a fork or another branch, update manually.

For a disk image install, the app checks GitHub for a newer release. The app downloads the release's disk image, checks it against the published SHA-256 file and the app's code signature, replaces itself and reopens. If OpenSkyDiver is busy, it asks before stopping. The preview is ad hoc signed, so macOS may ask you to grant permissions again.

The previous app is kept at `~/Library/Application Support/Skydrift/previous-version/OpenSkyDiver.previous`. To go back, quit, copy it to Applications and rename it to `OpenSkyDiver.app`. The update needs permission to write to the folder that holds the app. If it fails, use the steps below.

## Install or update from a disk image

1. On the [official Releases page](https://github.com/jakemoshel/openskydiver/releases), open the preview you want. Download both `OpenSkyDiver.dmg` and `OpenSkyDiver.dmg.sha256` into the same folder. Keep the original filenames.
2. In Terminal, change to that folder and run `shasum -a 256 -c OpenSkyDiver.dmg.sha256`. Continue if it says `OpenSkyDiver.dmg: OK`. If the files differ, download both again from the same release.
3. Finish any running task and quit OpenSkyDiver. Open the image, then drag OpenSkyDiver to Applications. Finder offers to replace an existing copy with the same name. When upgrading from OpenSkyDrive, both app names can appear in Applications. Use the OpenSkyDiver copy and keep the old app available for rollback.
4. The preview is ad hoc signed and unnotarized. If macOS shows an unidentified developer or verification warning, you can choose Apple's **System Settings → Privacy & Security → Open Anyway** for that app after attempting to launch it, if your Mac offers the option and you trust the download. Leave Gatekeeper enabled. If **Open Anyway** is unavailable, use the source build or contact your managed Mac administrator. Stop if macOS reports damage or malware. [Apple's guide to opening downloaded apps](https://support.apple.com/en-us/102445)
5. Review permissions in **Permissions…** if prompted. An update can need another approval, especially when switching between a locally signed source build and the downloaded image.

The image includes the Python service. Optional MLX decisions download separately through the [local model guide](local-mlx.md). An app bundle replacement leaves your existing settings and model caches in place. To roll back, quit and repeat the disk image steps with the previous release. Keep the last working image until the update is verified.

## If setup fails

- For a build error, include your macOS and Swift versions and the failing step. Run `make doctor` from a source checkout to check the local setup.
- If the app launches but cannot see or control the screen, check the grants for the actual copy of the app you opened. Some macOS permission changes require a relaunch.
- If the disk image opens but the app cannot connect to its Python service, report whether you used the disk image or a source build and include the app version and a short, redacted error.

Use [GitHub Issues](https://github.com/jakemoshel/openskydiver/issues) for install or update bugs and [CONTRIBUTING.md](../CONTRIBUTING.md) to send fixes.
