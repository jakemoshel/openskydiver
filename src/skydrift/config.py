"""Typed configuration from TOML + environment + CLI overrides.

Lookup order (later wins): defaults, ~/.config/skydrift/config.toml,
./skydrift.toml, environment (SKYDRIFT_*), CLI flags.

API keys are never stored in config. Config only names the environment
variable that holds each key, so your shell or secret manager can inject
them without keys touching disk.

./skydrift.toml may come from a repo you cloned, so it can only tune capture and
turn limits (REPO_LOCAL_KEYS). Pass --config to use every setting in a file.
"""
from __future__ import annotations

import logging
import os
import tomllib
from dataclasses import dataclass, field, fields
from pathlib import Path
from typing import Any

log = logging.getLogger(__name__)

# vendor -> env var names tried in order
DEFAULT_KEY_ENVS: dict[str, list[str]] = {
    "openai": ["OPENAI_API_KEY"],
    "anthropic": ["ANTHROPIC_API_KEY", "CLAUDE_API_KEY"],
    "gemini": ["GEMINI_API_KEY", "GOOGLE_API_KEY"],
    "openrouter": ["OPENROUTER_API_KEY"],
    "vercel-ai-gateway": ["AI_GATEWAY_API_KEY"],
    "deepseek": ["DEEPSEEK_API_KEY"],
    "openai-compatible": ["OPENAI_COMPATIBLE_API_KEY"],
    "deepgram": ["DEEPGRAM_API_KEY"],
    "subq": ["SUBQ_API_KEY"],
    "systemone": ["SYSTEMONE_API_KEY"],
    "dashscope": ["DASHSCOPE_API_KEY"],
}

DEFAULT_BASE_URLS: dict[str, str] = {
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "gemini": "https://generativelanguage.googleapis.com/v1beta",
    "openrouter": "https://openrouter.ai/api/v1",
    "vercel-ai-gateway": "https://ai-gateway.vercel.sh/v1",
    "deepseek": "https://api.deepseek.com/v1",
    "ollama": "http://localhost:11434/v1",
    "lmstudio": "http://localhost:1234/v1",
    "vllm": "http://localhost:8000/v1",
    "openai-compatible": "http://localhost:8000/v1",
    "subq": "https://api.subq.ai/v1",
    "systemone": "http://127.0.0.1:8000",
}

# vendor -> model used when the spec names none ("codex" or "deepseek")
DEFAULT_MODELS: dict[str, str] = {
    "codex": "gpt-6.1-terra",
    "deepseek": "deepseek-flash",
    "ollama": "qwen3-vl:2b",
    "vercel-ai-gateway": "moonshotai/kimi-k3.1-pro",
}

CONFIG_PATHS = [
    Path.home() / ".config" / "skydrift" / "config.toml",
    Path.home() / ".config" / "skydrift" / "config.toml",
    Path("skydrift.toml"),
    Path("skydrift.toml"),
]


# The only settings an auto-loaded ./skydrift.toml may change. Everything else could
# send keys or screenshots elsewhere, turn on live input, or weaken the safety gate.
REPO_LOCAL_KEYS = frozenset({
    "max_edge", "fps", "jpeg_quality", "change_threshold", "heartbeat_s", "ring_size",
    "max_turns", "max_seconds", "max_tokens", "frames_per_turn", "app_response_timeout_s",
    "partial_every_s", "live_silence_ms",
})


@dataclass
class Config:
    provider: str = "none:"
    cloud_first: bool = False
    # OpenDecider nano on this Mac (`make decider`). While it is not running, the
    # built-in rules answer (docs/decision-models.md).
    decider: str = "systemone:http://127.0.0.1:8000"
    dry_run: bool = True
    timing_gate_url: str = ""  # optional local OpenDive 23M gate
    ax_decider: str = ""  # optional loopback System One endpoint for accessibility target selection
    vision_decider: str = ""  # optional local System One endpoint for screenshot questions

    # capture
    max_edge: int = 1280
    fps: float = 4.0
    jpeg_quality: int = 70
    change_threshold: float = 1.5  # mean abs diff (0..255) on a small gray thumbnail
    heartbeat_s: float = 2.0  # keep a frame at least this often even if unchanged
    ring_size: int = 8
    display: int = 0  # 0 = display under the cursor, else CGDirectDisplayID index (1-based)
    exclude_bundle_ids: list[str] = field(default_factory=list)

    # brain
    max_turns: int = 12
    max_seconds: float = 120.0
    max_tokens: int = 600
    frames_per_turn: int = 1
    app_response_timeout_s: float = 1.5
    coordinate_space: str = "auto"  # how the planner writes X Y: auto (per provider) | pixels | norm1000

    # safety
    risk_threshold: float = 0.6  # normalized 0..1; at or above needs confirmation
    risk_timeout_s: float = 2.5
    risk_check: str = "mutating"  # "mutating" | "off"

    # voice
    stt: str = "openai:gpt-4o-mini-transcribe"
    partial_every_s: float = 1.0

    # live mode (README: Live mode)
    live_provider: str = "gemini-live:gemini-4-live"
    grounder: str = "gemini-computer-use:gemini-3.5-flash-lite"  # "" = AX only
    live_silence_ms: int = 300  # end-of-speech silence before the live model answers

    # ChatGPT Plus sign-in used by `codex:` (SKYDRIFT_CODEX_HOME wins). Never ~/.codex.
    codex_home: str = "~/.skydrift/codex-home"
    # ChatGPT fast mode: about twice as quick here, and it uses the plan's limit 2.5 times as fast.
    codex_fast: bool = True
    # Claude fast mode, for Opus 5.5 on an API key: quicker answers at twice the price.
    claude_fast: bool = True

    # storage
    runs_dir: str = "runs"
    log_sessions: bool = False  # serve: write one JSONL timing log per app session to runs_dir
    data_dir: str = str(Path.home() / ".skydrift")

    key_envs: dict[str, list[str]] = field(default_factory=lambda: {k: list(v) for k, v in DEFAULT_KEY_ENVS.items()})
    base_urls: dict[str, str] = field(default_factory=lambda: dict(DEFAULT_BASE_URLS))

    # ---- secrets (never stored, read from env at call time) ----
    def api_key(self, vendor: str) -> str | None:
        for name in self.key_envs.get(vendor, []):
            value = os.environ.get(name)
            if value:
                return value
        return None

    def api_key_source(self, vendor: str) -> str | None:
        """Name of the env var that supplies the key (never the value)."""
        for name in self.key_envs.get(vendor, []):
            if os.environ.get(name):
                return name
        return None

    def base_url(self, vendor: str) -> str:
        key = vendor.upper().replace("-", "_")
        env = os.environ.get(f"SKYDRIFT_{key}_BASE_URL")
        return (env or self.base_urls.get(vendor) or "").rstrip("/")

    def set_key_env(self, vendor: str, env_name: str) -> None:
        envs = self.key_envs.setdefault(vendor, [])
        if env_name in envs:
            envs.remove(env_name)
        envs.insert(0, env_name)

    def public_dict(self) -> dict[str, Any]:
        """Config for logs. Contains env var names only, never values."""
        return {f.name: getattr(self, f.name) for f in fields(self)}


def _is_repo_local_config(p: Path, *, explicit: bool) -> bool:
    if explicit:
        return False
    for local_name in (Path("skydrift.toml"),):
        if p == local_name:
            return True
        try:
            if p.resolve() == local_name.resolve():
                return True
        except OSError:
            pass
    return False


def _apply(cfg: Config, data: dict[str, Any], *, repo_local: bool = False) -> None:
    names = {f.name for f in fields(cfg)}
    for key, value in data.items():
        key = key.replace("-", "_")
        if repo_local and key not in REPO_LOCAL_KEYS:
            log.warning("Ignored %r in ./skydrift.toml. Set it in ~/.config/skydrift/config.toml or pass --config.", key)
            continue
        if key == "keys" and isinstance(value, dict):
            for vendor, env_name in value.items():
                cfg.set_key_env(vendor, str(env_name))
        elif key == "base_urls" and isinstance(value, dict):
            cfg.base_urls.update({k: str(v) for k, v in value.items()})
        elif key in names:
            setattr(cfg, key, value)


def _coerce(current: Any, raw: str) -> Any:
    if isinstance(current, bool):
        return raw.lower() in {"1", "true", "yes", "on"}
    if isinstance(current, int):
        return int(raw)
    if isinstance(current, float):
        return float(raw)
    if isinstance(current, list):
        return [p for p in raw.split(",") if p]
    return raw


def load_config(path: str | Path | None = None, overrides: dict[str, Any] | None = None) -> Config:
    cfg = Config()
    explicit = path is not None
    paths = [Path(path)] if explicit else CONFIG_PATHS
    for p in paths:
        if p.is_file():
            with p.open("rb") as fh:
                _apply(cfg, tomllib.load(fh), repo_local=_is_repo_local_config(p, explicit=explicit))
    for f in fields(cfg):
        raw = os.environ.get(f"SKYDRIFT_{f.name.upper()}")
        if raw is None:
            raw = os.environ.get(f"SKYDRIFT_{f.name.upper()}")
        if raw is not None and not isinstance(getattr(cfg, f.name), dict):
            setattr(cfg, f.name, _coerce(getattr(cfg, f.name), raw))
    if overrides:
        _apply(cfg, {k: v for k, v in overrides.items() if v is not None})
    engine_enabled = os.environ.get("SKYDRIFT_ENGINE_ENABLED")
    if engine_enabled == "0":
        cfg.timing_gate_url = ""
    elif engine_enabled == "1" and not cfg.timing_gate_url:
        cfg.timing_gate_url = "http://127.0.0.1:8001"
    return cfg


def split_spec(spec: str) -> tuple[str, str]:
    """"openrouter:google/gemini-2.5-flash" -> ("openrouter", "google/gemini-2.5-flash")."""
    vendor, sep, rest = spec.partition(":")
    if not sep:
        return vendor.strip().lower(), ""
    return vendor.strip().lower(), rest.strip()
