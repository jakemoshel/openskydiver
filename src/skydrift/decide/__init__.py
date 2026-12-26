"""Decider registry.

Specs:
  local                          offline heuristics (default, no network)
  openai:gpt-6-luna              OpenAI Decisions API
  structured:<provider spec>     JSON answers from any provider, e.g.
                                 structured:openrouter:google/gemini-2.5-flash
  subq[:<model>]                 SubQ Snap (optional)
  systemone:<url>                any /v1/systemone server, e.g. `opendecider serve`
                                 (alias opendecider:; see docs/decision-models.md)
"""
from __future__ import annotations

import importlib

from ..config import Config, split_spec
from ..providers import instantiate
from .base import Answer, Decider, Question

__all__ = ["get_decider", "Answer", "Decider", "Question", "DECIDERS"]

DECIDERS: dict[str, str] = {
    "local": "local",
    "heuristic": "local",
    "none": "local",
    "fake": "fake",
    "openai": "openai_decisions",
    "openai-decisions": "openai_decisions",
    "decisions": "openai_decisions",
    "structured": "structured",
    "subq": "subq",
    "systemone": "systemone",
    "opendecider": "systemone",
}


def get_decider(spec: str, config: Config | None = None) -> Decider:
    config = config or Config()
    kind, rest = split_spec(spec)
    mod_name = DECIDERS.get(kind)
    if mod_name is None:
        raise ValueError(f"unknown decider {kind!r}; known: {', '.join(sorted(DECIDERS))}")
    try:
        module = importlib.import_module(f"{__name__}.{mod_name}")
    except ModuleNotFoundError as exc:
        raise ValueError(f"decider {kind!r} is not available in this build ({exc.name})") from exc
    return instantiate(module, "Decider", rest, config)
