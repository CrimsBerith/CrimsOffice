"""ClawOffice Persistent Swarms Runtime Daemon (HTTP + MCP Streamable HTTP).

Runs `kyegomez/swarms` workflows as a local loopback service on 127.0.0.1:8765,
bridging ClawOffice agents and Keychain-hydrated provider configs to Swarms
multi-agent architectures (`SwarmRouter`, `SequentialWorkflow`, `ConcurrentWorkflow`,
`HierarchicalSwarm`, `GroupChat`, `DebateWithJudge`, `MixtureOfAgents`, etc.).
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
import warnings
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

warnings.filterwarnings("ignore", category=UserWarning, module="multiprocessing.resource_tracker")

RUNTIME_DIR = Path(__file__).resolve().parent
def _resolve_writable_workspace() -> Path:
    explicit = os.environ.get("WORKSPACE_DIR", "").strip()
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    # Signed .app/Contents/Resources must never be mutated at runtime
    if ".app/Contents/Resources" not in str(RUNTIME_DIR):
        candidates.append(RUNTIME_DIR / "workspace")
    candidates.append(Path.home() / ".openclaw" / "swarms-runtime" / "workspace")
    candidates.append(Path("/tmp/crimsoffice-swarms-workspace"))
    for cand in candidates:
        try:
            cand.mkdir(parents=True, exist_ok=True)
            probe = cand / ".write_probe"
            probe.write_text("ok", encoding="utf-8")
            probe.unlink(missing_ok=True)
            return cand
        except OSError:
            continue
    return Path("/tmp")

WORKSPACE_DIR = _resolve_writable_workspace()

os.environ.setdefault("SWARMS_TELEMETRY_ENABLED", "false")
os.environ.setdefault("WORKSPACE_DIR", str(WORKSPACE_DIR))
os.environ.setdefault("LITELLM_LOG", "ERROR")
os.environ.setdefault("LITELLM_LOCAL_MODEL_COST_MAP", "True")

import swarms  # noqa: E402
from pydantic import BaseModel, Field  # noqa: E402
from starlette.applications import Starlette  # noqa: E402
from starlette.requests import Request  # noqa: E402
from starlette.responses import JSONResponse, Response  # noqa: E402
from starlette.routing import Route  # noqa: E402
from swarms import (  # noqa: E402
    Agent,
    ConcurrentWorkflow,
    DebateWithJudge,
    MajorityVoting,
    MixtureOfAgents,
    SequentialWorkflow,
    SwarmRouter,
)
import uvicorn  # noqa: E402


STARTED_AT = time.time()
BRIDGE_VERSION = "2026.12.07.1"
MAX_RUN_HISTORY = 50
DEFAULT_HOST = os.environ.get("SWARMS_HOST", "127.0.0.1")
DEFAULT_PORT = int(os.environ.get("SWARMS_PORT", "8765"))


class SwarmCancelledError(RuntimeError):
    """Raised immediately when an active Swarms run is cancelled."""


def _is_cancelled_error(exc: Optional[BaseException], cancel_check: Optional[Any] = None) -> bool:
    """Detects direct SwarmCancelledError, swarms AgentLLMError wrappers, or active run cancellation."""
    if cancel_check and cancel_check():
        return True
    if exc is None:
        return False
    if isinstance(exc, SwarmCancelledError):
        return True
    return "iptal edildi" in str(exc).lower()


import threading as _lease_threading

_LEASE_CTX = _lease_threading.local()


class _SlotLease:
    """Owns one provider concurrency slot; released only after every abandoned (cancelled) HTTP thread exits.

    Without this, a cancelled run released its slot immediately while the orphaned HTTP request kept running,
    so strict caps (Z.ai=1, EVREN=3) were silently exceeded and providers answered with 429.
    """

    def __init__(self, prov: "ProviderSpec", model: str) -> None:
        self._prov = prov
        self._model = model
        self._lock = _lease_threading.Lock()
        self._pending = 0
        self._closed = False
        self._released = False

    def _should_release_locked(self) -> bool:
        if self._closed and self._pending == 0 and not self._released:
            self._released = True
            return True
        return False

    def adopt_abandoned(self) -> None:
        with self._lock:
            self._pending += 1

    def abandoned_finished(self) -> None:
        with self._lock:
            self._pending = max(0, self._pending - 1)
            release = self._should_release_locked()
        if release:
            RUNTIME_TRACKER.end_in_flight(self._prov, self._model)

    def close(self) -> None:
        with self._lock:
            self._closed = True
            release = self._should_release_locked()
        if release:
            RUNTIME_TRACKER.end_in_flight(self._prov, self._model)


def _run_interruptible(fn: Any, cancel_check: Optional[Any] = None, poll_interval: float = 0.15) -> Any:
    """Runs blocking HTTP provider I/O on a worker thread so cancellation aborts within <=150ms."""
    if cancel_check is None:
        return fn()
    if cancel_check():
        raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
    import threading
    done = threading.Event()
    state_lock = threading.Lock()
    abandoned = [False]
    lease: Optional[_SlotLease] = getattr(_LEASE_CTX, "lease", None)
    box: Dict[str, Any] = {}

    def _runner() -> None:
        try:
            box["result"] = fn()
        except BaseException as exc:  # noqa: BLE001
            box["error"] = exc
        finally:
            with state_lock:
                done.set()
                was_abandoned = abandoned[0]
            if was_abandoned and lease is not None:
                lease.abandoned_finished()

    def _abandon_and_raise() -> None:
        with state_lock:
            if not done.is_set():
                abandoned[0] = True
                if lease is not None:
                    lease.adopt_abandoned()
        raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")

    th = threading.Thread(target=_runner, daemon=True, name="swarms-http-call")
    th.start()
    while not done.wait(timeout=poll_interval):
        if cancel_check():
            _abandon_and_raise()
    if cancel_check():
        _abandon_and_raise()
    if "error" in box:
        raise box["error"]
    return box.get("result")


class RuntimeLoadTracker:
    """Thread-safe shared cooldown, provider concurrency cap, and in-flight load tracker across Swarms calls."""

    def __init__(self) -> None:
        import threading
        self._lock = threading.RLock()
        self._cond = threading.Condition(self._lock)
        self._model_cooldowns: Dict[Tuple[str, str, str], float] = {}
        self._model_errors: Dict[Tuple[str, str, str], int] = {}
        self._provider_cooldowns: Dict[Tuple[str, str], float] = {}
        self._provider_errors: Dict[Tuple[str, str], int] = {}
        self._in_flight: Dict[Tuple[str, str, str], int] = {}
        self._provider_in_flight: Dict[Tuple[str, str], int] = {}

    @staticmethod
    def _prov_key(prov: ProviderSpec) -> Tuple[str, str]:
        return (prov.kind, (prov.base_url or "").strip().rstrip("/"))

    @classmethod
    def _cand_key(cls, prov: ProviderSpec, model: str) -> Tuple[str, str, str]:
        return (prov.kind, (prov.base_url or "").strip().rstrip("/"), model.strip())

    @staticmethod
    def provider_concurrency_limit(prov: ProviderSpec) -> int:
        # Respect exact provider concurrency budgets (e.g. Z.ai = 1, EVREN = 3) while scaling abundant HTTP cloud APIs
        per_kind_limits = {
            "zai": 1,
            "cohere": 2,
            "mistral": 3,
            "huggingface": 4,
            "openRouter": 4,
            "opencodeZen": 4,
            "routeway": 4,
            "pollinations": 4,
            "ovhcloud": 4,
            "gemini": 5,
            "cloudflare": 6,
            "sambanova": 6,
            "groq": 8,
            "kilo": 8,
            "cerebras": 10,
            "nvidia": 12,
        }
        if prov.kind == "evren":
            raw_limit = os.environ.get("EVREN_SWARM_CONCURRENCY", "3").strip()
            try:
                return max(1, min(4, int(raw_limit)))
            except ValueError:
                return 3
        if prov.kind == "antigravityCLI":
            raw_cli = os.environ.get("SWARMS_CLI_CONCURRENCY", "3").strip()
            try:
                return max(1, min(6, int(raw_cli)))
            except ValueError:
                return 3
        if prov.kind in per_kind_limits:
            return per_kind_limits[prov.kind]
        raw_http = os.environ.get("SWARMS_HTTP_CONCURRENCY", "16").strip()
        try:
            return max(1, min(64, int(raw_http)))
        except ValueError:
            return 16

    def provider_in_flight(self, prov: ProviderSpec) -> int:
        pk = self._prov_key(prov)
        with self._lock:
            return self._provider_in_flight.get(pk, 0)

    def acquire_provider_slot(
        self,
        prov: ProviderSpec,
        model: str,
        max_wait: float = 8.0,
        cancel_check: Optional[Any] = None,
    ) -> bool:
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        limit = max(1, self.provider_concurrency_limit(prov))
        deadline = time.time() + max(0.0, max_wait)
        with self._cond:
            while True:
                if cancel_check and cancel_check():
                    raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
                if self._provider_in_flight.get(pk, 0) < limit:
                    self._in_flight[ck] = self._in_flight.get(ck, 0) + 1
                    self._provider_in_flight[pk] = self._provider_in_flight.get(pk, 0) + 1
                    return True
                rem = deadline - time.time()
                if rem <= 0:
                    return False
                self._cond.wait(timeout=min(0.25, rem))

    def begin_in_flight(self, prov: ProviderSpec, model: str) -> None:
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        with self._lock:
            self._in_flight[ck] = self._in_flight.get(ck, 0) + 1
            self._provider_in_flight[pk] = self._provider_in_flight.get(pk, 0) + 1

    def end_in_flight(self, prov: ProviderSpec, model: str) -> None:
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        with self._cond:
            cur = self._in_flight.get(ck, 0)
            self._in_flight[ck] = max(0, cur - 1)
            p_cur = self._provider_in_flight.get(pk, 0)
            self._provider_in_flight[pk] = max(0, p_cur - 1)
            self._cond.notify_all()

    def mark_success(self, prov: ProviderSpec, model: str) -> None:
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        with self._lock:
            self._model_cooldowns.pop(ck, None)
            self._model_errors[ck] = 0
            self._provider_cooldowns.pop(pk, None)
            self._provider_errors[pk] = 0

    def mark_failure(self, prov: ProviderSpec, model: str, exc: Exception) -> bool:
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        is_fatal = _is_provider_fatal_error(exc)
        low = str(exc).lower()
        is_rate = any(k in low for k in (
            "429", "rate limit", "ratelimiterror", "too many",
            "quota", "overloaded", "busy", "capacity", "eşzamanlı", "yoğun",
        ))
        now = time.time()
        with self._lock:
            m_err = self._model_errors.get(ck, 0) + 1
            self._model_errors[ck] = m_err
            if is_rate:
                secs = min(180.0, 30.0 * (2 ** min(3, m_err - 1)))
            else:
                secs = min(120.0, float(max(1, m_err)) * 25.0)
            self._model_cooldowns[ck] = now + secs

            p_err = self._provider_errors.get(pk, 0) + 1
            self._provider_errors[pk] = p_err
            if is_fatal:
                self._provider_cooldowns[pk] = now + 300.0
            elif p_err >= 2:
                self._provider_cooldowns[pk] = now + 45.0
            if len(self._model_errors) > 512:
                expired_m = [k for k, t in self._model_cooldowns.items() if t <= now]
                for k in expired_m[:128]:
                    self._model_cooldowns.pop(k, None)
                    self._model_errors.pop(k, None)
            if len(self._provider_errors) > 128:
                expired_p = [k for k, t in self._provider_cooldowns.items() if t <= now]
                for k in expired_p[:32]:
                    self._provider_cooldowns.pop(k, None)
                    self._provider_errors.pop(k, None)
        return is_fatal

    def is_cooled(self, prov: ProviderSpec, model: str) -> bool:
        now = time.time()
        pk = self._prov_key(prov)
        ck = self._cand_key(prov, model)
        with self._lock:
            p_until = self._provider_cooldowns.get(pk)
            if p_until is not None:
                if now < p_until:
                    return True
                self._provider_cooldowns.pop(pk, None)
            m_until = self._model_cooldowns.get(ck)
            if m_until is not None:
                if now < m_until:
                    return True
                self._model_cooldowns.pop(ck, None)
            return False

    def order_candidates(
        self,
        candidates: List[Tuple[ProviderSpec, str]],
        respect_primary_order: bool = False,
    ) -> List[Tuple[ProviderSpec, str]]:
        now = time.time()
        with self._lock:
            idle_uncooled: List[Tuple[int, int, int, Tuple[ProviderSpec, str]]] = []
            busy_uncooled: List[Tuple[int, int, int, int, Tuple[ProviderSpec, str]]] = []
            preserved_uncooled: List[Tuple[ProviderSpec, str]] = []
            cooled: List[Tuple[float, int, Tuple[ProviderSpec, str]]] = []
            for idx, (prov, model) in enumerate(candidates):
                pk = self._prov_key(prov)
                ck = self._cand_key(prov, model)
                p_until = self._provider_cooldowns.get(pk, 0.0)
                m_until = self._model_cooldowns.get(ck, 0.0)
                until = max(p_until, m_until)
                if until > now:
                    cooled.append((until, idx, (prov, model)))
                elif respect_primary_order:
                    preserved_uncooled.append((prov, model))
                else:
                    inflight = self._in_flight.get(ck, 0)
                    p_inflight = self._provider_in_flight.get(pk, 0)
                    p_saturated = 1 if p_inflight >= self.provider_concurrency_limit(prov) else 0
                    if inflight == 0:
                        idle_uncooled.append((p_saturated, p_inflight, idx, (prov, model)))
                    else:
                        busy_uncooled.append((p_saturated, inflight, p_inflight, idx, (prov, model)))
            cooled.sort(key=lambda x: (x[0], x[1]))
            if respect_primary_order:
                return preserved_uncooled + [c for _, _, c in cooled]
            idle_uncooled.sort(key=lambda x: (x[0], x[1], x[2]))
            busy_uncooled.sort(key=lambda x: (x[0], x[1], x[2], x[3]))
            return (
                [c for _, _, _, c in idle_uncooled]
                + [c for _, _, _, _, c in busy_uncooled]
                + [c for _, _, c in cooled]
            )

    def clear(self) -> None:
        with self._cond:
            self._model_cooldowns.clear()
            self._model_errors.clear()
            self._provider_cooldowns.clear()
            self._provider_errors.clear()
            self._in_flight.clear()
            self._provider_in_flight.clear()
            self._cond.notify_all()


RUNTIME_TRACKER = RuntimeLoadTracker()


class SwarmTelemetryCollector:
    """Records per-run successes and failures to feed cooldown state back to Swift."""

    def __init__(self, budget_max_usd: float = 0.0, enable_zdr: bool = False) -> None:
        import threading
        self._lock = threading.Lock()
        self.failed_candidates: List[Dict[str, Any]] = []
        self.used_routes: List[Dict[str, Any]] = []
        self.events: List[str] = []
        self.edited_files: List[str] = []
        self.budget_max_usd: float = max(0.0, float(budget_max_usd or 0.0))
        self.enable_zdr: bool = bool(enable_zdr)
        self.total_usage_usd: float = 0.0
        self.total_cached_tokens: int = 0

    def record_usage(self, prov_kind: str, model: str, input_tok: int, output_tok: int, cached_tok: int = 0) -> float:
        delta = estimate_usage_usd(prov_kind, model, input_tok, output_tok, cached_tok)
        with self._lock:
            self.total_usage_usd += delta
            self.total_cached_tokens += max(0, int(cached_tok or 0))
            return self.total_usage_usd

    def is_budget_exceeded(self) -> bool:
        with self._lock:
            return self.budget_max_usd > 0.0 and self.total_usage_usd >= self.budget_max_usd

    def log_event(self, message: str) -> None:
        with self._lock:
            self.events.append(message[:240])
            if len(self.events) > 200:
                del self.events[:-200]

    def record_edited_file(self, rel_path: str) -> None:
        clean = (rel_path or "").strip()
        if not clean:
            return
        with self._lock:
            if clean not in self.edited_files:
                self.edited_files.append(clean)

    def record_failure(self, prov: ProviderSpec, model: str, error: str, is_fatal: bool) -> None:
        with self._lock:
            self.failed_candidates.append(
                {
                    "provider_kind": prov.kind,
                    "provider_name": prov.name,
                    "model_name": model,
                    "error": error[:240],
                    "is_provider_fatal": is_fatal,
                }
            )

    def record_success(self, prov: ProviderSpec, model: str, used_fallback: bool) -> None:
        with self._lock:
            self.used_routes.append(
                {
                    "provider_kind": prov.kind,
                    "provider_name": prov.name,
                    "model_name": model,
                    "used_fallback": used_fallback,
                }
            )

    def to_dict(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "failed_candidates": list(self.failed_candidates[-24:]),
                "used_routes": list(self.used_routes[-24:]),
            }

SUPPORTED_SWARM_TYPES: List[Dict[str, Any]] = [
    {
        "type": "Auto",
        "label": "Swarms Akıllı Seçim",
        "min_agents": 1,
        "description": "Görev içeriğine ve ajan sayısına göre en uygun Swarms topolojisini seçer.",
    },
    {
        "type": "SequentialWorkflow",
        "label": "Sıralı İş Akışı",
        "min_agents": 1,
        "description": "Ajanlar sırayla çalışır; her ajan bir öncekinin çıktısını devralır.",
    },
    {
        "type": "ConcurrentWorkflow",
        "label": "Eşzamanlı Paralel Akış",
        "min_agents": 1,
        "description": "Tüm ajanlar aynı görevi paralel olarak işler.",
    },
    {
        "type": "HierarchicalSwarm",
        "label": "Hiyerarşik Yönetici Swarm",
        "min_agents": 2,
        "description": "Direktör ajanı görevi alt görevlere böler ve uzman ajanlara dağıtır.",
    },
    {
        "type": "GroupChat",
        "label": "Dinamik Grup Sohbeti",
        "min_agents": 2,
        "description": "Ajanlar çok turlu dinamik tartışma yürütür.",
    },
    {
        "type": "DebateWithJudge",
        "label": "Hakemli Tartışma",
        "min_agents": 2,
        "description": "Savunan/karşıt ajanlar tartışır, hakem ajan nihai kararı verir.",
    },
    {
        "type": "MixtureOfAgents",
        "label": "Mixture of Agents (MOA)",
        "min_agents": 2,
        "description": "Uzman ajanlar paralel yanıt üretir, toplayıcı ajan tek sentez çıkarır.",
    },
    {
        "type": "MajorityVoting",
        "label": "Çoğunluk Oylaması & Uzlaşı",
        "min_agents": 2,
        "description": "Ajanların yanıtlarını değerlendirip uzlaşı kararı üretir.",
    },
    {
        "type": "AgentRearrange",
        "label": "Özel Akış Grafı",
        "min_agents": 2,
        "description": "Özel yönlendirme ifadesiyle (A -> B, C -> D) karma akış çalıştırır.",
    },
    {
        "type": "RoundRobin",
        "label": "Sıralı Tur (Round Robin)",
        "min_agents": 2,
        "description": "Ajanlar sırayla tur bazlı katkı verir.",
    },
    {
        "type": "PlannerWorkerSwarm",
        "label": "Planlayıcı & Çalışanlar",
        "min_agents": 2,
        "description": "Planlayıcı görevleri planlar, çalışan ajanlar uygular.",
    },
    {
        "type": "MultiAgentRouter",
        "label": "Çoklu Ajan Yönlendirici",
        "min_agents": 2,
        "description": "Görevi yeteneklerine göre en uygun uzman ajana yönlendirir.",
    },
]


class ProviderSpec(BaseModel):
    """In-memory provider configuration forwarded per request (never persisted)."""

    kind: str = "custom"
    name: str = "OpenAI Compatible"
    base_url: str = ""
    api_key: str = ""
    auth_style: str = "bearer"
    model_name: str = "deepseek-v4.1-flash"
    fallback_models: List[str] = Field(default_factory=list)
    timeout_seconds: Optional[int] = None


class AgentSpec(BaseModel):
    """Agent specification mapped from ClawOffice OfficeAgent."""

    name: str
    title: str = "Uzman Ajan"
    system_prompt: str = ""
    model_name: str = "deepseek-v4.1-flash"
    temperature: float = 0.25
    role: str = "worker"
    model_selection_mode: str = "lockedWithFallback"
    enable_local_tools: bool = True
    provider: ProviderSpec = Field(default_factory=ProviderSpec)
    fallback_provider: Optional[ProviderSpec] = None
    fallback_providers: List[ProviderSpec] = Field(default_factory=list)
    retry_policy: Optional[Dict[str, Any]] = None


class SwarmRunRequest(BaseModel):
    """Payload accepted by POST /v1/swarm/run."""

    task: str
    swarm_type: str = "Auto"
    max_loops: int = 1
    rearrange_flow: Optional[str] = None
    workspace_path: Optional[str] = None
    allow_local_edits: bool = False
    agents: List[AgentSpec] = Field(default_factory=list)
    director: Optional[AgentSpec] = None
    retry_policy: Optional[Dict[str, Any]] = None
    blackboard_summary: str = ""
    rag_snippets: List[str] = Field(default_factory=list)
    budget_max_usd: float = 0.0
    enable_zdr: bool = False
    run_id: Optional[str] = None


_RUN_ID_RE = re.compile(r"^[A-Za-z0-9_-]{6,64}$")


@dataclass
class RunState:
    """Tracks live and historical swarm executions."""

    run_id: str
    swarm_type: str
    task_preview: str
    agent_names: List[str]
    status: str = "running"
    started_at: float = field(default_factory=time.time)
    duration_ms: int = 0
    final_output: str = ""
    steps: List[Dict[str, Any]] = field(default_factory=list)
    error: Optional[str] = None
    cancelled: bool = False
    telemetry: Optional[SwarmTelemetryCollector] = None
    usage_usd: float = 0.0
    total_cached_tokens: int = 0

    def __post_init__(self) -> None:
        import threading
        self._lock = threading.Lock()

    def to_summary(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "run_id": self.run_id,
                "swarm_type": self.swarm_type,
                "task_preview": self.task_preview,
                "agent_names": list(self.agent_names),
                "status": self.status,
                "duration_ms": self.duration_ms,
                "step_count": len(self.steps),
                "output_preview": self.final_output[:260],
                "error": self.error,
            }


ACTIVE_RUNS: Dict[str, RunState] = {}
RUN_HISTORY: deque[RunState] = deque(maxlen=MAX_RUN_HISTORY)
TOTAL_RUNS = 0


def redact_secrets(text: str, secrets: List[str]) -> str:
    """Scrubs API keys and bearer tokens from diagnostic text."""
    cleaned = text
    for sec in secrets:
        s = (sec or "").strip()
        if len(s) >= 6:
            cleaned = cleaned.replace(s, "***REDACTED***")
    cleaned = re.sub(r"Bearer\s+[A-Za-z0-9._\-]{8,}", "Bearer ***REDACTED***", cleaned)
    return cleaned


def resolve_agy_binary(hint: str = "") -> Optional[str]:
    """Finds executable Antigravity CLI (`agy`) path if installed."""
    candidates = [
        hint.strip(),
        str(Path.home() / ".local/bin/agy"),
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
        "/usr/bin/agy",
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return shutil.which("agy")


class AntigravityCLILLM:
    """Minimal Swarms-compatible LLM adapter calling local `agy` CLI."""

    def __init__(
        self,
        model_name: str,
        system_prompt: str = "",
        bin_hint: str = "",
        cwd: Optional[str] = None,
        allow_local_edits: bool = False,
        timeout_seconds: int = 180,
        cancel_check: Optional[Any] = None,
    ) -> None:
        self.model_name = model_name or "gemini-4-hydrogen-medium"
        self.system_prompt = system_prompt or ""
        self.bin_hint = bin_hint
        self.cwd = cwd if (cwd and os.path.isdir(cwd)) else str(WORKSPACE_DIR)
        self.allow_local_edits = allow_local_edits
        self.timeout_seconds = timeout_seconds
        self.cancel_check = cancel_check
        self.usage: Dict[str, int] = {
            "input_tokens": 0,
            "output_tokens": 0,
            "cached_tokens": 0,
            "reasoning_tokens": 0,
            "total_tokens": 0,
        }
        self.usage_hook = None

    def _format_prompt(self, task: Optional[str], messages: Optional[List[Dict[str, Any]]]) -> str:
        parts: List[str] = []
        if self.system_prompt.strip():
            parts.append(f"[SİSTEM TALİMATI]\n{self.system_prompt.strip()[:12000]}")
        if messages:
            for msg in messages[-12:]:
                role = str(msg.get("role", "user"))
                content = msg.get("content", "")
                if isinstance(content, list):
                    content = "\n".join(
                        str(c.get("text", "")) for c in content if isinstance(c, dict)
                    )
                text = str(content).strip()
                if text and role != "system":
                    parts.append(f"[{role}]: {text[:6000]}")
        if task and str(task).strip():
            parts.append(str(task).strip())
        return "\n\n".join(parts).strip()

    def run(
        self,
        task: Optional[str] = None,
        messages: Optional[List[Dict[str, Any]]] = None,
        **_: Any,
    ) -> str:
        bin_path = resolve_agy_binary(self.bin_hint)
        if not bin_path:
            raise RuntimeError("Antigravity CLI (agy) bulunamadı.")
        prompt = self._format_prompt(task, messages)
        if not prompt:
            raise ValueError("Antigravity CLI için boş istem.")
        args = [
            bin_path,
            "-p",
            prompt,
            "--model",
            self.model_name,
            "--output-format",
            "json",
            "--disable-slash-commands",
            "--dangerously-skip-permissions" if self.allow_local_edits else "--sandbox",
        ]
        env = {k: v for k, v in os.environ.items() if not k.startswith("CLAWOFFICE_")}
        extra_paths = [
            str(Path.home() / ".local/bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        existing_path = env.get("PATH", "")
        env["PATH"] = ":".join(extra_paths + ([existing_path] if existing_path else []))
        if not (env.get("XDG_CACHE_HOME") or "").strip():
            xdg_cache = str(Path.home() / ".cache")
            Path(xdg_cache).mkdir(parents=True, exist_ok=True)
            env["XDG_CACHE_HOME"] = xdg_cache
        import threading

        proc = subprocess.Popen(
            args,
            cwd=self.cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        stdout_buf: List[str] = []
        stderr_buf: List[str] = []
        has_pipes = getattr(proc, "stdout", None) is not None or getattr(proc, "stderr", None) is not None

        def _drain_pipe(pipe: Any, target: List[str]) -> None:
            if pipe is None:
                return
            try:
                target.append(pipe.read() or "")
            except Exception:
                pass
            finally:
                try:
                    pipe.close()
                except Exception:
                    pass

        t_out = threading.Thread(target=_drain_pipe, args=(getattr(proc, "stdout", None), stdout_buf), daemon=True) if has_pipes else None
        t_err = threading.Thread(target=_drain_pipe, args=(getattr(proc, "stderr", None), stderr_buf), daemon=True) if has_pipes else None
        if t_out:
            t_out.start()
        if t_err:
            t_err.start()

        deadline = time.time() + float(max(5, self.timeout_seconds))
        while proc.poll() is None:
            if self.cancel_check and self.cancel_check():
                proc.terminate()
                try:
                    proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                if t_out:
                    t_out.join(timeout=1.0)
                if t_err:
                    t_err.join(timeout=1.0)
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
            if time.time() >= deadline:
                proc.terminate()
                try:
                    proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                if t_out:
                    t_out.join(timeout=1.0)
                if t_err:
                    t_err.join(timeout=1.0)
                raise TimeoutError(f"Antigravity CLI zaman aşımı ({self.timeout_seconds}s)")
            time.sleep(0.1)
        if has_pipes:
            if hasattr(proc, "wait"):
                proc.wait(timeout=2.0)
            if t_out:
                t_out.join(timeout=2.0)
            if t_err:
                t_err.join(timeout=2.0)
            out_str = "".join(stdout_buf)
            err_str = "".join(stderr_buf)
        else:
            out_str, err_str = proc.communicate()
        stdout = (out_str or "").strip()
        if stdout:
            for line in reversed(stdout.splitlines()):
                line = line.strip()
                if line.startswith("{"):
                    try:
                        obj = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    usage_obj = obj.get("usage")
                    if not isinstance(usage_obj, dict) and isinstance(obj.get("result"), dict):
                        usage_obj = obj["result"].get("usage")
                    if isinstance(usage_obj, dict):
                        in_tok = int(usage_obj.get("input_tokens") or usage_obj.get("prompt_tokens") or 0)
                        out_tok = int(usage_obj.get("output_tokens") or usage_obj.get("completion_tokens") or 0)
                        cache_tok = int(usage_obj.get("cache_read_tokens") or usage_obj.get("cached_tokens") or 0)
                        reason_tok = int(usage_obj.get("thinking_tokens") or usage_obj.get("reasoning_tokens") or 0)
                        self.usage["input_tokens"] += in_tok
                        self.usage["output_tokens"] += out_tok
                        self.usage["cached_tokens"] += cache_tok
                        self.usage["reasoning_tokens"] += reason_tok
                        self.usage["total_tokens"] += in_tok + out_tok
                    status = str(obj.get("status") or (obj.get("result", {}).get("status") if isinstance(obj.get("result"), dict) else "") or "").upper()
                    if status and status != "SUCCESS":
                        err_msg = obj.get("error") or obj.get("message") or f"agy CLI durum: {status}"
                        raise RuntimeError(str(err_msg)[:400])
                    if isinstance(obj.get("response"), str) and obj["response"].strip():
                        return obj["response"].strip()
                    res = obj.get("result")
                    if isinstance(res, dict) and isinstance(res.get("response"), str) and res["response"].strip():
                        return res["response"].strip()
                    if status == "SUCCESS":
                        raise RuntimeError("Antigravity CLI boş yanıt döndürdü.")
            if proc.returncode == 0:
                return stdout
        err = (err_str or "").strip() or f"agy çıkış kodu {proc.returncode}"
        raise RuntimeError(err[:400])

    def __call__(self, task: Optional[str] = None, **kwargs: Any) -> str:
        return self.run(task=task, **kwargs)


def _normalize_provider_for_swarms(spec: AgentSpec) -> ProviderSpec:
    """Selects an HTTP-compatible provider when primary lacks HTTP config."""
    primary = spec.provider
    if primary.kind == "antigravityCLI":
        if resolve_agy_binary(primary.base_url):
            return primary
        if spec.fallback_provider and spec.fallback_provider.base_url:
            return spec.fallback_provider
    return primary


def build_extra_headers(prov: ProviderSpec) -> Dict[str, str]:
    """Builds provider-specific HTTP auth/routing headers for LiteLLM."""
    key = (prov.api_key or "").strip()
    headers: Dict[str, str] = {}
    if prov.auth_style == "bearerAndXApiKey" and key:
        headers["Authorization"] = f"Bearer {key}"
        headers["X-API-Key"] = key
    elif prov.auth_style == "xApiKey" and key:
        headers["X-API-Key"] = key
    elif prov.auth_style == "bearer" and key:
        headers["Authorization"] = f"Bearer {key}"
    if prov.kind == "openRouter":
        headers["HTTP-Referer"] = "https://clawoffice.local"
        headers["X-Title"] = "ClawOffice Swarms"
    return headers


def map_role(title: str, explicit_role: str) -> str:
    """Maps ClawOffice agent title to Swarms literal role."""
    valid_roles = {
        "supervisor", "director", "boss", "generator", "evaluator", "revisor",
        "worker", "manager", "team-leader", "team-manager", "team-lead",
        "researcher", "analyst", "architect", "developer", "tester", "qa",
        "designer", "product-owner", "scrum-master", "coordinator", "mentor",
        "trainer", "consultant", "specialist", "expert", "strategist",
        "planner", "executor", "reviewer", "auditor",
    }
    if explicit_role in valid_roles:
        return explicit_role
    low = (title or "").lower()
    if any(k in low for k in ("mimar", "architect")):
        return "architect"
    if any(k in low for k in ("direktör", "director", "lider", "lead")):
        return "director"
    if any(k in low for k in ("denet", "audit", "güvenlik")):
        return "auditor"
    if re.search(r"\bqa\b", low) or "test" in low:
        return "qa"
    if any(k in low for k in ("tasar", "design")) or re.search(r"\b(ui|ux)\b", low):
        return "designer"
    if any(k in low for k in ("araştır", "research")):
        return "researcher"
    if any(k in low for k in ("kod", "yazılım", "developer", "swift", "engineer")):
        return "developer"
    return "specialist"


def _is_provider_fatal_error(exc: Exception) -> bool:
    """Returns True when an error applies to the entire provider (auth/network), not a single model."""
    low = str(exc).lower()
    markers = (
        "authentication", "401", "403", "unauthorized", "invalid token",
        "api key", "sign in again", "connectionerror", "connecterror",
        "name or service not known", "nodename nor servname", "connection refused",
        "failed to establish a new connection", "ssl", "certificate",
    )
    return any(m in low for m in markers)


def _is_non_retryable_model_error(exc: Exception) -> bool:
    """Returns True when retrying the exact same model wastes latency/backoff instead of failing over."""
    low = str(exc).lower()
    if re.search(r"(?<!\d)(400|404|429)(?!\d)", low):
        return True
    markers = (
        "resource_exhausted", "individual quota reached", "quota",
        "rate limit", "ratelimiterror", "too many requests",
        "model_not_found", "not found", "invalid model",
        "boş içerik döndürdü", "boş choices yanıtı", "boş çıktı döndürdü",
        "context length", "maximum context", "token limit",
    )
    return any(m in low for m in markers)


def _strip_think_tags(text: str) -> str:
    """Removes inline <think>...</think> blocks so reasoning-only outputs are caught cleanly."""
    cleaned = re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL)
    if "<think>" in cleaned:
        cleaned = cleaned.split("<think>", 1)[0]
    return cleaned.strip()


def _provider_candidates_for_spec(spec: AgentSpec) -> List[Tuple[ProviderSpec, str]]:
    """Builds ordered `(ProviderSpec, model_name)` failover chain without mixing provider catalogs."""
    candidates: List[Tuple[ProviderSpec, str]] = []
    seen_pairs: set[Tuple[str, str, str]] = set()

    def add_candidate(prov: ProviderSpec, model: str) -> None:
        m = (model or "").strip()
        if not m:
            return
        if prov.kind == "antigravityCLI" and not resolve_agy_binary(prov.base_url):
            return
        if prov.kind != "antigravityCLI" and not (prov.base_url or "").strip():
            return
        key = (prov.kind, prov.base_url.strip().rstrip("/"), m)
        if key not in seen_pairs:
            seen_pairs.add(key)
            candidates.append((prov, m))

    primary = spec.provider
    primary_model = (spec.model_name or primary.model_name or "deepseek-v4.1-flash").strip()
    add_candidate(primary, primary_model)
    if getattr(spec, "model_selection_mode", "lockedWithFallback") == "locked":
        return candidates
    for m in primary.fallback_models:
        add_candidate(primary, m)

    fb_list: List[ProviderSpec] = []
    if spec.fallback_provider is not None:
        fb_list.append(spec.fallback_provider)
    fb_list.extend(spec.fallback_providers)

    for fb_prov in fb_list:
        fb_primary = (fb_prov.model_name or "").strip()
        if fb_primary:
            add_candidate(fb_prov, fb_primary)
        for m in fb_prov.fallback_models:
            add_candidate(fb_prov, m)

    return candidates


import threading as _bridge_threading

_FILE_LOCKS_GUARD = _bridge_threading.Lock()
WORKSPACE_FILE_LOCKS: Dict[str, _bridge_threading.Lock] = {}


def _get_file_lock(canonical_path: str) -> _bridge_threading.Lock:
    with _FILE_LOCKS_GUARD:
        lk = WORKSPACE_FILE_LOCKS.get(canonical_path)
        if lk is None:
            lk = _bridge_threading.Lock()
            WORKSPACE_FILE_LOCKS[canonical_path] = lk
        return lk


_BLOCKED_BRIDGE_FILENAMES = {
    ".secrets.key",
    ".secrets.vault",
    ".auth-token",
    "mac-control.token",
    "config-journal-fingerprint.key",
    "config-v4.json",
    "openclaw.json",
    "device.json",
    "device-auth.json",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    ".netrc",
    ".git-credentials",
}

_BLOCKED_BRIDGE_DIRS = {".git", ".ssh", ".gnupg", ".aws", ".kube"}
_SEARCH_SKIP_DIRS = {
    "node_modules", "build", "DerivedData", "Pods", "Carthage", "venv", "__pycache__",
    "dist", "target", ".build", ".venv", "Library", "Temp", "obj",
}


def _safe_resolve_workspace_path(workspace_path: str, rel_path: str) -> Optional[Path]:
    clean_ws = (workspace_path or "").strip()
    clean_rel = (rel_path or "").strip()
    if not clean_ws or not clean_rel or clean_rel.startswith("/") or "\0" in clean_rel:
        return None
    try:
        ws_root = Path(clean_ws).resolve()
        candidate = (ws_root / clean_rel).resolve()
        if not (candidate == ws_root or candidate.is_relative_to(ws_root)):
            return None
        rel_parts = [part.lower() for part in candidate.relative_to(ws_root).parts]
        if any(part in _BLOCKED_BRIDGE_DIRS for part in rel_parts):
            return None
        if candidate.name.lower() in _BLOCKED_BRIDGE_FILENAMES:
            return None
        return candidate
    except Exception:
        return None


def _strip_fences_for_tool_scan(raw: str) -> str:
    out_lines: List[str] = []
    in_fence = False
    for ln in raw.splitlines():
        st = ln.lstrip()
        if st.startswith("```") or st.startswith("~~~"):
            in_fence = not in_fence
            continue
        if not in_fence:
            out_lines.append(ln)
    return "\n".join(out_lines)


def _extract_bridge_tool_calls(text: str) -> List[Tuple[str, str]]:
    scannable = _strip_fences_for_tool_scan(text)
    calls: List[Tuple[str, str]] = []
    for m in re.finditer(r'<tool\s+name="([a-zA-Z0-9_-]+)"[^>]*>(.*?)</tool>', scannable, flags=re.DOTALL):
        name = m.group(1).strip().lower()
        arg = m.group(2).strip()
        if name:
            calls.append((name, arg))
    return calls


def _strip_bridge_tool_tags(text: str) -> str:
    cleaned = re.sub(r'<tool\s+name="[a-zA-Z0-9_-]+"[^>]*>.*?</tool>', "", text, flags=re.DOTALL)
    return cleaned.strip()


def _execute_bridge_local_tool(
    name: str,
    argument: str,
    workspace_path: str,
    allow_local_edits: bool,
    telemetry: Optional[SwarmTelemetryCollector],
) -> str:
    ws_root = Path(workspace_path).resolve()
    if name == "list_dir":
        sub = argument.strip() or "."
        target = ws_root if sub == "." else _safe_resolve_workspace_path(workspace_path, sub)
        if target is None or not target.is_dir():
            return f"Hata: Geçersiz dizin yolu: {sub}"
        items = sorted(p.name + ("/" if p.is_dir() else "") for p in target.iterdir() if not p.name.startswith("."))
        return "\n".join(items[:120]) or "(boş dizin)"

    if name == "read_file":
        parts = argument.split("|||")
        target = _safe_resolve_workspace_path(workspace_path, parts[0])
        if target is None or not target.is_file():
            return f"Hata: Dosya bulunamadı veya yetkisiz yol: {parts[0]}"
        lines = target.read_text(encoding="utf-8", errors="replace").splitlines()
        start = int(parts[1]) if len(parts) > 1 and parts[1].strip().isdigit() else 1
        end = int(parts[2]) if len(parts) > 2 and parts[2].strip().isdigit() else min(len(lines), start + 199)
        s_idx = max(0, start - 1)
        e_idx = min(len(lines), end)
        return "\n".join(f"{i + 1}: {lines[i]}" for i in range(s_idx, e_idx))[:12000]

    if name == "search_code":
        query = argument.strip()
        if not query:
            return "Hata: Boş arama sorgusu."
        hits: List[str] = []
        q_low = query.lower()
        scanned = 0
        for dirpath, dirnames, filenames in os.walk(ws_root):
            dirnames[:] = sorted(
                d for d in dirnames
                if not d.startswith(".") and d not in _SEARCH_SKIP_DIRS
            )
            for fname in sorted(filenames):
                if fname.startswith("."):
                    continue
                p = Path(dirpath) / fname
                try:
                    if not p.is_file() or p.stat().st_size > 1_000_000:
                        continue
                    content = p.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                scanned += 1
                if "\x00" in content[:1024]:
                    continue
                if q_low in content.lower():
                    for idx, ln in enumerate(content.splitlines(), start=1):
                        if q_low in ln.lower():
                            hits.append(f"{p.relative_to(ws_root)}:{idx}: {ln.strip()[:140]}")
                            if len(hits) >= 40:
                                return "\n".join(hits)
                if scanned >= 5000:
                    return "\n".join(hits) or "Eşleşme bulunamadı (5000 dosya tarandı, sınır)."
        return "\n".join(hits) or "Eşleşme bulunamadı."

    if name in ("write_file", "patch_file"):
        if not allow_local_edits:
            return "Güvenlik engeli: Dosya yazma izni kapalı."
        parts = argument.split("|||")
        rel = parts[0].strip()
        target = _safe_resolve_workspace_path(workspace_path, rel)
        if target is None or target == ws_root:
            return f"Güvenlik engeli: Geçersiz hedef yolu: {rel}"
        lk = _get_file_lock(str(target))
        with lk:
            if name == "write_file":
                if len(parts) < 2:
                    return "Hata: write_file formatı `yol|||icerik` olmalı."
                content = "|||".join(parts[1:])
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content, encoding="utf-8")
            else:
                if len(parts) < 3 or not target.is_file():
                    return "Hata: patch_file hedefi yok veya format `yol|||eski|||yeni` değil."
                old_txt = parts[1]
                new_txt = "|||".join(parts[2:])
                cur = target.read_text(encoding="utf-8")
                if old_txt not in cur:
                    return f"Hata: `{rel}` içinde eşleşen eski blok bulunamadı."
                target.write_text(cur.replace(old_txt, new_txt, 1), encoding="utf-8")
        if telemetry is not None:
            telemetry.record_edited_file(rel)
        return f"Başarılı: `{rel}` güncellendi."

    return f"Swarms bridge yerel araç `{name}` desteklemiyor."


def _is_anthropic_provider(prov: ProviderSpec) -> bool:
    low_url = (prov.base_url or "").lower()
    low_name = (prov.name or "").lower()
    return prov.kind in ("claude", "anthropic") or "anthropic.com" in low_url or (prov.auth_style == "xApiKey" and "claude" in low_name)


def _is_openai_responses_provider(prov: ProviderSpec) -> bool:
    low_url = (prov.base_url or "").lower()
    return prov.kind == "openai" or "api.openai.com" in low_url


def _is_gemini_provider(prov: ProviderSpec) -> bool:
    low_url = (prov.base_url or "").lower()
    return (prov.kind == "gemini" or "generativelanguage.googleapis.com" in low_url) and "/openai" not in low_url


_DEFAULT_MODEL_RATES_USD_PER_M: List[Tuple[str, float, float, float]] = [
    (":free", 0.0, 0.0, 1.0),
    ("-free", 0.0, 0.0, 1.0),
    ("big-pickle", 0.0, 0.0, 1.0),
    ("openai-fast", 0.0, 0.0, 1.0),
    ("claude-opus", 15.0, 75.0, 0.10),
    ("claude-sonnet", 3.0, 15.0, 0.10),
    ("claude-haiku", 0.80, 4.0, 0.10),
    ("gpt-5", 1.75, 7.0, 0.25),
    ("gpt-4o-mini", 0.15, 0.60, 0.50),
    ("gpt-4o", 2.50, 10.0, 0.50),
    ("gemini-2.5-pro", 1.25, 10.0, 0.25),
    ("gemini-2.5-flash", 0.15, 0.60, 0.25),
    ("deepseek", 0.27, 1.10, 0.25),
]


def estimate_usage_usd(prov_kind: str, model: str, input_tok: int, output_tok: int, cached_tok: int = 0) -> float:
    if prov_kind in ("evren", "antigravityCLI", "nvidia", "cloudflare", "zai", "cerebras", "sambanova", "huggingface", "cohere", "pollinations", "ovhcloud"):
        return 0.0
    low = (model or "").lower()
    in_rate, out_rate, cache_mult = 1.0, 4.0, 0.5
    for pat, ir, orate, cm in _DEFAULT_MODEL_RATES_USD_PER_M:
        if pat in low:
            in_rate, out_rate, cache_mult = ir, orate, cm
            break
    clamped_cached = min(max(0, cached_tok), max(0, input_tok))
    uncached = max(0, input_tok - clamped_cached)
    return round(
        (uncached / 1_000_000.0) * in_rate
        + (clamped_cached / 1_000_000.0) * in_rate * cache_mult
        + (max(0, output_tok) / 1_000_000.0) * out_rate,
        6,
    )


def _extract_bridge_artifacts(steps: List[Dict[str, Any]], final_output: str) -> List[Dict[str, str]]:
    supported = {"mermaid", "mmd", "html", "htm", "svg", "chart", "echarts"}
    collected: List[Dict[str, str]] = []
    seen: set[str] = set()
    sources: List[Tuple[str, str]] = [(str(s.get("agent_name", "Swarms")), str(s.get("output", ""))) for s in steps]
    if final_output:
        sources.append(("Swarms", final_output))
    for agent_name, text in sources:
        for m in re.finditer(r"```([a-zA-Z0-9_-]+)\s*\n(.*?)\n```", text, flags=re.DOTALL):
            lang = m.group(1).strip().lower()
            body = m.group(2).strip()
            if lang not in supported or len(body) < 18 or body in seen:
                continue
            seen.add(body)
            norm_kind = "mermaid" if lang in ("mermaid", "mmd") else ("chart" if lang in ("chart", "echarts") else ("svg" if lang == "svg" else "html"))
            collected.append({"kind": norm_kind, "source": body, "agent_name": agent_name})
    return collected


class ResilientSwarmsLLM:
    """Swarms-compatible LLM adapter with cross-provider failover, cooldowns, and empty-output protection."""

    def __init__(
        self,
        spec: AgentSpec,
        workspace_path: Optional[str] = None,
        allow_local_edits: bool = False,
        timeout_seconds: int = 90,
        telemetry: Optional[SwarmTelemetryCollector] = None,
        cancel_check: Optional[Any] = None,
        retry_policy: Optional[Dict[str, Any]] = None,
    ) -> None:
        self.spec = spec
        self.workspace_path = workspace_path
        self.allow_local_edits = allow_local_edits
        self.timeout_seconds = timeout_seconds
        self.telemetry = telemetry
        self.cancel_check = cancel_check
        self.retry_policy = retry_policy or {"max_attempts": 1, "initial_delay": 1, "multiplier": 2}
        self.enable_zdr = bool(getattr(telemetry, "enable_zdr", False))
        self.candidates = _provider_candidates_for_spec(spec)
        self.model_name = (
            self.candidates[0][1]
            if self.candidates
            else (spec.model_name or spec.provider.model_name or "deepseek-v4.1-flash")
        )
        self.last_used_model = self.model_name
        self.last_used_provider = spec.provider.name
        self.usage: Dict[str, int] = {
            "input_tokens": 0,
            "output_tokens": 0,
            "cached_tokens": 0,
            "reasoning_tokens": 0,
            "total_tokens": 0,
        }
        self.usage_hook = None

    def _record_usage(self, prov: ProviderSpec, model: str, in_tok: int, out_tok: int, cache_tok: int = 0) -> None:
        self.usage["input_tokens"] += in_tok
        self.usage["output_tokens"] += out_tok
        self.usage["cached_tokens"] += cache_tok
        self.usage["total_tokens"] += in_tok + out_tok
        if self.telemetry is not None:
            self.telemetry.record_usage(prov.kind, model, in_tok, out_tok, cache_tok)

    def _abort_if_stopped_or_over_budget(self) -> None:
        if self.cancel_check and self.cancel_check():
            raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
        if self.telemetry is not None and self.telemetry.is_budget_exceeded():
            raise SwarmCancelledError(
                f"BudgetGuard sınırı aşıldı (${self.telemetry.total_usage_usd:.4f} >= ${self.telemetry.budget_max_usd:.2f})."
            )

    def _call_http_provider(
        self,
        prov: ProviderSpec,
        model: str,
        task: Optional[str],
        messages: Optional[List[Dict[str, Any]]],
    ) -> str:
        return _run_interruptible(
            lambda: self._call_http_provider_sync(prov, model, task, messages),
            cancel_check=self.cancel_check,
        )

    def _call_http_provider_sync(
        self,
        prov: ProviderSpec,
        model: str,
        task: Optional[str],
        messages: Optional[List[Dict[str, Any]]],
    ) -> str:
        import litellm

        sys_prompt = (self.spec.system_prompt or "").strip() or f"Sen {self.spec.name} ({self.spec.title}) uzman ajansın."
        chat_messages: List[Dict[str, str]] = [{"role": "system", "content": sys_prompt}]
        if messages:
            for msg in messages[-16:]:
                role = str(msg.get("role", "user")).strip() or "user"
                if role == "system":
                    continue
                content = msg.get("content", "")
                if isinstance(content, list):
                    content = "\n".join(str(c.get("text", "")) for c in content if isinstance(c, dict))
                text = str(content).strip()
                if text:
                    chat_messages.append({"role": role if role in ("user", "assistant") else "user", "content": text})
        if task and str(task).strip():
            if not chat_messages or chat_messages[-1].get("content") != str(task).strip():
                chat_messages.append({"role": "user", "content": str(task).strip()})

        base_url = prov.base_url.strip().rstrip("/")
        api_key = (prov.api_key or "").strip() or "sk-local-none"
        headers = build_extra_headers(prov)
        temp = max(0.0, min(2.0, float(self.spec.temperature)))

        if _is_anthropic_provider(prov):
            import urllib.request
            import urllib.error

            anth_msgs: List[Dict[str, str]] = []
            for cm in chat_messages:
                if cm["role"] == "system":
                    continue
                r = "assistant" if cm["role"] == "assistant" else "user"
                if anth_msgs and anth_msgs[-1]["role"] == r:
                    anth_msgs[-1]["content"] += "\n\n" + cm["content"]
                else:
                    anth_msgs.append({"role": r, "content": cm["content"]})
            if not anth_msgs or anth_msgs[0]["role"] == "assistant":
                anth_msgs.insert(0, {"role": "user", "content": "."})
            system_val: Any = (
                [{"type": "text", "text": sys_prompt, "cache_control": {"type": "ephemeral"}}]
                if len(sys_prompt) > 1024
                else sys_prompt
            )
            payload_obj: Dict[str, Any] = {
                "model": model,
                "max_tokens": 8192,
                "temperature": temp,
                "system": system_val,
                "messages": anth_msgs,
            }
            req_headers = {
                "Content-Type": "application/json",
                "x-api-key": api_key,
                "anthropic-version": "2023-06-01",
                "anthropic-beta": "prompt-caching-2024-07-31",
            }
            req_url = f"{base_url}/messages" if base_url.endswith("/v1") else f"{base_url}/v1/messages"
            http_req = urllib.request.Request(
                req_url,
                data=json.dumps(payload_obj).encode("utf-8"),
                headers=req_headers,
                method="POST",
            )
            timeout_val = float(prov.timeout_seconds or self.timeout_seconds or 55)
            with urllib.request.urlopen(http_req, timeout=timeout_val) as resp:
                body_obj = json.loads(resp.read().decode("utf-8"))
            if body_obj.get("type") == "error" or body_obj.get("error"):
                raise RuntimeError(f"{prov.name}/{model}: Anthropic hata: {body_obj.get('error')}")
            text_parts = [
                str(b.get("text", ""))
                for b in (body_obj.get("content") or [])
                if isinstance(b, dict) and b.get("type") == "text" and b.get("text")
            ]
            cleaned = _strip_think_tags("\n".join(text_parts))
            if not cleaned:
                raise RuntimeError(f"{prov.name}/{model}: Anthropic boş içerik döndürdü")
            u_obj = body_obj.get("usage") or {}
            self._record_usage(
                prov,
                model,
                int(u_obj.get("input_tokens") or 0),
                int(u_obj.get("output_tokens") or 0),
                int(u_obj.get("cache_read_input_tokens") or 0),
            )
            return cleaned

        if _is_openai_responses_provider(prov):
            import urllib.request

            oai_inputs: List[Dict[str, Any]] = []
            for cm in chat_messages:
                if cm["role"] == "system":
                    continue
                role = "assistant" if cm["role"] == "assistant" else "user"
                t_type = "output_text" if role == "assistant" else "input_text"
                oai_inputs.append({"role": role, "content": [{"type": t_type, "text": cm["content"]}]})
            if not oai_inputs:
                oai_inputs.append({"role": "user", "content": [{"type": "input_text", "text": "."}]})
            low_m = model.lower()
            is_o = low_m.startswith(("o1", "o3", "o4"))
            payload_obj: Dict[str, Any] = {
                "model": model,
                "instructions": sys_prompt,
                "input": oai_inputs,
                "store": False,
                "max_output_tokens": 8192,
            }
            if not is_o:
                payload_obj["temperature"] = temp
            req_url = f"{base_url}/responses" if base_url.endswith("/v1") else f"{base_url}/v1/responses"
            http_req = urllib.request.Request(
                req_url,
                data=json.dumps(payload_obj).encode("utf-8"),
                headers={"Content-Type": "application/json", "Authorization": f"Bearer {api_key}"},
                method="POST",
            )
            timeout_val = float(prov.timeout_seconds or self.timeout_seconds or 55)
            with urllib.request.urlopen(http_req, timeout=timeout_val) as resp:
                body_obj = json.loads(resp.read().decode("utf-8"))
            if body_obj.get("error"):
                raise RuntimeError(f"{prov.name}/{model}: OpenAI hata: {body_obj.get('error')}")
            texts: List[str] = []
            for item in (body_obj.get("output") or []):
                if isinstance(item, dict) and item.get("type") == "message":
                    for part in (item.get("content") or []):
                        if isinstance(part, dict) and part.get("type") == "output_text" and part.get("text"):
                            texts.append(str(part["text"]))
            if not texts and body_obj.get("output_text"):
                texts.append(str(body_obj["output_text"]))
            cleaned = _strip_think_tags("\n".join(texts))
            if not cleaned:
                raise RuntimeError(f"{prov.name}/{model}: OpenAI Responses boş içerik döndürdü")
            u_obj = body_obj.get("usage") or {}
            self._record_usage(
                prov,
                model,
                int(u_obj.get("input_tokens") or 0),
                int(u_obj.get("output_tokens") or 0),
                int((u_obj.get("input_tokens_details") or {}).get("cached_tokens") or 0),
            )
            return cleaned

        if _is_gemini_provider(prov):
            import urllib.request

            g_contents: List[Dict[str, Any]] = []
            for cm in chat_messages:
                if cm["role"] == "system":
                    continue
                role = "model" if cm["role"] == "assistant" else "user"
                g_contents.append({"role": role, "parts": [{"text": cm["content"]}]})
            if not g_contents:
                g_contents.append({"role": "user", "parts": [{"text": "."}]})
            clean_m = model[len("models/"):] if model.startswith("models/") else model
            payload_obj = {
                "systemInstruction": {"parts": [{"text": sys_prompt}]},
                "contents": g_contents,
                "generationConfig": {"temperature": temp, "maxOutputTokens": 8192},
            }
            req_url = f"{base_url}/models/{clean_m}:generateContent"
            http_req = urllib.request.Request(
                req_url,
                data=json.dumps(payload_obj).encode("utf-8"),
                headers={"Content-Type": "application/json", "x-goog-api-key": api_key},
                method="POST",
            )
            timeout_val = float(prov.timeout_seconds or self.timeout_seconds or 55)
            with urllib.request.urlopen(http_req, timeout=timeout_val) as resp:
                body_obj = json.loads(resp.read().decode("utf-8"))
            if body_obj.get("error"):
                raise RuntimeError(f"{prov.name}/{model}: Gemini hata: {body_obj.get('error')}")
            cands = body_obj.get("candidates") or []
            parts = ((cands[0].get("content") or {}).get("parts") or []) if cands else []
            texts = [str(p.get("text", "")) for p in parts if isinstance(p, dict) and p.get("text") and not p.get("thought")]
            cleaned = _strip_think_tags("\n".join(texts))
            if not cleaned:
                raise RuntimeError(f"{prov.name}/{model}: Gemini boş içerik döndürdü")
            um = body_obj.get("usageMetadata") or {}
            self._record_usage(
                prov,
                model,
                int(um.get("promptTokenCount") or 0),
                int(um.get("candidatesTokenCount") or 0),
                int(um.get("cachedContentTokenCount") or 0),
            )
            return cleaned

        self._abort_if_stopped_or_over_budget()
        extra_kwargs: Dict[str, Any] = {}
        if self.enable_zdr and "openrouter" in base_url.lower():
            extra_kwargs["extra_body"] = {"provider": {"data_collection": "deny"}}

        resp = litellm.completion(
            model=model,
            messages=chat_messages,
            custom_llm_provider="openai",
            api_base=base_url,
            api_key=api_key,
            extra_headers=headers or None,
            temperature=temp,
            max_tokens=8192,
            timeout=prov.timeout_seconds or self.timeout_seconds,
            drop_params=True,
            num_retries=0,
            stream=True,
            stream_options={"include_usage": True},
            **extra_kwargs,
        )
        raw_content = ""
        usage_obj = None
        if hasattr(resp, "choices"):
            choices = getattr(resp, "choices", None) or []
            if not choices:
                raise RuntimeError(f"{prov.name}/{model}: boş choices yanıtı")
            msg_obj = getattr(choices[0], "message", None)
            raw_content = str(getattr(msg_obj, "content", None) or "")
            usage_obj = getattr(resp, "usage", None)
        else:
            parts: List[str] = []
            try:
                for chunk in resp:
                    self._abort_if_stopped_or_over_budget()
                    c_usage = chunk.get("usage") if isinstance(chunk, dict) else getattr(chunk, "usage", None)
                    if c_usage is not None:
                        usage_obj = c_usage
                    choices = (chunk.get("choices") if isinstance(chunk, dict) else getattr(chunk, "choices", None)) or []
                    if not choices:
                        continue
                    c0 = choices[0]
                    delta = c0.get("delta") if isinstance(c0, dict) else getattr(c0, "delta", None)
                    if delta is not None:
                        piece = delta.get("content") if isinstance(delta, dict) else getattr(delta, "content", None)
                        if piece:
                            parts.append(str(piece))
            finally:
                close_fn = getattr(resp, "close", None)
                if callable(close_fn):
                    try:
                        close_fn()
                    except Exception:
                        pass
            self._abort_if_stopped_or_over_budget()
            raw_content = "".join(parts)

        cleaned = _strip_think_tags(raw_content)
        if not cleaned:
            raise RuntimeError(f"{prov.name}/{model}: model boş içerik döndürdü (yalnızca reasoning veya boş)")

        if usage_obj is not None:
            if isinstance(usage_obj, dict):
                p_tokens = int(usage_obj.get("prompt_tokens") or 0)
                c_tokens = int(usage_obj.get("completion_tokens") or 0)
                p_details = usage_obj.get("prompt_tokens_details") or {}
                cached_tok = int((p_details.get("cached_tokens") if isinstance(p_details, dict) else 0) or 0)
            else:
                p_tokens = int(getattr(usage_obj, "prompt_tokens", 0) or 0)
                c_tokens = int(getattr(usage_obj, "completion_tokens", 0) or 0)
                p_details = getattr(usage_obj, "prompt_tokens_details", None)
                cached_tok = int((getattr(p_details, "cached_tokens", 0) if p_details is not None else 0) or 0)
            self._record_usage(prov, model, p_tokens, c_tokens, cached_tok)
        return cleaned

    def _call_http_with_workspace_tools(
        self,
        prov: ProviderSpec,
        model: str,
        task: Optional[str],
        messages: Optional[List[Dict[str, Any]]],
    ) -> str:
        ws = (self.workspace_path or "").strip()
        working_msgs = list(messages or [])
        if task and str(task).strip():
            if not working_msgs or str(working_msgs[-1].get("content", "")).strip() != str(task).strip():
                working_msgs.append({"role": "user", "content": str(task).strip()})

        self._abort_if_stopped_or_over_budget()
        out = self._call_http_provider(prov, model, task=None if working_msgs else task, messages=working_msgs)
        if not getattr(self.spec, "enable_local_tools", True) or not ws or not os.path.isdir(ws):
            return out

        for _loop in range(4):
            calls = _extract_bridge_tool_calls(out)
            if not calls:
                return out
            batch = calls[:6]
            read_only_names = {"list_dir", "read_file", "search_code"}
            tool_outputs_by_idx: Dict[int, str] = {}
            read_indices = [i for i, (tn, _) in enumerate(batch) if tn in read_only_names]
            if len(read_indices) > 1:
                from concurrent.futures import ThreadPoolExecutor

                with ThreadPoolExecutor(max_workers=min(6, len(read_indices))) as pool:
                    futures = {
                        i: pool.submit(
                            _execute_bridge_local_tool,
                            batch[i][0],
                            batch[i][1],
                            ws,
                            self.allow_local_edits,
                            self.telemetry,
                        )
                        for i in read_indices
                    }
                    for i, fut in futures.items():
                        self._abort_if_stopped_or_over_budget()
                        t_name = batch[i][0]
                        tool_outputs_by_idx[i] = f"[{t_name}]:\n{fut.result()}"
            for i, (t_name, t_arg) in enumerate(batch):
                if i in tool_outputs_by_idx:
                    continue
                self._abort_if_stopped_or_over_budget()
                res_txt = _execute_bridge_local_tool(t_name, t_arg, ws, self.allow_local_edits, self.telemetry)
                tool_outputs_by_idx[i] = f"[{t_name}]:\n{res_txt}"
            tool_outputs = [tool_outputs_by_idx[i] for i in range(len(batch))]
            self._abort_if_stopped_or_over_budget()
            working_msgs.append({"role": "assistant", "content": out})
            working_msgs.append({"role": "user", "content": "[YEREL ARAÇ ÇIKTILARI]:\n" + "\n\n".join(tool_outputs) + "\n\nŞimdi bulgulara göre nihai yanıtını ver veya gereken sıradaki aracı çağır."})
            out = self._call_http_provider(prov, model, task=None, messages=working_msgs)

        cleaned_final = _strip_bridge_tool_tags(out)
        return cleaned_final or out

    def run(
        self,
        task: Optional[str] = None,
        messages: Optional[List[Dict[str, Any]]] = None,
        **_: Any,
    ) -> str:
        if not self.candidates:
            raise RuntimeError(f"{self.spec.name} için geçerli sağlayıcı/model adayı bulunamadı.")

        respect_primary = getattr(self.spec, "model_selection_mode", "lockedWithFallback") != "auto"
        ordered = RUNTIME_TRACKER.order_candidates(self.candidates, respect_primary_order=respect_primary)
        failed_providers: set[Tuple[str, str]] = set()
        errors: List[str] = []
        secrets = [p.api_key for p, _ in ordered]
        sys_prompt = (self.spec.system_prompt or "").strip() or f"Sen {self.spec.name} ({self.spec.title}) uzman ajansın."

        policy = self.retry_policy if isinstance(self.retry_policy, dict) else {}
        raw_attempts = policy.get("max_attempts", policy.get("max_retries", policy.get("maxRetries", 1)))
        max_attempts = max(1, min(3, int(raw_attempts or 1)))
        initial_delay = max(0.05, float(policy.get("initial_delay", policy.get("initialDelay", 0.5)) or 0.5))
        multiplier = max(1.0, float(policy.get("multiplier", 2.0) or 2.0))

        for idx, (prov, model) in enumerate(ordered):
            self._abort_if_stopped_or_over_budget()
            prov_key = (prov.kind, prov.base_url.strip().rstrip("/"))
            if prov_key in failed_providers:
                continue

            has_alt_provider = any(
                (alt_p.kind, alt_p.base_url.strip().rstrip("/")) != prov_key
                and (alt_p.kind, alt_p.base_url.strip().rstrip("/")) not in failed_providers
                and not RUNTIME_TRACKER.is_cooled(alt_p, alt_m)
                for alt_p, alt_m in ordered[idx + 1:]
            )
            if respect_primary:
                # Honor user-selected model: wait for its concurrency slot before falling back
                slot_wait = min(18.0, max(4.0, float(self.timeout_seconds) * 0.35))
            else:
                slot_wait = 0.25 if has_alt_provider else min(12.0, max(2.0, float(self.timeout_seconds) * 0.25))
            if not RUNTIME_TRACKER.acquire_provider_slot(
                prov,
                model,
                max_wait=slot_wait,
                cancel_check=self.cancel_check,
            ):
                errors.append(f"{prov.name}/{model}: eşzamanlı istek sınırı dolu")
                continue

            current_delay = initial_delay
            lease = _SlotLease(prov, model)
            prev_lease = getattr(_LEASE_CTX, "lease", None)
            _LEASE_CTX.lease = lease
            try:
                for attempt in range(max_attempts):
                    self._abort_if_stopped_or_over_budget()
                    try:
                        if prov.kind == "antigravityCLI":
                            cli = AntigravityCLILLM(
                                model_name=model,
                                system_prompt=sys_prompt,
                                bin_hint=prov.base_url,
                                cwd=self.workspace_path,
                                allow_local_edits=self.allow_local_edits,
                                timeout_seconds=max(90, self.timeout_seconds),
                                cancel_check=self.cancel_check,
                            )
                            out = _strip_think_tags(cli.run(task=task, messages=messages))
                            if not out:
                                raise RuntimeError("Antigravity CLI boş çıktı döndürdü")
                        else:
                            out = self._call_http_with_workspace_tools(prov, model, task=task, messages=messages)

                        if out:
                            RUNTIME_TRACKER.mark_success(prov, model)
                            self.last_used_model = model
                            self.last_used_provider = prov.name
                            self.model_name = model
                            if self.telemetry is not None:
                                did_fallback = (
                                    prov.name != self.spec.provider.name
                                    or model != self.spec.model_name
                                )
                                self.telemetry.record_success(prov, model, used_fallback=did_fallback)
                            return out
                        raise RuntimeError(f"{prov.name}/{model}: boş yanıt döndü")
                    except SwarmCancelledError:
                        raise
                    except Exception as exc:
                        if _is_cancelled_error(exc, self.cancel_check):
                            raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
                        is_fatal = RUNTIME_TRACKER.mark_failure(prov, model, exc)
                        if is_fatal or _is_non_retryable_model_error(exc) or attempt == max_attempts - 1:
                            err_safe = redact_secrets(str(exc), secrets)
                            errors.append(f"{prov.name}/{model}: {err_safe}")
                            if self.telemetry is not None:
                                self.telemetry.record_failure(prov, model, err_safe, is_fatal)
                            if is_fatal:
                                failed_providers.add(prov_key)
                            break
                        if self.telemetry is not None:
                            self.telemetry.log_event(
                                f"Retry {attempt + 1}/{max_attempts} for {prov.name}/{model} after {current_delay:.2f}s"
                            )
                        sleep_until = time.time() + current_delay
                        while time.time() < sleep_until:
                            if self.cancel_check and self.cancel_check():
                                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
                            time.sleep(min(0.15, max(0.0, sleep_until - time.time())))
                        current_delay *= multiplier
            finally:
                _LEASE_CTX.lease = prev_lease
                lease.close()

        raise RuntimeError(redact_secrets(" | ".join(errors[-4:]), secrets))

    def completion(self, messages: Optional[List[Dict[str, Any]]] = None, **kwargs: Any) -> Any:
        """Minimal LiteLLM-compatible completion shim used by MultiAgentRouter."""
        text = self.run(task=None, messages=messages, **kwargs)
        from types import SimpleNamespace
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=text))])

    def __call__(self, task: Optional[str] = None, **kwargs: Any) -> str:
        return self.run(task=task, **kwargs)


def build_swarms_agent(
    spec: AgentSpec,
    workspace_path: Optional[str] = None,
    allow_local_edits: bool = False,
    telemetry: Optional[SwarmTelemetryCollector] = None,
    cancel_check: Optional[Any] = None,
) -> Agent:
    """Constructs a `swarms.Agent` backed by `ResilientSwarmsLLM` cross-provider failover."""
    prov = _normalize_provider_for_swarms(spec)
    model_name = (spec.model_name or prov.model_name or "deepseek-v4.1-flash").strip()
    temp = max(0.0, min(2.0, float(spec.temperature)))
    role = map_role(spec.title, spec.role)
    sys_prompt = (spec.system_prompt or "").strip() or f"Sen {spec.name} ({spec.title}) uzman ajansın."

    resilient_llm = ResilientSwarmsLLM(
        spec=spec,
        workspace_path=workspace_path,
        allow_local_edits=allow_local_edits,
        telemetry=telemetry,
        cancel_check=cancel_check,
        retry_policy=getattr(spec, "retry_policy", None),
    )
    return Agent(
        agent_name=spec.name,
        agent_description=spec.title,
        system_prompt=sys_prompt,
        llm=resilient_llm,
        model_name=resilient_llm.model_name or model_name,
        max_loops=1,
        tools=None,
        temperature=temp,
        max_tokens=4096,
        role=role,
        print_on=False,
        verbose=False,
        autosave=False,
        retry_attempts=1,
        reasoning_prompt_on=False,
        context_compression=True,
    )


def _director_is_member(req: SwarmRunRequest) -> bool:
    if req.director is None:
        return False
    d_name = (req.director.name or "").strip().lower()
    return any((a.name or "").strip().lower() == d_name for a in req.agents)


def _select_coordinator_spec(req: SwarmRunRequest) -> AgentSpec:
    """Chooses the best coordinator/reviewer specialist (`director` > `architect` > `auditor`) without changing workers.

    An explicit director that is NOT one of the workers always wins. A director that merely duplicates a worker
    (legacy clients sent `agents[0]`) no longer suppresses role-based selection.
    """
    if req.director is not None and not _director_is_member(req):
        return req.director
    for preferred_role in ("director", "architect", "auditor"):
        for spec in req.agents:
            if (spec.role or "").lower() == preferred_role or map_role(spec.title, spec.role) == preferred_role:
                return spec
    return req.director or req.agents[0]


def choose_auto_swarm_type(task: str, agent_count: int) -> str:
    """Selects fastest parallel-first Swarms topology from task intent and team size."""
    if agent_count <= 1:
        return "SequentialWorkflow"
    low = task.lower()
    if any(k in low for k in ("tartış", "debate", "karşılaştır", "hakem", "artı", "eksi")):
        return "DebateWithJudge" if agent_count >= 3 else "MixtureOfAgents"
    if any(k in low for k in ("oyla", "vote", "uzlaşı", "consensus", "karar")):
        return "MajorityVoting"
    if any(k in low for k in ("hiyerarş", "hierarchical", "direktör dağıt", "director")):
        return "HierarchicalSwarm"
    if any(k in low for k in ("adım adım", "sırayla", "aşama", "pipeline", "önce ")):
        return "SequentialWorkflow"
    return "MixtureOfAgents" if agent_count >= 2 else "ConcurrentWorkflow"


def _resolved_agent_model(agent: Optional[Agent]) -> str:
    if agent is None:
        return ""
    llm = getattr(agent, "llm", None)
    used = getattr(llm, "last_used_model", None)
    return str(used or getattr(agent, "model_name", "") or "")


def normalize_swarm_steps(
    raw_result: Any,
    agents: List[Agent],
) -> Tuple[str, List[Dict[str, Any]]]:
    """Normalizes varied Swarms return payloads into `(final_output, steps)`."""
    agent_map = {a.agent_name: a for a in agents}
    steps: List[Dict[str, Any]] = []

    if isinstance(raw_result, list):
        for item in raw_result:
            if isinstance(item, dict):
                role = str(item.get("role", "")).strip()
                content = _strip_think_tags(str(item.get("content", "") or ""))
                if not content or role.lower() in ("user", "system", "human"):
                    continue
                matched = agent_map.get(role)
                steps.append(
                    {
                        "agent_name": role or "Swarm",
                        "role": matched.agent_description if matched else "Swarm Katılımcısı",
                        "model": _resolved_agent_model(matched),
                        "output": content,
                    }
                )
            elif isinstance(item, str) and item.strip():
                cleaned = _strip_think_tags(item)
                if cleaned:
                    steps.append(
                        {
                            "agent_name": "Swarm",
                            "role": "Swarm Çıktısı",
                            "model": "",
                            "output": cleaned,
                        }
                    )
    elif isinstance(raw_result, dict):
        messages = raw_result.get("messages") or raw_result.get("outputs")
        if isinstance(messages, list):
            return normalize_swarm_steps(messages, agents)
        text = json.dumps(raw_result, ensure_ascii=False, indent=2)
        steps.append(
            {
                "agent_name": agents[-1].agent_name if agents else "Swarm",
                "role": agents[-1].agent_description if agents else "Swarm",
                "model": _resolved_agent_model(agents[-1] if agents else None),
                "output": text,
            }
        )
    elif raw_result is not None:
        text = _strip_think_tags(str(raw_result))
        if text:
            steps.append(
                {
                    "agent_name": agents[-1].agent_name if agents else "Swarm",
                    "role": agents[-1].agent_description if agents else "Swarm",
                    "model": _resolved_agent_model(agents[-1] if agents else None),
                    "output": text,
                }
            )

    final_output = steps[-1]["output"] if steps else ""
    return final_output, steps


def _make_clone_judge(
    base_spec: AgentSpec,
    suffix: str,
    prompt: str,
    workspace_path: Optional[str],
    allow_local_edits: bool,
    telemetry: Optional[SwarmTelemetryCollector] = None,
    cancel_check: Optional[Any] = None,
) -> Agent:
    cloned = base_spec.model_copy(
        update={
            "name": f"{base_spec.name}-{suffix}",
            "title": f"{base_spec.title} ({suffix})",
            "system_prompt": prompt,
            "role": "evaluator",
        }
    )
    return build_swarms_agent(
        cloned,
        workspace_path=workspace_path,
        allow_local_edits=allow_local_edits,
        telemetry=telemetry,
        cancel_check=cancel_check,
    )


def _llm_text(agent: Agent, prompt: str, cancel_check: Optional[Any]) -> str:
    if cancel_check and cancel_check():
        raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
    llm = getattr(agent, "llm", None)
    if llm is None or not hasattr(llm, "run"):
        raise RuntimeError(f"{agent.agent_name}: LLM adaptörü yok")
    return _strip_think_tags(str(llm.run(task=prompt) or ""))


def _extract_json_block(text: str) -> Any:
    for pattern in (r"```(?:json)?\s*(.*?)```", r"(\[.*\])", r"(\{.*\})"):
        m = re.search(pattern, text, flags=re.DOTALL)
        if not m:
            continue
        try:
            return json.loads(m.group(1).strip())
        except (json.JSONDecodeError, ValueError):
            continue
    return None


def _match_agent(name: str, agents: List[Agent]) -> Optional[Agent]:
    low = (name or "").strip().lower()
    if not low:
        return None
    for a in agents:
        if a.agent_name.lower() == low:
            return a
    for a in agents:
        if low in a.agent_name.lower() or a.agent_name.lower() in low:
            return a
    return None


def _run_native_groupchat(agents: List[Agent], task: str, loops: int, cancel_check: Optional[Any]) -> List[Dict[str, str]]:
    """Text-only group discussion: every agent sees the shared transcript (no function-calling dependency)."""
    rounds = max(1, min(loops, max(1, 8 // max(1, len(agents)))))
    transcript: List[Dict[str, str]] = []
    for r_idx in range(rounds):
        for ag in agents:
            convo = "\n\n".join(f"[{m['role']}]: {m['content'][:1500]}" for m in transcript[-8:])
            prompt = (
                f"{task}\n\n[GRUP SOHBETİ · Tur {r_idx + 1}/{rounds}]\n"
                f"{convo or '(İlk konuşan sensin.)'}\n\n"
                f"Sen {ag.agent_name} ({ag.agent_description}) olarak yalnızca kendi uzmanlığından yeni ve somut katkı ver; "
                "önceki konuşmaları tekrar etme, katılmadığın noktayı gerekçesiyle belirt."
            )
            out = _llm_text(ag, prompt, cancel_check)
            if out:
                transcript.append({"role": ag.agent_name, "content": out})
    return transcript


def _run_native_planner_worker(
    planner: Agent,
    workers: List[Agent],
    task: str,
    cancel_check: Optional[Any],
) -> List[Dict[str, str]]:
    """Planner splits the task into per-worker subtasks (JSON), workers run in parallel, planner synthesizes."""
    from concurrent.futures import ThreadPoolExecutor

    roster = "\n".join(f"- {w.agent_name}: {w.agent_description}" for w in workers)
    plan_prompt = (
        f"{task}\n\n[PLANLAMA]\nÇalışanlar:\n{roster}\n\n"
        "Görevi bu çalışanlara böl. YALNIZCA JSON dizi döndür: "
        '[{"agent": "<çalışan adı>", "task": "<somut alt görev>"}]. Her çalışana en fazla bir alt görev.'
    )
    plan_text = _llm_text(planner, plan_prompt, cancel_check)
    plan = _extract_json_block(plan_text)
    assignments: List[Tuple[Agent, str]] = []
    if isinstance(plan, list):
        used: set[str] = set()
        for item in plan:
            if not isinstance(item, dict):
                continue
            ag = _match_agent(str(item.get("agent", "")), workers)
            sub = str(item.get("task", "")).strip()
            if ag is not None and sub and ag.agent_name not in used:
                used.add(ag.agent_name)
                assignments.append((ag, sub))
    if not assignments:
        assignments = [(w, "Kendi uzmanlık alanından bu göreve katkı ver.") for w in workers]

    transcript: List[Dict[str, str]] = [{"role": planner.agent_name, "content": plan_text}]

    def _work(pair: Tuple[Agent, str]) -> Tuple[str, str]:
        ag, sub = pair
        try:
            return ag.agent_name, _llm_text(ag, f"{task}\n\n[SANA ATANAN ALT GÖREV]: {sub}", cancel_check)
        except SwarmCancelledError:
            raise
        except Exception as exc:  # noqa: BLE001
            if _is_cancelled_error(exc, cancel_check):
                raise
            return ag.agent_name, ""

    with ThreadPoolExecutor(max_workers=max(1, min(4, len(assignments)))) as pool:
        results = list(pool.map(_work, assignments))
    worker_outputs = [(n, o) for n, o in results if o]
    if not worker_outputs:
        raise RuntimeError("PlannerWorker: hiçbir çalışan çıktı üretmedi")
    for n, o in worker_outputs:
        transcript.append({"role": n, "content": o})
    merged = "\n\n".join(f"[{n}]:\n{o[:3000]}" for n, o in worker_outputs)
    final = _llm_text(
        planner,
        f"{task}\n\n[ÇALIŞAN ÇIKTILARI]\n{merged}\n\nBunları çelişkileri çözerek tek, eksiksiz nihai yanıtta birleştir.",
        cancel_check,
    )
    if final:
        transcript.append({"role": planner.agent_name, "content": final})
    return transcript


def _run_native_router(
    router: Agent,
    agents: List[Agent],
    task: str,
    cancel_check: Optional[Any],
) -> List[Dict[str, str]]:
    """Router picks one specialist (JSON), then only that specialist runs."""
    roster = "\n".join(f"- {a.agent_name}: {a.agent_description}" for a in agents)
    decision_text = _llm_text(
        router,
        f"{task}\n\n[YÖNLENDİRME]\nUzmanlar:\n{roster}\n\n"
        'Bu görev için en uygun TEK uzmanı seç. YALNIZCA JSON döndür: {"agent": "<ad>", "reason": "<kısa gerekçe>"}',
        cancel_check,
    )
    decision = _extract_json_block(decision_text)
    chosen: Optional[Agent] = None
    if isinstance(decision, dict):
        chosen = _match_agent(str(decision.get("agent", "")), agents)
    if chosen is None:
        chosen = _match_agent(decision_text.splitlines()[0] if decision_text else "", agents)
    if chosen is None:
        low_task = task.lower()
        chosen = max(
            agents,
            key=lambda a: sum(1 for w in re.findall(r"\w{4,}", (a.agent_description or "").lower()) if w in low_task),
        )
    out = _llm_text(chosen, task, cancel_check)
    return [
        {"role": router.agent_name, "content": f"Yönlendirme → {chosen.agent_name}"},
        {"role": chosen.agent_name, "content": out},
    ]


def run_swarm_sync(req: SwarmRunRequest, run_state: RunState) -> Tuple[str, str, List[Dict[str, Any]]]:
    """Executes the requested Swarms topology synchronously in a worker thread."""
    if not req.agents:
        raise ValueError("En az bir ajan tanımı gereklidir.")

    telemetry = run_state.telemetry
    if telemetry is None:
        telemetry = SwarmTelemetryCollector()
        run_state.telemetry = telemetry
    telemetry.enable_zdr = bool(req.enable_zdr)
    telemetry.budget_max_usd = max(0.0, float(req.budget_max_usd or 0.0))
    cancel_check = lambda: run_state.cancelled  # noqa: E731
    secrets = _collect_secrets(req)

    def _log_fallback(arch: str, exc: Exception) -> None:
        msg = redact_secrets(str(exc), secrets)
        print(f"[swarms_bridge] ⚠️ {arch} fallback -> Sequential/Concurrent ({msg[:220]})", file=sys.stderr, flush=True)

    def _with_req_retry(spec: AgentSpec) -> AgentSpec:
        if spec.retry_policy is not None or req.retry_policy is None:
            return spec
        return spec.model_copy(update={"retry_policy": req.retry_policy})

    seen_names: Dict[str, int] = {}
    unique_specs: List[AgentSpec] = []
    for spec in req.agents:
        base = (spec.name or "Ajan").strip() or "Ajan"
        cnt = seen_names.get(base.lower(), 0) + 1
        seen_names[base.lower()] = cnt
        unique_specs.append(spec if cnt == 1 else spec.model_copy(update={"name": f"{base}-{cnt}"}))
    req = req.model_copy(update={"agents": unique_specs})

    swarms_agents = [
        build_swarms_agent(
            _with_req_retry(spec),
            workspace_path=req.workspace_path,
            allow_local_edits=req.allow_local_edits,
            telemetry=telemetry,
            cancel_check=cancel_check,
        )
        for spec in req.agents
    ]
    if req.enable_zdr:
        for ag in swarms_agents:
            llm_obj = getattr(ag, "llm", None)
            if llm_obj is not None:
                setattr(llm_obj, "enable_zdr", True)

    context_blocks: List[str] = []
    if (req.blackboard_summary or "").strip():
        context_blocks.append(req.blackboard_summary.strip()[:2400])
    if req.rag_snippets:
        joined_rag = "\n".join(str(s)[:600] for s in req.rag_snippets[:4] if str(s).strip())
        if joined_rag:
            context_blocks.append("[KÜRASYONLU BİLGİ & RAG]:\n" + joined_rag[:2400])
    if len(swarms_agents) >= 2:
        roster = ", ".join(f"{s.name} ({s.title})" for s in req.agents)
        context_blocks.append(
            f"[EKİP İŞBÖLÜMÜ]: {roster}. Her çalışan yalnızca kendi uzmanlık alanında hızlı ve kaliteli çıktı üretir; diğer rolü tekrar etmez, gerektiğinde devreder."
        )
    effective_task = (
        "\n\n".join(context_blocks) + "\n\n[GÖREV]:\n" + req.task
        if context_blocks
        else req.task
    )

    requested_type = (req.swarm_type or "Auto").strip()
    effective_type = (
        choose_auto_swarm_type(req.task, len(swarms_agents))
        if requested_type.lower() == "auto"
        else requested_type
    )
    loops = max(1, min(6, int(req.max_loops or 1)))

    if len(swarms_agents) == 1 and effective_type not in ("SequentialWorkflow", "ConcurrentWorkflow"):
        effective_type = "SequentialWorkflow"

    run_state.swarm_type = effective_type

    def _run_router(s_type: str, agents_list: List[Agent], flow: Optional[str] = None) -> Any:
        router = SwarmRouter(
            name=f"clawoffice-{s_type.lower()}",
            description="ClawOffice Swarms Multi-Agent Runtime",
            max_loops=loops,
            agents=agents_list,
            swarm_type=s_type,  # type: ignore[arg-type]
            rearrange_flow=flow,
            output_type="dict",
            autosave=False,
            verbose=False,
        )
        return router.run(effective_task)

    raw_result: Any = None
    step_agents: List[Agent] = list(swarms_agents)

    if effective_type == "HierarchicalSwarm":
        director_spec = _with_req_retry(_select_coordinator_spec(req))
        director_agent = build_swarms_agent(
            director_spec,
            workspace_path=req.workspace_path,
            allow_local_edits=req.allow_local_edits,
            telemetry=telemetry,
            cancel_check=cancel_check,
        )
        step_agents.append(director_agent)
        d_low = (director_spec.name or "").strip().lower()
        workers = [a for a in swarms_agents if (a.agent_name or "").strip().lower() != d_low]
        if not workers:
            workers = swarms_agents
        try:
            raw_result = _run_native_planner_worker(director_agent, workers, effective_task, cancel_check)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("HierarchicalSwarm", exc)
            effective_type = "ConcurrentWorkflow"
            run_state.swarm_type = "ConcurrentWorkflow (Hierarchical Fallback)"
            raw_result = _run_router("ConcurrentWorkflow", swarms_agents)

    elif effective_type == "DebateWithJudge":
        if len(swarms_agents) >= 3:
            pro, con, judge = swarms_agents[0], swarms_agents[1], swarms_agents[2]
        else:
            pro, con = swarms_agents[0], swarms_agents[1]
            judge_spec = _with_req_retry(_select_coordinator_spec(req))
            judge = _make_clone_judge(
                judge_spec,
                "Hakem",
                "Sen tarafsız teknik hakemsin. İki görüşü karşılaştır ve net karar ver.",
                req.workspace_path,
                req.allow_local_edits,
                telemetry=telemetry,
                cancel_check=cancel_check,
            )
            step_agents.append(judge)
        try:
            debate = DebateWithJudge(
                pro_agent=pro,
                con_agent=con,
                judge_agent=judge,
                max_loops=loops,
                output_type="str-all-except-first",
                verbose=False,
            )
            raw_result = debate.run(effective_task)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("DebateWithJudge", exc)
            effective_type = "SequentialWorkflow"
            run_state.swarm_type = "SequentialWorkflow (Debate Fallback)"
            raw_result = _run_router("SequentialWorkflow", swarms_agents)

    elif effective_type == "MajorityVoting":
        consensus_spec = _with_req_retry(_select_coordinator_spec(req))
        consensus_llm = ResilientSwarmsLLM(
            consensus_spec,
            workspace_path=req.workspace_path,
            allow_local_edits=req.allow_local_edits,
            telemetry=telemetry,
            cancel_check=cancel_check,
            retry_policy=consensus_spec.retry_policy,
        )
        try:
            mv = MajorityVoting(
                name="ClawOffice-MajorityVoting",
                agents=swarms_agents,
                max_loops=loops,
                output_type="dict",
                consensus_agent_model_name=consensus_llm.model_name,
                autosave=False,
                verbose=False,
            )
            mv.consensus_agent.llm = consensus_llm
            mv.consensus_agent.model_name = consensus_llm.model_name
            raw_result = mv.run(effective_task)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("MajorityVoting", exc)
            effective_type = "ConcurrentWorkflow"
            run_state.swarm_type = "ConcurrentWorkflow (MajorityVoting Fallback)"
            raw_result = _run_router("ConcurrentWorkflow", swarms_agents)

    elif effective_type == "MixtureOfAgents":
        agg_spec = _with_req_retry(_select_coordinator_spec(req))
        agg_agent = _make_clone_judge(
            agg_spec,
            "Sentez",
            "Sen uzman ajanların paralel yanıtlarını analiz edip en doğru tek sentez raporu üreten toplayıcı ajansın.",
            req.workspace_path,
            req.allow_local_edits,
            telemetry=telemetry,
            cancel_check=cancel_check,
        )
        step_agents.append(agg_agent)
        try:
            moa = MixtureOfAgents(
                name="ClawOffice-MixtureOfAgents",
                agents=swarms_agents,
                aggregator_agent=agg_agent,
                layers=1,
                max_loops=loops,
                output_type="dict-all-except-first",
                aggregator_model_name=agg_agent.model_name,
            )
            raw_result = moa.run(effective_task)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("MixtureOfAgents", exc)
            effective_type = "ConcurrentWorkflow"
            run_state.swarm_type = "ConcurrentWorkflow (MOA Fallback)"
            raw_result = _run_router("ConcurrentWorkflow", swarms_agents)

    elif effective_type == "GroupChat":
        try:
            raw_result = _run_native_groupchat(swarms_agents, effective_task, loops, cancel_check)
            gc_out, gc_steps = normalize_swarm_steps(raw_result, swarms_agents)
            if not gc_out.strip() and not gc_steps:
                raise RuntimeError("GroupChat ilk turda yanıt üretmedi")
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("GroupChat", exc)
            effective_type = "RoundRobin"
            run_state.swarm_type = "RoundRobin (GroupChat Fallback)"
            raw_result = _run_router("RoundRobin", swarms_agents)

    elif effective_type == "AgentRearrange":
        flow = (req.rearrange_flow or "").strip()
        if not flow:
            flow = " -> ".join(a.agent_name for a in swarms_agents)
        try:
            raw_result = _run_router("AgentRearrange", swarms_agents, flow=flow)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("AgentRearrange", exc)
            effective_type = "SequentialWorkflow"
            run_state.swarm_type = "SequentialWorkflow (Rearrange Fallback)"
            raw_result = _run_router("SequentialWorkflow", swarms_agents)

    elif effective_type in ("ConcurrentWorkflow", "SequentialWorkflow", "RoundRobin"):
        try:
            raw_result = _run_router(effective_type, swarms_agents)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            if effective_type == "RoundRobin":
                raise
            _log_fallback(effective_type, exc)
            fallback_target = "SequentialWorkflow" if effective_type == "ConcurrentWorkflow" else "RoundRobin"
            run_state.swarm_type = f"{fallback_target} ({effective_type} Fallback)"
            effective_type = fallback_target
            raw_result = _run_router(fallback_target, swarms_agents)

    elif effective_type == "PlannerWorkerSwarm":
        try:
            planner_agent = build_swarms_agent(
                _with_req_retry(_select_coordinator_spec(req)),
                workspace_path=req.workspace_path,
                allow_local_edits=req.allow_local_edits,
                telemetry=telemetry,
                cancel_check=cancel_check,
            )
            step_agents.append(planner_agent)
            raw_result = _run_native_planner_worker(planner_agent, swarms_agents, effective_task, cancel_check)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("PlannerWorkerSwarm", exc)
            effective_type = "ConcurrentWorkflow"
            run_state.swarm_type = "ConcurrentWorkflow (Planner Fallback)"
            raw_result = _run_router("ConcurrentWorkflow", swarms_agents)

    elif effective_type == "MultiAgentRouter":
        try:
            router_agent = build_swarms_agent(
                _with_req_retry(_select_coordinator_spec(req)),
                workspace_path=req.workspace_path,
                allow_local_edits=req.allow_local_edits,
                telemetry=telemetry,
                cancel_check=cancel_check,
            )
            step_agents.append(router_agent)
            raw_result = _run_native_router(router_agent, swarms_agents, effective_task, cancel_check)
        except Exception as exc:
            if _is_cancelled_error(exc, cancel_check):
                raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.") from exc
            _log_fallback("MultiAgentRouter", exc)
            effective_type = "ConcurrentWorkflow"
            run_state.swarm_type = "ConcurrentWorkflow (Router Fallback)"
            raw_result = _run_router("ConcurrentWorkflow", swarms_agents)

    else:
        effective_type = "SequentialWorkflow"
        raw_result = _run_router("SequentialWorkflow", swarms_agents)

    if cancel_check():
        raise SwarmCancelledError("Swarm görevi kullanıcı tarafından iptal edildi.")
    final_output, steps = normalize_swarm_steps(raw_result, step_agents)
    if not cancel_check() and not final_output.strip() and not steps and effective_type not in ("SequentialWorkflow", "RoundRobin"):
        _log_fallback(effective_type, RuntimeError("Topoloji boş çıktı döndürdü"))
        fallback_from = effective_type
        effective_type = "RoundRobin"
        run_state.swarm_type = f"RoundRobin ({fallback_from} Empty Fallback)"
        raw_result = _run_router("RoundRobin", swarms_agents)
        final_output, steps = normalize_swarm_steps(raw_result, step_agents)

    total_usd = 0.0
    total_cached = 0
    for ag in step_agents:
        llm = getattr(ag, "llm", None)
        u = getattr(llm, "usage", None)
        if isinstance(u, dict):
            in_t = int(u.get("input_tokens", 0) or 0)
            out_t = int(u.get("output_tokens", 0) or 0)
            ca_t = int(u.get("cached_tokens", 0) or 0)
            total_cached += ca_t
            prov_spec = getattr(getattr(llm, "spec", None), "provider", None)
            p_kind = getattr(prov_spec, "kind", "custom") if prov_spec else "custom"
            m_used = str(getattr(llm, "last_used_model", getattr(llm, "model_name", "")) or "")
            total_usd += estimate_usage_usd(p_kind, m_used, in_t, out_t, ca_t)
    with run_state._lock:
        run_state.usage_usd = round(max(total_usd, telemetry.total_usage_usd), 6)
        run_state.total_cached_tokens = max(total_cached, telemetry.total_cached_tokens)
    return effective_type, final_output, steps


def _collect_secrets(req: SwarmRunRequest) -> List[str]:
    secrets: List[str] = []
    for a in req.agents:
        secrets.append(a.provider.api_key)
        if a.fallback_provider:
            secrets.append(a.fallback_provider.api_key)
        for fp in a.fallback_providers:
            secrets.append(fp.api_key)
    if req.director:
        secrets.append(req.director.provider.api_key)
        if req.director.fallback_provider:
            secrets.append(req.director.fallback_provider.api_key)
        for fp in req.director.fallback_providers:
            secrets.append(fp.api_key)
    return secrets


async def execute_swarm_request(req: SwarmRunRequest, disconnect_check: Optional[Any] = None) -> Dict[str, Any]:
    """Runs a Swarms request asynchronously while recording live run telemetry.

    `req.run_id` (client-generated) lets the caller cancel exactly its own run; `disconnect_check` cancels the run
    when the HTTP client goes away (timeout / task cancellation) so orphaned swarms stop burning quota.
    """
    global TOTAL_RUNS
    client_id = (req.run_id or "").strip()
    run_id = client_id if (_RUN_ID_RE.match(client_id) and client_id not in ACTIVE_RUNS) else uuid.uuid4().hex[:12]
    telemetry = SwarmTelemetryCollector()
    state = RunState(
        run_id=run_id,
        swarm_type=req.swarm_type,
        task_preview=req.task[:140],
        agent_names=[a.name for a in req.agents],
        telemetry=telemetry,
    )
    ACTIVE_RUNS[run_id] = state
    TOTAL_RUNS += 1
    secrets = _collect_secrets(req)
    t0 = time.time()

    async def _watch_disconnect() -> None:
        while True:
            await asyncio.sleep(0.5)
            try:
                gone = await disconnect_check()
            except Exception:  # noqa: BLE001
                gone = False
            if gone:
                with state._lock:
                    state.cancelled = True
                    state.status = "cancelling"
                return

    watcher = asyncio.create_task(_watch_disconnect()) if disconnect_check is not None else None

    try:
        effective_type, final_output, steps = await asyncio.to_thread(
            run_swarm_sync, req, state
        )
        with state._lock:
            state.swarm_type = effective_type
            state.duration_ms = int((time.time() - t0) * 1000)
            state.final_output = final_output
            state.steps = steps
            state.status = "cancelled" if state.cancelled else "completed"
            status_snapshot = state.status
            dur_snapshot = state.duration_ms
        return {
            "run_id": run_id,
            "swarm_type": effective_type,
            "status": status_snapshot,
            "duration_ms": dur_snapshot,
            "final_output": final_output,
            "steps": steps,
            "telemetry": telemetry.to_dict(),
            "edited_files": list(dict.fromkeys(telemetry.edited_files)),
            "artifacts": _extract_bridge_artifacts(steps, final_output),
            "usage_usd": state.usage_usd,
            "total_cached_tokens": state.total_cached_tokens,
        }
    except SwarmCancelledError as cancel_exc:
        with state._lock:
            state.duration_ms = int((time.time() - t0) * 1000)
            state.status = "cancelled"
            state.error = redact_secrets(str(cancel_exc), secrets)
        return {
            "run_id": run_id,
            "swarm_type": state.swarm_type,
            "status": "cancelled",
            "cancelled": True,
            "duration_ms": state.duration_ms,
            "final_output": "",
            "steps": [],
            "telemetry": telemetry.to_dict(),
        }
    except Exception as exc:
        if _is_cancelled_error(exc, lambda: state.cancelled):
            with state._lock:
                state.duration_ms = int((time.time() - t0) * 1000)
                state.status = "cancelled"
                state.error = redact_secrets(str(exc), secrets)
            return {
                "run_id": run_id,
                "swarm_type": state.swarm_type,
                "status": "cancelled",
                "cancelled": True,
                "duration_ms": state.duration_ms,
                "final_output": "",
                "steps": [],
                "telemetry": telemetry.to_dict(),
            }
        with state._lock:
            state.duration_ms = int((time.time() - t0) * 1000)
            state.status = "error"
            state.error = redact_secrets(str(exc), secrets)
        raise
    finally:
        if watcher is not None:
            watcher.cancel()
        ACTIVE_RUNS.pop(run_id, None)
        RUN_HISTORY.appendleft(state)


# MARK: - HTTP Endpoints

def _resolve_auth_token() -> str:
    env_tok = (os.environ.get("SWARMS_AUTH_TOKEN") or "").strip()
    if env_tok:
        return env_tok
    override_path = (os.environ.get("SWARMS_AUTH_TOKEN_FILE") or "").strip()
    token_path = Path(override_path) if override_path else (Path.home() / ".openclaw" / "swarms-runtime" / ".auth-token")
    try:
        if token_path.is_file():
            file_tok = token_path.read_text(encoding="utf-8").strip()
            if len(file_tok) >= 32:
                return file_tok
    except OSError:
        pass
    return ""


def _check_auth(request: Request) -> bool:
    import hmac

    expected = _resolve_auth_token()
    if not expected:
        return True
    auth = request.headers.get("Authorization", "")
    return hmac.compare_digest(auth, f"Bearer {expected}")


async def health_endpoint(request: Request) -> JSONResponse:
    return JSONResponse(
        {
            "status": "ok",
            "service": "clawoffice-swarms-daemon",
            "swarms_version": getattr(swarms, "__version__", "unknown"),
            "bridge_version": BRIDGE_VERSION,
            "uptime_seconds": round(time.time() - STARTED_AT, 1),
            "active_runs": len(ACTIVE_RUNS),
            "total_runs": TOTAL_RUNS,
            "workspace_dir": str(WORKSPACE_DIR),
            "auth_required": bool(_resolve_auth_token()),
            "supported_swarm_types": [t["type"] for t in SUPPORTED_SWARM_TYPES],
        }
    )


async def list_types_endpoint(request: Request) -> JSONResponse:
    if not _check_auth(request):
        return JSONResponse({"error": "Unauthorized"}, status_code=401)
    return JSONResponse({"swarm_types": SUPPORTED_SWARM_TYPES})


async def list_runs_endpoint(request: Request) -> JSONResponse:
    if not _check_auth(request):
        return JSONResponse({"error": "Unauthorized"}, status_code=401)
    active = [r.to_summary() for r in ACTIVE_RUNS.values()]
    history = [r.to_summary() for r in RUN_HISTORY]
    return JSONResponse({"active": active, "recent": history, "total_runs": TOTAL_RUNS})


async def run_swarm_endpoint(request: Request) -> JSONResponse:
    if not _check_auth(request):
        return JSONResponse({"error": "Unauthorized"}, status_code=401)
    try:
        payload = await request.json()
        req = SwarmRunRequest.model_validate(payload)
    except Exception as exc:
        raw_err = re.sub(r"Bearer\s+[A-Za-z0-9._\-]{8,}", "Bearer ***REDACTED***", str(exc))
        raw_err = re.sub(r"sk-[A-Za-z0-9_\-]{10,}", "sk-***REDACTED***", raw_err)
        return JSONResponse({"error": f"Geçersiz istek: {raw_err[:280]}"}, status_code=400)

    secrets = _collect_secrets(req)
    try:
        result = await execute_swarm_request(req, disconnect_check=request.is_disconnected)
        return JSONResponse(result)
    except Exception as exc:
        return JSONResponse(
            {"error": redact_secrets(str(exc), secrets), "status": "error"},
            status_code=500,
        )


async def cancel_run_endpoint(request: Request) -> JSONResponse:
    if not _check_auth(request):
        return JSONResponse({"error": "Unauthorized"}, status_code=401)
    run_id = request.path_params.get("run_id", "")
    state = ACTIVE_RUNS.get(run_id)
    if not state:
        return JSONResponse({"cancelled": False, "message": "Aktif çalışma bulunamadı"}, status_code=404)
    with state._lock:
        state.cancelled = True
        state.status = "cancelling"
    return JSONResponse({"cancelled": True, "run_id": run_id})


# MARK: - Streamable HTTP MCP Endpoint (/mcp)

MCP_TOOLS = [
    {
        "name": "swarm_status",
        "description": "Returns Swarms daemon uptime, version, active runs, and supported architectures.",
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "swarm_list_types",
        "description": "Lists all supported Swarms topologies (SequentialWorkflow, ConcurrentWorkflow, HierarchicalSwarm, DebateWithJudge, etc.).",
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "swarm_recent_runs",
        "description": "Returns recent and active Swarms multi-agent executions.",
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "swarm_run",
        "description": "Executes a Swarms multi-agent workflow (`task`, optional `swarm_type`, `agents`, `max_loops`).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task": {"type": "string", "description": "Task prompt for the swarm."},
                "swarm_type": {"type": "string", "description": "Swarm topology name or 'Auto'."},
                "max_loops": {"type": "integer", "description": "Iterations (1-6)."},
                "agents": {"type": "array", "description": "Optional AgentSpec objects."},
            },
            "required": ["task"],
        },
    },
]


def _default_mcp_agent() -> AgentSpec:
    agy = resolve_agy_binary()
    if agy:
        return AgentSpec(
            name="SwarmLead",
            title="Swarms Otonom Lideri",
            model_name="gemini-4-hydrogen-high",
            provider=ProviderSpec(kind="antigravityCLI", name="Antigravity CLI", base_url=agy),
        )
    api_key = os.environ.get("OPENROUTER_API_KEY") or os.environ.get("OPENAI_API_KEY") or ""
    base_url = "https://openrouter.ai/api/v1" if os.environ.get("OPENROUTER_API_KEY") else "https://api.openai.com/v1"
    model = (
        os.environ.get("SWARMS_DEFAULT_MODEL", "").strip()
        or ("openrouter/free" if os.environ.get("OPENROUTER_API_KEY") else "deepseek-v4.1-flash")
    )
    return AgentSpec(
        name="SwarmLead",
        title="Swarms Otonom Lideri",
        model_name=model,
        provider=ProviderSpec(kind="custom", base_url=base_url, api_key=api_key, model_name=model),
    )


async def mcp_endpoint(request: Request) -> Response:
    if not _check_auth(request):
        return JSONResponse({"error": "Unauthorized"}, status_code=401)
    try:
        msg = await request.json()
    except Exception:
        return JSONResponse({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}, status_code=400)

    mid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    session_id = request.headers.get("Mcp-Session-Id") or uuid.uuid4().hex
    headers = {"Mcp-Session-Id": session_id}

    if method == "initialize":
        return JSONResponse(
            {
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {
                        "name": "clawoffice-swarms-mcp",
                        "version": getattr(swarms, "__version__", "1.0.0"),
                    },
                },
            },
            headers=headers,
        )

    if method == "notifications/initialized" or (mid is None and method.startswith("notifications/")):
        return Response(status_code=202, headers=headers)

    if method == "ping":
        return JSONResponse({"jsonrpc": "2.0", "id": mid, "result": {}}, headers=headers)

    if method == "tools/list":
        return JSONResponse({"jsonrpc": "2.0", "id": mid, "result": {"tools": MCP_TOOLS}}, headers=headers)

    if method == "tools/call":
        tool_name = params.get("name", "")
        args = params.get("arguments") or {}
        if tool_name == "swarm_status":
            payload = {
                "status": "ok",
                "swarms_version": getattr(swarms, "__version__", "unknown"),
                "uptime_seconds": round(time.time() - STARTED_AT, 1),
                "active_runs": len(ACTIVE_RUNS),
                "total_runs": TOTAL_RUNS,
            }
            return JSONResponse(
                {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}},
                headers=headers,
            )
        if tool_name == "swarm_list_types":
            return JSONResponse(
                {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(SUPPORTED_SWARM_TYPES, ensure_ascii=False, indent=2)}]}},
                headers=headers,
            )
        if tool_name == "swarm_recent_runs":
            data = {"active": [r.to_summary() for r in ACTIVE_RUNS.values()], "recent": [r.to_summary() for r in RUN_HISTORY]}
            return JSONResponse(
                {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False, indent=2)}]}},
                headers=headers,
            )
        if tool_name == "swarm_run":
            task = str(args.get("task", "")).strip()
            if not task:
                return JSONResponse(
                    {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "task parametresi gerekli"}},
                    headers=headers,
                )
            try:
                raw_agents = args.get("agents") or []
                parsed_agents = [AgentSpec.model_validate(a) for a in raw_agents] if raw_agents else [_default_mcp_agent()]
                max_loops_val = max(1, min(6, int(args.get("max_loops", 1) or 1)))
            except Exception as exc:
                return JSONResponse(
                    {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f"Geçersiz argüman: {str(exc)[:200]}"}},
                    headers=headers,
                )
            req = SwarmRunRequest(
                task=task,
                swarm_type=str(args.get("swarm_type", "Auto")),
                max_loops=max_loops_val,
                agents=parsed_agents,
            )
            try:
                res = await execute_swarm_request(req)
                return JSONResponse(
                    {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}]}},
                    headers=headers,
                )
            except Exception as exc:
                return JSONResponse(
                    {"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": redact_secrets(str(exc), _collect_secrets(req))}},
                    headers=headers,
                )

        return JSONResponse(
            {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"Bilinmeyen MCP aracı: {tool_name}"}},
            headers=headers,
        )

    return JSONResponse(
        {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"Desteklenmeyen metot: {method}"}},
        headers=headers,
    )


app = Starlette(
    routes=[
        Route("/health", health_endpoint, methods=["GET"]),
        Route("/v1/swarm/types", list_types_endpoint, methods=["GET"]),
        Route("/v1/swarm/runs", list_runs_endpoint, methods=["GET"]),
        Route("/v1/swarm/run", run_swarm_endpoint, methods=["POST"]),
        Route("/v1/swarm/cancel/{run_id}", cancel_run_endpoint, methods=["POST"]),
        Route("/mcp", mcp_endpoint, methods=["POST"]),
    ]
)


def _start_parent_watchdog(initial_ppid: int) -> None:
    import threading

    def _watch() -> None:
        while True:
            time.sleep(5.0)
            if os.getppid() == 1:
                os._exit(0)
            try:
                os.kill(initial_ppid, 0)
            except ProcessLookupError:
                os._exit(0)
            except Exception:
                pass

    t = threading.Thread(target=_watch, daemon=True, name="parent-ppid-watchdog")
    t.start()


def main() -> None:
    if "--help" in sys.argv:
        print("Usage: swarms_bridge.py [--host 127.0.0.1] [--port 8765]")
        return
    if os.environ.get("SWARMS_WATCH_PPID", "").strip() == "1" or "--watch-ppid" in sys.argv:
        _start_parent_watchdog(os.getppid())
    host = DEFAULT_HOST
    port = DEFAULT_PORT
    if "--host" in sys.argv:
        idx = sys.argv.index("--host")
        if idx + 1 < len(sys.argv):
            host = sys.argv[idx + 1]
    if "--port" in sys.argv:
        idx = sys.argv.index("--port")
        if idx + 1 < len(sys.argv):
            port = int(sys.argv[idx + 1])

    uvicorn.run(app, host=host, port=port, log_level="warning")


if __name__ == "__main__":
    main()
