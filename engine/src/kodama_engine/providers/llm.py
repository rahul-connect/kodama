"""LLMProvider: one interface over the fallback chain in kodama_engine.llm
(Gemini best -> Gemini second -> Groq -> Gemini flash-lite), plus its usage.

Every request (answered or failed) is counted per provider per day by kodama_engine.llm through
core.usage.record_llm; this class reads that meter back for status and pre-flight.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from typing import Any, Callable

from pydantic import BaseModel

from ..core.usage import Meter


class LLMProvider(ABC):
    id: str

    @abstractmethod
    def ask(self, step: str, items: list, render: Callable[[list], str], schema: type[BaseModel],
            **kw: Any) -> tuple[BaseModel, str]:
        """Structured answer for all items and the name of the provider that gave it."""

    @abstractmethod
    def chain(self) -> list[str]:
        """Provider names in fallback order."""

    def status(self, meter: Meter | None = None) -> list[dict]:
        """For GET /v1/system: each provider with today's requests and the daily limit."""
        m = meter or Meter()
        return [{"id": p, "requests_today": m.llm_today(p), "limit_per_day": m.llm_limit(p)} for p in self.chain()]


class ChainLLM(LLMProvider):
    id = "chain"

    def ask(self, step, items, render, schema, **kw):
        from .. import llm  # noqa: PLC0415

        return llm.ask(step, items, render, schema, **kw)

    def chain(self) -> list[str]:
        from .. import llm  # noqa: PLC0415

        return [llm.label(k, m) for k, m in llm.chain()]

    def status(self, meter: Meter | None = None) -> list[dict]:
        from .. import llm  # noqa: PLC0415

        out = super().status(meter)
        for p in out:  # M7d: the chain holds only providers that are set up
            p["status"] = "ready"
        return out


def default() -> LLMProvider:
    return ChainLLM()
