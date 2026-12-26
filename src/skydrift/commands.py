"""Line-command grammar, incremental parser and validation.

One command per line; a line is executed as soon as its newline arrives.

    move X Y            click X Y [left|right|middle] [xN] ["name"]     double X Y ["name"]
    drag X1 Y1 X2 Y2    scroll X Y DX DY                        type "text"
    press KEY[+KEY]     hold KEY | release KEY                  wait MS
    hold mouse [left|right|middle] | release mouse
    inspect X Y W H     say "short spoken reply"                done "summary"
    arrow X1 Y1 X2 Y2 | line X1 Y1 X2 Y2
    box X Y W H ["caption"]       label X Y "text"              copy_region X Y W H
    tile left|right|max|main      open_app "AppName"
    open_url "https://..." ["Browser"]
    task add "..." | task activate ID | task done ID | note "..."
    read_page           (the text of the whole page, for the next turn)
    diagram "Title" | id: text | id -> id: label   (a finished diagram, pasted into Excalidraw)
    point "Click the Apply button"   (hand one mouse step to the pointer lane)

Coordinates are screenshot pixels. The parser is lenient with what models
actually write: bullets, numbering, backticks, code fences, commas between
numbers, `click(10, 20)` and smart quotes are accepted. Prose lines that do
not start with a verb are ignored (kept in `LineParser.prose`).
"""
from __future__ import annotations

import ipaddress
import json
import re
from dataclasses import dataclass, field
from typing import Any, Union
from urllib.parse import urlsplit

from .act.keys import MODIFIERS, normalize_key, parse_combo
from .diagram import parse_diagram

SEGMENT_ANNOTATIONS = {"arrow", "line"}

VERBS = {
    "move", "click", "double", "drag", "scroll", "type", "press", "hold", "release",
    "wait", "inspect", "say", "done", "task", "note", "point",
    "box", "circle", *SEGMENT_ANNOTATIONS, "label", "copy_region", "tile", "open_app", "open_url", "open_beside", "read_page", "diagram", "highlight",
}
VERB_ALIASES = {
    "doubleclick": "double", "double_click": "double", "dblclick": "double",
    "rightclick": "click", "right_click": "click", "mouse_move": "move", "hover": "move",
    "key": "press", "hotkey": "press", "keypress": "press", "sleep": "wait",
    "finish": "done", "write": "type",
}
# Commands that change the outside world (used by safety and timing).
MUTATING = {"click", "double", "drag", "type", "press", "hold", "scroll", "open_url", "open_beside", "diagram"}
POINTER = {"move", "click", "double", "drag", "scroll", "inspect"}
COORDINATE_VERBS = POINTER | SEGMENT_ANNOTATIONS | {"box", "circle", "label", "copy_region"}
STRING_VERBS = {"type", "say", "done", "note", "point"}
TILE_POSITIONS = {"left", "right", "max", "main"}
FORBIDDEN_APP_SUBSTRINGS = ("/", "\\", "://", "..", ";", "|", "$", "`")
MAX_WAIT_MS = 10_000
MAX_TYPE_CHARS = 2_000
MAX_POINT_CHARS = 200
MIN_HIGHLIGHT_CHARS = 4
MAX_APP_NAME_CHARS = 128
MAX_URL_CHARS = 2_048

_HOST_LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$", re.I)
_TLD_RE = re.compile(r"^(?:[a-z]{2,63}|xn--[a-z0-9-]{2,59})$", re.I)


def _valid_hostname(host: str) -> bool:
    if not host or len(host) > 253:
        return False
    if host.lower() == "localhost":
        return True
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        pass
    if "." not in host or ".." in host or host.startswith(".") or host.endswith("."):
        return False
    labels = host.split(".")
    if not all(_HOST_LABEL_RE.fullmatch(lbl) for lbl in labels):
        return False
    return bool(_TLD_RE.fullmatch(labels[-1]))


def validate_url(url: str) -> str | None:
    """Return a clean http:// or https:// URL, or None if unsafe/malformed."""
    if not isinstance(url, str):
        return None
    s = url.strip()
    if not s or len(s) > MAX_URL_CHARS:
        return None
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in s):
        return None
    if '"' in s or "\\" in s:
        return None
    try:
        parsed = urlsplit(s)
        port = parsed.port
    except ValueError:
        return None
    scheme = parsed.scheme.lower()
    if scheme not in {"http", "https"}:
        return None
    if not parsed.netloc or not _valid_hostname(parsed.hostname or ""):
        return None
    if port is not None and not (1 <= port <= 65535):
        return None
    if not s.startswith(scheme + "://"):
        s = scheme + s[len(scheme):]
    return s


def validate_app_name(name: str) -> str | None:
    """Return a clean macOS app name, or None if unsafe/malformed."""
    s = name.strip()
    if not s or len(s) > MAX_APP_NAME_CHARS:
        return None
    if not s.isprintable() or any(ch in "\r\n\t\x00" for ch in s):
        return None
    if s[0] in ".-":
        return None
    if any(bad in s for bad in FORBIDDEN_APP_SUBSTRINGS):
        return None
    return s


@dataclass
class Command:
    verb: str
    args: dict[str, Any]
    raw: str
    index: int = 0
    # The line as the model wrote it, when `raw` was rewritten (coordinates
    # converted from the model's grid). Shown back to that model.
    source: str | None = None
    target_label: str = ""
    role: str = ""
    app: str = ""
    # "window": the client scrolls at the center of the target window and uses
    # X Y only when it finds no window.
    anchor: str = ""
    # True when a bare `press return` follows safe URL/search bar navigation
    # (e.g. `press cmd+l`, `type "youtube.com"`, `press return`).
    navigation_return: bool = False
    # The text the line before a bare `press return` typed; None = no line came before it in this turn.
    typed_before: str | None = None
    # Set by the gate: this Return ran without a question because the user asked for it.
    requested_return: bool = False
    # What the planner calls the control it clicks: click 10 20 "Send".
    said_label: str = ""
    approved: bool = False  # the user said yes to exactly this command
    stroke: bool = False  # set by the gate: a part of a drawing, so a changed canvas does not stop it

    def summary(self) -> str:
        return self.raw

    @property
    def as_written(self) -> str:
        return self.source or self.raw


@dataclass
class Rejected:
    raw: str
    reason: str
    index: int = 0


Parsed = Union[Command, Rejected]

_PREFIX = re.compile(r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?")
_NUM = r"-?\d+(?:\.\d+)?"
_SMART = str.maketrans({"“": '"', "”": '"', "„": '"', "‘": "'", "’": "'"})


def _unquote(text: str) -> str:
    s = text.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        s = s[1:-1]
        out, i = [], 0
        while i < len(s):
            ch = s[i]
            if ch == "\\" and i + 1 < len(s):
                nxt = s[i + 1]
                out.append({"n": "\n", "t": "\t", '"': '"', "'": "'", "\\": "\\"}.get(nxt, "\\" + nxt))
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)
    return s


def _split_open_url_args(rest: str) -> list[tuple[str, bool]] | None:
    """Split 1 or 2 arguments for `open_url "https://..." ["Browser"]`.

    Returns [(value, was_quoted), ...] or None on malformed quoting.
    """
    out: list[tuple[str, bool]] = []
    i, n = 0, len(rest)
    while i < n:
        while i < n and (rest[i].isspace() or rest[i] == ","):
            i += 1
        if i >= n:
            break
        if rest[i] in "\"'":
            quote = rest[i]
            j = i + 1
            buf: list[str] = []
            closed = False
            while j < n:
                ch = rest[j]
                if ch == "\\" and j + 1 < n:
                    nxt = rest[j + 1]
                    buf.append({"n": "\n", "t": "\t", '"': '"', "'": "'", "\\": "\\"}.get(nxt, "\\" + nxt))
                    j += 2
                    continue
                if ch == quote:
                    closed = True
                    j += 1
                    break
                buf.append(ch)
                j += 1
            if not closed:
                return None
            if j < n and not (rest[j].isspace() or rest[j] == ","):
                return None
            out.append(("".join(buf), True))
            i = j
        else:
            j = i
            while j < n and not (rest[j].isspace() or rest[j] == ","):
                if rest[j] in "\"'":
                    return None
                j += 1
            out.append((rest[i:j], False))
            i = j
    return out


def _clean(line: str) -> str:
    s = line.translate(_SMART).strip()
    s = _PREFIX.sub("", s, count=1)
    s = s.rstrip("`").strip()
    # click(10, 20) / click 10,20 -> click 10 20
    s = re.sub(r"^([A-Za-z_]+)\((.*)\)\s*;?$", r"\1 \2", s)
    return s


def _nums(tokens: list[str], n: int) -> list[int] | None:
    if len(tokens) < n:
        return None
    out = []
    for t in tokens[:n]:
        if not re.fullmatch(_NUM, t):
            return None
        value = float(t)
        if not -(2**31) <= value <= 2**31 - 1:
            return None
        out.append(round(value))
    return out


def parse_line(line: str, *, width: int | None = None, height: int | None = None, index: int = 0) -> Parsed | None:
    """Parse one line. Returns None for blank lines and prose."""
    s = _clean(line)
    if not s or s.startswith("#") or s.startswith("//"):
        return None
    m = re.match(r"([A-Za-z_]+)\b(.*)$", s)
    if not m:
        return None
    verb = m.group(1).lower()
    rest = m.group(2).strip()
    verb_raw = verb
    verb = VERB_ALIASES.get(verb, verb)
    if verb not in VERBS:
        return None
    # A capitalised prose sentence like "Move the mouse to..." has no numbers;
    # treat verb lines that clearly aren't commands as prose, not errors.
    raw = s

    def bad(reason: str) -> Rejected:
        return Rejected(raw=raw, reason=reason, index=index)

    def in_bounds(x: int, y: int) -> bool:
        if width is None or height is None:
            return x >= 0 and y >= 0
        return 0 <= x < width and 0 <= y < height

    if verb in STRING_VERBS:
        quoted = len(rest) >= 2 and rest[0] in "\"'" and rest[-1] == rest[0]
        if not quoted and m.group(1)[0].isupper():
            return None  # "Type the query into..." is prose, not a command
        if rest.startswith(":"):
            rest = rest[1:].strip()
        if verb == "type" and rest.startswith(('"', "'")):
            if len(rest) < 2 or rest[-1] != rest[0]:
                return bad("type needs a closing quote")
            before_quote = rest[1:-1]
            trailing_backslashes = len(before_quote) - len(before_quote.rstrip("\\"))
            if trailing_backslashes % 2:
                return bad("type needs a closing quote")
        text = _unquote(rest)
        if verb in {"type"} and not text:
            return bad("type needs text")
        if verb == "type" and len(text) > MAX_TYPE_CHARS:
            return bad(f"type text longer than {MAX_TYPE_CHARS} chars")
        if verb == "point" and not (text.strip() and len(text) <= MAX_POINT_CHARS and text.isprintable()):
            return bad(f"point needs one short instruction (1-{MAX_POINT_CHARS} printable chars)")
        return Command(verb, {"text": text}, raw, index)

    said = ""
    if verb in {"click", "double"} and (named := re.search(r"[\s,]+([\"'])(.{0,200}?)\1$", rest)):
        # The name is for the safety check. The client gets the plain line.
        said, rest = " ".join(named.group(2).split()), rest[: named.start()].strip()
        raw = raw[: raw.rindex(named.group(0))].strip()
    source = s if raw != s else None
    tokens = [t for t in re.split(r"[\s,]+", rest) if t]

    if verb == "diagram":
        if m.group(1)[0].isupper():
            return None
        drawing = parse_diagram(rest)
        return bad(f"diagram {drawing}") if isinstance(drawing, str) else Command("diagram", drawing, raw, index)

    if verb == "read_page":
        return Command("read_page", {}, raw, index) if not tokens else None

    if verb in {"move", "double"}:
        xy = _nums(tokens, 2)
        if xy is None:
            return bad(f"{verb} needs X Y") if tokens and re.match(_NUM, tokens[0]) else None
        if not in_bounds(*xy):
            return bad(f"point {xy[0]},{xy[1]} outside screenshot")
        return Command(verb, {"x": xy[0], "y": xy[1]}, raw, index, source=source, said_label=said)

    if verb == "click":
        xy = _nums(tokens, 2)
        if xy is None:
            return bad("click needs X Y") if tokens and re.match(_NUM, tokens[0]) else None
        if not in_bounds(*xy):
            return bad(f"point {xy[0]},{xy[1]} outside screenshot")
        button = "right" if verb_raw in {"rightclick", "right_click"} else "left"
        count = 1
        for t in tokens[2:]:
            tl = t.lower()
            if tl in {"left", "right", "middle"}:
                button = tl
            elif re.fullmatch(r"x[1-3]", tl):
                count = int(tl[1:])
            else:
                return bad(f"unknown click option {t!r}")
        if not 1 <= count <= 3:
            return bad("click count must be 1-3")
        return Command("click", {"x": xy[0], "y": xy[1], "button": button, "count": count}, raw, index, source=source, said_label=said)

    if verb == "drag":
        v = _nums(tokens, 4)
        if v is None:
            return bad("drag needs X1 Y1 X2 Y2")
        if not (in_bounds(v[0], v[1]) and in_bounds(v[2], v[3])):
            return bad("drag point outside screenshot")
        return Command("drag", {"x1": v[0], "y1": v[1], "x2": v[2], "y2": v[3]}, raw, index)

    if verb in SEGMENT_ANNOTATIONS:
        v = _nums(tokens, 4) if len(tokens) == 4 else None
        if v is None:
            return bad(f"{verb} needs X1 Y1 X2 Y2") if tokens and re.match(_NUM, tokens[0]) else None
        if not (in_bounds(v[0], v[1]) and in_bounds(v[2], v[3])):
            return bad(f"{verb} endpoint outside screenshot")
        if v[:2] == v[2:]:
            return bad(f"{verb} endpoints must differ")
        return Command(verb, dict(zip(("x1", "y1", "x2", "y2"), v)), raw, index)

    if verb == "scroll":
        v = _nums(tokens, 4)
        if v is None:
            return bad("scroll needs X Y DX DY")
        if not in_bounds(v[0], v[1]):
            return bad("scroll point outside screenshot")
        return Command("scroll", {"x": v[0], "y": v[1], "dx": v[2], "dy": v[3]}, raw, index)

    if verb == "inspect":
        v = _nums(tokens, 4)
        if v is None:
            return bad("inspect needs X Y W H")
        if v[2] <= 0 or v[3] <= 0:
            return bad("inspect needs positive W H")
        return Command("inspect", {"x": v[0], "y": v[1], "w": v[2], "h": v[3]}, raw, index)

    if verb == "circle":
        handoff = len(tokens) == 5 and tokens[-1] == "handoff"
        v = _nums(tokens[:4], 4) if len(tokens) == 4 or handoff else None
        if v is None:
            return None if m.group(1)[0].isupper() and not (tokens and re.match(_NUM, tokens[0])) else bad("circle needs X Y W H")
        if v[2] <= 0 or v[3] <= 0:
            return bad("circle needs positive W H")
        if not in_bounds(v[0], v[1]):
            return bad("circle point outside screenshot")
        args = dict(zip(("x", "y", "w", "h"), v))
        if handoff:
            args["handoff"] = True
        return Command(verb, args, raw, index)

    if verb == "box":
        m_box = re.match(
            rf"^\s*({_NUM})[\s,]+({_NUM})[\s,]+({_NUM})[\s,]+({_NUM})(?:[\s,]+(.*))?$",
            rest,
        )
        if m_box is None:
            return bad('box needs X Y W H ["caption"]') if tokens and re.match(_NUM, tokens[0]) else (
                None if m.group(1)[0].isupper() else bad('box needs X Y W H ["caption"]')
            )
        v = _nums([m_box.group(1), m_box.group(2), m_box.group(3), m_box.group(4)], 4)
        if v is None:
            return bad('box needs X Y W H ["caption"]')
        if not in_bounds(v[0], v[1]):
            return bad("box point outside screenshot")
        if v[2] <= 0 or v[3] <= 0:
            return bad("box needs positive W H")
        args: dict[str, Any] = {"x": v[0], "y": v[1], "w": v[2], "h": v[3]}
        tail = (m_box.group(5) or "").strip()
        if tail:
            caption = _unquote(tail)
            if caption:
                args["text"] = caption
        return Command("box", args, raw, index)

    if verb == "label":
        m_lbl = re.match(rf"^\s*({_NUM})[\s,]+({_NUM})[\s,]+(.+)$", rest)
        if m_lbl is None:
            return bad('label needs X Y "text"') if tokens and re.match(_NUM, tokens[0]) else (
                None if m.group(1)[0].isupper() else bad('label needs X Y "text"')
            )
        xy = _nums([m_lbl.group(1), m_lbl.group(2)], 2)
        if xy is None:
            return bad('label needs X Y "text"')
        if not in_bounds(*xy):
            return bad("label point outside screenshot")
        text = _unquote(m_lbl.group(3))
        if not text.strip():
            return bad("label needs text")
        return Command("label", {"x": xy[0], "y": xy[1], "text": text}, raw, index)

    if verb == "copy_region":
        v = _nums(tokens, 4)
        if v is None:
            return bad("copy_region needs X Y W H")
        if not in_bounds(v[0], v[1]):
            return bad("copy_region point outside screenshot")
        if v[2] <= 0 or v[3] <= 0:
            return bad("copy_region needs positive W H")
        return Command("copy_region", {"x": v[0], "y": v[1], "w": v[2], "h": v[3]}, raw, index)

    if verb == "tile":
        if not tokens:
            return None if m.group(1)[0].isupper() else bad("tile needs left|right|max|main")
        pos = tokens[0].lower()
        if len(tokens) != 1 or pos not in TILE_POSITIONS:
            return None if m.group(1)[0].isupper() and pos not in TILE_POSITIONS else bad("tile needs left|right|max|main")
        return Command("tile", {"position": pos}, raw, index)

    if verb == "open_app":
        quoted = len(rest) >= 2 and rest[0] in "\"'" and rest[-1] == rest[0]
        if not quoted and m.group(1)[0].isupper():
            return None
        name = validate_app_name(_unquote(rest))
        if name is None:
            return bad('open_app needs a clean application name')
        return Command("open_app", {"app": name}, raw, index, app=name)

    if verb == "open_beside":
        url = validate_url(_unquote(rest))
        if url is None:
            return None if m.group(1)[0].isupper() else bad('open_beside needs "https://..."')
        return Command("open_beside", {"url": url}, f'open_beside "{url}"', index)

    if verb == "highlight":
        parts = _split_open_url_args(rest)
        if parts is None or not (1 <= len(parts) <= 2) or not all(quoted for _, quoted in parts):
            return None if m.group(1)[0].isupper() else bad('highlight needs "exact words from the page" ["short note"]')
        words, note = parts[0][0].strip(), parts[1][0].strip() if len(parts) == 2 else ""
        if not MIN_HIGHLIGHT_CHARS <= len(words) <= MAX_TYPE_CHARS:
            return bad("highlight needs 4 to 15 words copied from the page")
        return Command("highlight", {"text": words, **({"note": note[:MAX_POINT_CHARS]} if note else {})}, raw, index)

    if verb == "open_url":
        parts = _split_open_url_args(rest)
        if parts is None or not (1 <= len(parts) <= 2):
            if m.group(1)[0].isupper() and not rest.startswith(('"', "'")):
                return None
            return bad('open_url needs "https://..." ["Browser"]')
        raw_url, first_quoted = parts[0]
        if not first_quoted and m.group(1)[0].isupper():
            return None
        url = validate_url(raw_url)
        if url is None:
            return bad("open_url needs a valid http:// or https:// URL")
        args_url: dict[str, Any] = {"url": url}
        app_name = ""
        if len(parts) == 2:
            app_val = validate_app_name(parts[1][0])
            if app_val is None:
                return bad("open_url needs a clean application name")
            args_url["app"] = app_val
            app_name = app_val
        canonical = f'open_url "{url}"' + (f' "{app_name}"' if app_name else "")
        return Command("open_url", args_url, canonical, index, app=app_name)

    if verb == "press":
        if not tokens:
            return bad("press needs KEY[+KEY]")
        combo = parse_combo(rest.replace(" ", "")) if "+" in rest else parse_combo(tokens[0])
        if combo is None:
            return bad(f"unknown key in {rest!r}")
        return Command("press", {"keys": combo}, raw, index)

    if verb in {"hold", "release"}:
        if not tokens:
            return bad(f"{verb} needs KEY")
        if tokens[0].lower() == "mouse":
            # hold mouse [left|right|middle] / release mouse: press or release a
            # button at the current pointer (pair with move for drags).
            button = tokens[1].lower() if len(tokens) > 1 else "left"
            if button not in {"left", "right", "middle"}:
                return bad(f"unknown mouse button {tokens[1]!r}")
            return Command(verb, {"key": "mouse", "button": button, "modifier": False}, raw, index)
        key = normalize_key(tokens[0])
        if key is None:
            if verb == "release" and tokens[0].lower() == "all":
                return Command("release", {"key": "all"}, raw, index)
            return bad(f"unknown key {tokens[0]!r}")
        return Command(verb, {"key": key, "modifier": key in MODIFIERS}, raw, index)

    if verb == "wait":
        v = _nums(tokens, 1)
        if v is None:
            return bad("wait needs MS")
        if not 0 <= v[0] <= MAX_WAIT_MS:
            return bad(f"wait must be 0-{MAX_WAIT_MS} ms")
        return Command("wait", {"ms": v[0]}, raw, index)

    if verb == "task":
        sub, _, tail = rest.partition(" ")
        sub = sub.lower()
        if sub == "add":
            text = _unquote(tail)
            if not text:
                return bad("task add needs text")
            return Command("task", {"op": "add", "text": text}, raw, index)
        if sub in {"activate", "done"}:
            tid = tail.strip().strip('"')
            if not re.fullmatch(r"[0-9]{1,18}", tid):
                return bad(f"task {sub} needs a numeric ID")
            return Command("task", {"op": sub, "id": int(tid)}, raw, index)
        return bad("task needs add|activate|done")

    return None


# --------------------------------------------------------------- coordinates
# How a model writes X and Y. "pixels": screenshot pixels (the grammar's
# native space). "norm1000": a 0-1000 grid over the screenshot, x then y,
# which Gemini models use whatever the prompt says. Lines in "norm1000" are
# validated on the grid, then converted to the frame's pixels (the whole
# display or the app crop, whichever the frame is) and rewritten, so the
# safety gate, the logs and the client only ever see pixels.
PIXELS, NORM1000 = "pixels", "norm1000"
COORDINATE_SPACES = (PIXELS, NORM1000)
GRID = 1000


def grid_to_px(value: int, size: int, grid: int = GRID) -> int:
    """0-1000 grid -> [0, size - 1] pixels (same rule as Gemini computer use)."""
    v = max(0, min(grid - 1, value))
    return max(0, min(size - 1, v * size // grid))


def grid_len_to_px(value: int, size: int, grid: int = GRID) -> int:
    """A width or height on the grid -> pixels, at least 1."""
    return max(1, round(max(0, min(grid, value)) / grid * size))


def seen_size(provider, width: int, height: int) -> tuple[int, int]:
    """The size of the picture the model gets: some adapters send a smaller copy of the frame."""
    image_size = getattr(provider, "image_size", None)
    return image_size(width, height) if image_size else (width, height)


def format_command(cmd: Command) -> str:
    """Canonical line for a pointer command (used after a coordinate change)."""
    a = cmd.args
    if cmd.verb in {"move", "double"}:
        return f"{cmd.verb} {a['x']} {a['y']}"
    if cmd.verb == "click":
        tail = f" {a['button']}" + (f" x{a['count']}" if a["count"] > 1 else "")
        return f"click {a['x']} {a['y']}{tail}"
    if cmd.verb == "drag" or cmd.verb in SEGMENT_ANNOTATIONS:
        return f"{cmd.verb} {a['x1']} {a['y1']} {a['x2']} {a['y2']}"
    if cmd.verb == "scroll":
        return f"scroll {a['x']} {a['y']} {a['dx']} {a['dy']}"
    if cmd.verb == "inspect":
        return f"inspect {a['x']} {a['y']} {a['w']} {a['h']}"
    if cmd.verb == "circle":
        tail = " handoff" if a.get("handoff") else ""
        return f"circle {a['x']} {a['y']} {a['w']} {a['h']}{tail}"
    if cmd.verb == "box":
        tail = f" {json.dumps(a['text'], ensure_ascii=False)}" if a.get("text") else ""
        return f"box {a['x']} {a['y']} {a['w']} {a['h']}{tail}"
    if cmd.verb == "label":
        return f"label {a['x']} {a['y']} {json.dumps(a['text'], ensure_ascii=False)}"
    if cmd.verb == "copy_region":
        return f"copy_region {a['x']} {a['y']} {a['w']} {a['h']}"
    return cmd.raw


def grid_to_frame(cmd: Command, width: int, height: int, grid: tuple[int, int] = (GRID, GRID)) -> Command:
    """Convert a command written on the 0-1000 grid (or in pixels of a smaller copy,
    whose size is then `grid`) to frame pixels.

    Points and inspect/box/copy_region sizes are scaled; scroll amounts (DX DY)
    stay as they are, since the grammar defines them as an amount to scroll,
    not a place.
    """
    if cmd.verb not in COORDINATE_VERBS:
        return cmd
    a = dict(cmd.args)
    for kx, ky in (("x", "y"), ("x1", "y1"), ("x2", "y2")):
        if kx in a:
            a[kx], a[ky] = grid_to_px(a[kx], width, grid[0]), grid_to_px(a[ky], height, grid[1])
    if cmd.verb in {"inspect", "box", "circle", "copy_region"}:
        a["w"], a["h"] = grid_len_to_px(a["w"], width, grid[0]), grid_len_to_px(a["h"], height, grid[1])
    out = Command(
        cmd.verb,
        a,
        cmd.raw,
        cmd.index,
        source=cmd.as_written,
        target_label=cmd.target_label,
        role=cmd.role,
        app=cmd.app,
        anchor=cmd.anchor,
        navigation_return=cmd.navigation_return,
        said_label=cmd.said_label,
    )
    out.raw = format_command(out)
    return out


@dataclass
class LineParser:
    """Feed streamed text; get complete, validated commands back immediately.

    `width`/`height` are the frame's pixel size. With `space="norm1000"` the
    model's numbers are read on a 0-1000 grid and converted to that size.
    `seen` is the size of the copy the model got, when that is another one.
    """

    width: int | None = None
    height: int | None = None
    buffer: str = ""
    count: int = 0
    in_fence: bool = False
    prose: list[str] = field(default_factory=list)
    space: str = PIXELS
    seen: tuple[int, int] | None = None

    def __post_init__(self) -> None:
        if self.space not in COORDINATE_SPACES:
            raise ValueError(f"unknown coordinate space {self.space!r}; use one of {COORDINATE_SPACES}")
        if self.space == NORM1000 and not (self.width and self.height and self.width > 0 and self.height > 0):
            # Without the frame size, grid points cannot be converted and
            # would reach the client as if they were pixels.
            raise ValueError(f"{NORM1000} needs the frame width and height, got {self.width}x{self.height}")

    def feed(self, chunk: str) -> list[Parsed]:
        self.buffer += chunk
        out: list[Parsed] = []
        while "\n" in self.buffer:
            line, self.buffer = self.buffer.split("\n", 1)
            out.extend(self._line(line))
        return out

    def flush(self) -> list[Parsed]:
        line, self.buffer = self.buffer, ""
        return self._line(line) if line.strip() else []

    def _line(self, line: str) -> list[Parsed]:
        stripped = line.strip()
        if stripped.startswith("```"):
            self.in_fence = not self.in_fence
            rest = stripped.lstrip("`").strip()
            # ```text  -> language tag, ignore; ```click 1 2``` -> command
            if not rest or re.fullmatch(r"[A-Za-z0-9_-]+", rest) and rest.lower() not in VERBS:
                return []
            line = rest
        if self.space == NORM1000:
            # Validate on the grid (0..1000 inclusive), then convert.
            p = parse_line(line, width=GRID + 1, height=GRID + 1, index=self.count)
            if isinstance(p, Command):
                p = grid_to_frame(p, self.width, self.height)
        elif self.seen and self.seen != (self.width, self.height):
            p = parse_line(line, width=self.seen[0], height=self.seen[1], index=self.count)
            if isinstance(p, Command):
                p = grid_to_frame(p, self.width, self.height, self.seen)
        else:
            p = parse_line(line, width=self.width, height=self.height, index=self.count)
        if p is None:
            if stripped:
                self.prose.append(stripped)
            return []
        self.count += 1
        return [p]


def parse_all(text: str, *, width: int | None = None, height: int | None = None, space: str = PIXELS) -> list[Parsed]:
    p = LineParser(width=width, height=height, space=space)
    return p.feed(text) + p.flush()


def coordinate_space(provider, override: str | None = None) -> str:
    """The space a planner writes coordinates in: `override` (config) when it
    names a space, else the provider's own `coordinate_space`, else pixels."""
    if override and override != "auto":
        if override not in COORDINATE_SPACES:
            raise ValueError(f"unknown coordinate space {override!r}; use auto or one of {COORDINATE_SPACES}")
        return override
    space = getattr(provider, "coordinate_space", PIXELS)
    return space if space in COORDINATE_SPACES else PIXELS


# These write points on the grid even when asked for pixels: Gemini, Gemma 4,
# Qwen3-VL, and Qwen 3.5 and later. Qwen2.5-VL writes pixels.
GRID_MODELS = re.compile(r"gemini|gemma-?4|qwen-?3(?:-?vl|\.\d)", re.I)


def model_space(model: str) -> str:
    """Convention by model id, for adapters that serve many vendors' models."""
    return NORM1000 if GRID_MODELS.search(model) else PIXELS
