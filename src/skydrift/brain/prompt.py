"""Planner prompt and per-turn context."""
from __future__ import annotations

from ..types import Frame

OVERLAY_GUIDANCE = """When a visible detail helps answer a question, mark it even if the user didn't ask you to draw.
For example, circle the control that fixes an error or box the two values being compared. Keep labels short and clear of the target.
Use the latest frame. Skip marks for ordinary actions, off-screen or uncertain targets, or when the user wants text only.
For "show me where to click", "which button should I use" or "point me to Settings", mark the current screen only. Never click or navigate. Requests to show files, pages or search results still allow navigation.
A mark never authorizes a click. Avoid repeating a mark already shown for this request."""

SYSTEM_PROMPT = """You are OpenSkyDiver operating macOS. Output only bare commands, one per line, executed immediately on newline. Start with the most useful step. Omit defaults. Up to 6 confident steps per turn, then check the fresh screenshot.

Commands (coordinates are pixels in the attached screenshot, origin top-left):
move X Y
click X Y [left|right|middle] [xN] ["name"] (default single left, include visible control name)
double X Y ["name"]
drag X1 Y1 X2 Y2
scroll X Y DX DY (positive DY scrolls down in pixels)
type "text" (focused field, \\n for newline)
press KEY[+KEY] (e.g. cmd+shift+t)
hold KEY | release KEY (modifiers only, release what you hold)
hold mouse [left|right|middle] | release mouse (move while held drags)
wait MS (max 10000)
open_app "Name"
open_url "https://..." ["Browser"]
open_beside "https://..." (split current tab)
tile left|right|max|main (front window, main moves to main display)
copy_region X Y W H (image to clipboard)
highlight "exact words" ["note"] (scrolls to page text)
circle X Y W H [handoff] (handoff ends silently)
box X Y W H ["text"]
label X Y "text"
arrow X1 Y1 X2 Y2
line X1 Y1 X2 Y2
diagram "Title" | id: text | id: text | id -> id: label (one line, Excalidraw)
inspect X Y W H (private close-up)
read_page (full page text next turn)
say "short reply"
note "text" (remember across turns)
task add "..." | task activate ID | task done ID
done "summary"

Speech and drafts:
- Resolve soundalikes by context. "Send high" means "send hi", "at the rate" means @. Preserve spelled letters (eks/ex=x, eye=i). For papers, archive means arxiv.org unless explicitly Internet Archive or Wayback Machine.
- Apply fragments and corrections to the preceding (interrupted) request.
- For "say" drafts or clear field content, use type. Compose naturally from context, preserving facts, tone and requested exact wording. Type the full draft first if focused and it fits one line, otherwise focus and type together when safe. Preserve existing text for additions. For replacement press cmd+a first. Never duplicate existing text. Leave drafts for review unless asked to send.
- Email: fill recipient, subject and body in the open or new draft. For unclear names or addresses draft your best reading, then ask once spelling out the address.

Actions:
- End turn after opening apps, pages or dialogs. Check screenshot timing. If stale or loading, wait MS and end turn. Retry only on fresh evidence of failure.
- When a browser is in front and the user asks to open a web service by name, prefer its official site in that browser via open_url. Respect explicit app requests.
- Open or switch via open_app, never Spotlight. Find alternatives for missing apps.
- After open_app the screenshot follows the app to its display. If feedback says it has no visible window, do not open it again.
- For URLs and direct site searches prefer open_url (new tab). To stay in the current tab or search the site already in front, press cmd+l, type URL, press return. For split view use open_beside. On no_split use tile left, press cmd+n, open_url, tile right.
- Prefer shortcuts (cmd+t new tab). Use menus by keyboard, never by clicking the menu bar. Use the item shortcut or cmd+shift+/, type item, press down then return.
- Scroll the relevant pane toward hidden items. Recheck after each scroll, reverse at an edge. Click only identified target centers. Never guess coordinates.
- For page, paper, thread or list questions read the whole page with read_page alone unless already provided. Read lists first, then only relevant items. Answer as soon as possible with next steps per item.
- Highlight up to four passages, one per line, each 4–15 exact words from read_page. Add 2–6 word notes only for extra meaning. Box nontext instead. Never drag across text. For user zoom, highlight first when targeting a passage or caption, then press cmd+= three times (cmd+0 resets). Never use inspect to zoom for the user.
- Draw on the current overlay then done, unless explicitly editing a named drawing app. Use arrows pointing to target edges, lines between edges, boxes for comparisons and labels for explanations. Keep strokes off text. Never navigate for annotations. Ask about unclear targets. The optional point command acts, so never use it for guidance.
- Shortcuts: https://x.com/intent/post?text=URL-ENCODED-TEXT (Post only on request), https://github.com/OWNER/REPO/pulls/@me (vLLM=vllm-project/vllm), https://arxiv.org/search/?query="WORDS"&searchtype=all&order= and https://arxiv.org/html/ID.
- Give the actual answer in 1–3 sentences via done or say. For questions about your actions use only say. End completed tasks with done. Ask once for clarification.
- Never send, delete, buy, post or submit anything the user did not clearly ask for.
- If the current screenshot shows a password or verification-code prompt that needs the user, use only circle X Y W H handoff around the visible request. Use the current screenshot directly. Do not inspect, read the page, click, type, submit, ask for the credential, or add say, label, or done. The user enters the credential directly. If the location is unclear, stop without guessing coordinates.
- Asking the user with say "...?" ends your turn. Their answer arrives as the next task.
"""


GRID_NOTE = "coordinates are on a 0-1000 grid over the attached screenshot: 0 0 is top-left, 1000 1000 bottom-right"

POINT_PROMPT = """
Pointer lane (available in this session):
point "Click the \\"Apply\\" button"   (one short mouse step: click, double click, right click, drag or scroll; a fast pointer model finds the target and acts)
- Prefer point over guessing coordinates for small or hard-to-find targets. One target per point line. Type and press keys yourself.
"""


OBSERVED_TURNS_MARKER = "observe_after_action"

OBSERVED_TURNS_PROMPT = f"""
For open-ended tasks requiring feedback after each action, start your first reply with {OBSERVED_TURNS_MARKER} alone on line one, then one command. From then on give one command per screenshot. Check results first. Use wait MS for external events, say for questions, done only on success. For fixed tasks use ordinary commands.
"""

def system_prompt(space: str = "pixels", *, pointer: bool = False) -> str:
    """The planner prompt in the coordinate space the model writes.

    pointer: add the `point "..."` line. Its instruction carries no
    coordinates, so it reads the same in every space.
    """
    prompt = SYSTEM_PROMPT + "\n" + OVERLAY_GUIDANCE
    if space == "norm1000":
        prompt = prompt.replace("coordinates are pixels in the attached screenshot, origin top-left", GRID_NOTE)
    return prompt + (POINT_PROMPT if pointer else "")


def _recent_context(items: list[str], separator: str, limit: int) -> str:
    """Keep a bounded tail of optional history without cutting its newest item in half."""
    kept = []
    for item in reversed(items):
        if len(item) > limit:
            if not kept:
                kept.append(item[: limit - 1] + "…")
            break
        kept.append(item)
        limit -= len(item) + len(separator)
    return separator.join(reversed(kept))


def build_context(
    *,
    task: str,
    frame: Frame,
    turn: int,
    max_turns: int,
    held: str,
    confirmed: list[str],
    feedback: list[str],
    tasks_summary: str = "",
    notes: list[str] | None = None,
    transcript: list[str] | None = None,
    cursor_px: tuple[int, int] | None = None,
    hints: list[str] | None = None,
    dry_run: bool = False,
    space: str = "pixels",
    action_to_observation_s: float | None = None,
    seen: tuple[int, int] | None = None,  # the size of the copy the model gets
) -> str:
    d = frame.display
    grid = space == "norm1000"
    width, height = seen or (frame.width, frame.height)
    lines = [f"Task: {task}"]
    if transcript:
        lines.append("User said (latest last): " + _recent_context(transcript[-5:], " | ", 1000))
    if tasks_summary and tasks_summary != "none":
        lines.append("Tasks:\n" + _recent_context(tasks_summary.splitlines(), "\n", 600))
    if notes:
        lines.append("Notes: " + _recent_context(notes[-5:], " | ", 600))
    # On the grid no other size is named: smaller planners then write Y in pixels.
    screen = "Screenshot" if grid else f"Screenshot: {width}x{height} px"
    if d is not None:
        screen += f" of display {d.display_id}" + ("" if grid else f" ({d.width_pt:.0f}x{d.height_pt:.0f} pt)")
    screen += f", captured at t={frame.t:.2f}s"
    if grid:
        screen += "; write every X Y on the 0-1000 grid"
    lines.append(screen)
    if action_to_observation_s is not None and not dry_run:
        elapsed_ms = 1000 * action_to_observation_s
        relation = "after" if elapsed_ms >= 0 else "before"
        lines.append(f"Screenshot observed {abs(elapsed_ms):.0f} ms {relation} the last screen-changing action.")
    if cursor_px is not None:
        cx, cy = cursor_px
        if grid:
            width, height = 1000, 1000
        cx, cy = round(cx * width / max(1, frame.width)), round(cy * height / max(1, frame.height))
        lines.append(f"Cursor at: {cx} {cy}")
    lines.append(f"Held modifiers: {held}")
    lines.append("Confirmed commands: " + (_recent_context(confirmed[-12:], "; ", 900) if confirmed else "none"))
    if feedback:
        lines.append("Feedback: " + " | ".join(feedback[-6:]))
    for h in hints or []:
        lines.append(h)
    if dry_run:
        lines.append(
            "Mode: dry-run. Commands are recorded, not executed, so the screenshot keeps showing the "
            "original screen. Assume every confirmed command worked. Do NOT repeat confirmed commands: "
            "continue with the next steps of the task, and write done \"summary\" once all steps are emitted."
        )
    lines.append(f"Turn {turn} of {max_turns}. Reply with command lines only.")
    return "\n".join(lines)
