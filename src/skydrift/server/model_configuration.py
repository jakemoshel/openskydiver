"""Finite configuration labels for the connected client, not a health check."""
from urllib.parse import parse_qs, urlsplit

from ..config import Config, DEFAULT_BASE_URLS, DEFAULT_MODELS, split_spec
from ..providers import VENDORS
from ..providers._http import is_loopback

_SYSTEM_ONE = {"systemone", "opendecider"}
_OPENAI_DECISIONS = {"openai", "openai-decisions", "decisions"}
_PROVIDER_ENDPOINTS = {
    "openai_responses": ("openai", True),
    "openai_realtime": ("openai", True),
    "anthropic": ("anthropic", False),
    "gemini": ("gemini", False),
    "gemini_live": ("gemini", True),
    "gemini_computer_use": ("gemini", True),
    "openrouter": ("openrouter", False),
}


def _endpoint(url: str) -> str:
    """Classify the address only. A loopback proxy could still use the network."""
    if not isinstance(url, str):
        return "unknown"
    try:
        parts = urlsplit(url)
        if (
            parts.scheme not in {"http", "https"} or not parts.hostname
            or any(char.isspace() for char in parts.hostname)
            or parts.username is not None or parts.password is not None
        ):
            return "unknown"
        if parts.port == 0:
            return "unknown"
        return "loopback" if is_loopback(url) else "non_loopback"
    except (TypeError, ValueError):
        return "unknown"


def _spec(value) -> tuple[str, str]:
    return split_spec(value) if isinstance(value, str) else ("", "")


def _base(cfg: Config, key: str, *, default: bool = False) -> str:
    try:
        return cfg.base_url(key) or (DEFAULT_BASE_URLS.get(key, "") if default else "")
    except (AttributeError, TypeError):
        return ""  # malformed optional configuration must not break session creation


def _planner(cfg: Config, spec: str) -> str:
    vendor, model = _spec(spec)
    if vendor == "none":
        return "not_configured"
    adapter = VENDORS.get(vendor)
    if adapter == "fake":
        return "scripted"
    if not (model or DEFAULT_MODELS.get(vendor)):
        return "unknown"
    if adapter == "openai_compatible":
        return _endpoint(_base(cfg, vendor))
    if adapter in _PROVIDER_ENDPOINTS:
        key, fallback = _PROVIDER_ENDPOINTS[adapter]
        return _endpoint(_base(cfg, key, default=fallback))
    # App-server-backed planners do not expose their endpoint through this Config.
    return "unknown"


def _text_decider(cfg: Config) -> str:
    vendor, rest = _spec(cfg.decider)
    if vendor in _SYSTEM_ONE:
        return _endpoint((rest or _base(cfg, "systemone")).partition("?")[0])
    if vendor in {"local", "heuristic", "none"}:
        return "built_in"
    if vendor in _OPENAI_DECISIONS:
        return _endpoint(_base(cfg, "openai", default=True))
    if vendor == "subq":
        return _endpoint(_base(cfg, "subq"))
    if vendor == "structured":
        return _planner(cfg, rest)
    if vendor == "fake":
        return "scripted"
    return "unknown"


def _timing(cfg: Config) -> str:
    url = cfg.timing_gate_url
    if url == "":
        return "not_configured"
    location = _endpoint(url)
    if location == "non_loopback":
        return "non_loopback_unsupported"
    # The timing client appends its route to the configured base address.
    if location == "loopback" and "?" not in url and "#" not in url:
        return "loopback"
    return "unsupported"


def _vision(cfg: Config) -> str:
    value = cfg.vision_decider
    if value == "":
        return "not_configured"
    vendor, rest = _spec(value)
    if vendor not in _SYSTEM_ONE:
        return "unsupported"
    url, _, options = rest.partition("?")
    location = _endpoint(url)
    if location == "non_loopback":
        return "non_loopback_unsupported"
    if location != "loopback":
        return "unsupported"
    enabled = parse_qs(options).get("images", ["0"])[0].lower() in {"1", "true", "yes"}
    return "loopback" if enabled else "images_disabled"


def describe_model_configuration(cfg: Config) -> dict[str, str]:
    """Categorical config at handshake, without constructing or contacting providers."""
    return {
        "planner": _planner(cfg, cfg.provider),
        "text_decider": _text_decider(cfg),
        "timing": _timing(cfg),
        "vision": _vision(cfg),
    }
