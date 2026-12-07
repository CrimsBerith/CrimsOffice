#!/usr/bin/env python3
"""Optional lazy-loading retrieval sidecar (127.0.0.1:8766) for Crims Office.

Supports `Qwen/Qwen3-Embedding-0.6B` and `seroe/Qwen3-Reranker-0.6B-turkish-triplet`
when installed/cached locally, with automatic 15-minute idle unload and a zero-dependency
deterministic lexical+hash projection fallback so Swift retrieval always degrades cleanly.
"""

from __future__ import annotations

import asyncio
import gc
import hashlib
import hmac
import math
import os
import resource
import sys
import threading
import time
from pathlib import Path
from typing import Any, Dict, List

DATA_ROOT = Path(__file__).resolve().parent
MODELS_DIR = DATA_ROOT / "models"
os.environ.setdefault("HF_HOME", str(MODELS_DIR))
os.environ.setdefault("HF_HUB_CACHE", str(MODELS_DIR))
os.environ.setdefault("SENTENCE_TRANSFORMERS_HOME", str(MODELS_DIR))
os.environ.setdefault("TORCH_HOME", str(MODELS_DIR))
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
os.environ.setdefault("HF_HUB_OFFLINE", "1")

DEFAULT_HOST = os.environ.get("RETRIEVAL_HOST", "127.0.0.1")
DEFAULT_PORT = int(os.environ.get("RETRIEVAL_PORT", "8766"))
EMBED_MODEL_ID = os.environ.get("CRIMS_EMBED_MODEL", "Qwen/Qwen3-Embedding-0.6B")
RERANK_MODEL_ID = os.environ.get("CRIMS_RERANK_MODEL", "seroe/Qwen3-Reranker-0.6B-turkish-triplet")
IDLE_UNLOAD_SECONDS = int(os.environ.get("RETRIEVAL_IDLE_UNLOAD_SECONDS", "900"))


def deterministic_sparse_dense_vec(text: str, dim: int = 384) -> List[float]:
    """Deterministic Turkish-normalized hashed trigram+bigram vector (zero external dependencies)."""
    norm = text.replace("İ", "i").replace("I", "ı").lower()
    vec = [0.0] * dim
    tokens = [t for t in "".join(c if c.isalnum() else " " for c in norm).split() if t]
    for tok in tokens:
        padded = f"^{tok}$"
        grams = [padded] if len(padded) < 3 else [padded[i : i + 3] for i in range(len(padded) - 2)]
        for g in grams:
            h = int.from_bytes(hashlib.sha256(g.encode("utf-8")).digest()[:8], "little")
            bucket = h % dim
            sign = 1.0 if ((h >> 8) & 1) == 0 else -1.0
            vec[bucket] += sign
    norm_val = math.sqrt(sum(v * v for v in vec))
    if norm_val > 1e-6:
        vec = [round(v / norm_val, 6) for v in vec]
    return vec


LOAD_RETRY_BACKOFF_SECONDS = 300.0
MAX_TEXT_CHARS = 8000


async def _json_body(req: Any) -> Dict[str, Any]:
    try:
        body = await req.json()
    except Exception:  # noqa: BLE001
        return {}
    return body if isinstance(body, dict) else {}


class LazyRetrievalEngine:
    """Thread-safe lazy loader with 15-minute idle model eviction."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._embedder: Any = None
        self._reranker: Any = None
        self._last_used_at: float = 0.0
        self._backend_mode: str = "unloaded"
        self._warming: bool = False
        # After a failed model load, skip reload attempts for a while: retrying torch/model import on every
        # request added seconds of latency per call while the fallback answered anyway.
        self._embed_retry_after: float = 0.0
        self._rerank_retry_after: float = 0.0

    def _touch(self) -> None:
        self._last_used_at = time.time()

    def _resolve_model_ref(self, local_dir_name: str, repo_id: str) -> str:
        local = MODELS_DIR / local_dir_name
        if (local / "config.json").is_file():
            return str(local)
        return repo_id

    def _ensure_embedder(self) -> Any:
        self._touch()
        if os.environ.get("RETRIEVAL_FORCE_FALLBACK") == "1":
            self._backend_mode = "deterministic-fallback"
            return None
        if self._embedder is not None:
            return self._embedder
        if time.time() < self._embed_retry_after:
            self._backend_mode = "deterministic-fallback"
            return None
        try:
            import torch  # type: ignore
            from sentence_transformers import SentenceTransformer  # type: ignore

            dev = "mps" if torch.backends.mps.is_available() else "cpu"
            ref = self._resolve_model_ref("Qwen3-Embedding-0.6B", EMBED_MODEL_ID)
            self._embedder = SentenceTransformer(
                ref,
                device=dev,
                local_files_only=True,
                model_kwargs={"torch_dtype": torch.float16} if dev == "mps" else None,
            )
            self._embedder.max_seq_length = 512
            self._backend_mode = f"qwen3-local-{dev}"
        except Exception as exc:
            print(f"[retrieval_bridge] WARN: embedder fallback ({type(exc).__name__}: {exc})", file=sys.stderr, flush=True)
            self._embed_retry_after = time.time() + LOAD_RETRY_BACKOFF_SECONDS
            self._embedder = None
            self._backend_mode = "deterministic-fallback"
        return self._embedder

    def _ensure_reranker(self) -> Any:
        self._touch()
        if os.environ.get("RETRIEVAL_FORCE_FALLBACK") == "1":
            self._backend_mode = "deterministic-fallback"
            return None
        if self._reranker is not None:
            return self._reranker
        if time.time() < self._rerank_retry_after:
            return None
        try:
            import torch  # type: ignore
            from transformers import AutoModelForSequenceClassification, AutoTokenizer  # type: ignore

            dev = "mps" if torch.backends.mps.is_available() else "cpu"
            ref = self._resolve_model_ref("Qwen3-Reranker-0.6B-turkish-triplet", RERANK_MODEL_ID)
            tok = AutoTokenizer.from_pretrained(ref, local_files_only=True)
            if tok.pad_token is None and tok.eos_token is not None:
                tok.pad_token = tok.eos_token
            mdl = AutoModelForSequenceClassification.from_pretrained(
                ref,
                local_files_only=True,
                dtype=torch.float16 if dev == "mps" else torch.float32,
            ).to(dev).eval()
            self._reranker = (tok, mdl, dev)
            self._backend_mode = f"qwen3-local-{dev}"
        except Exception as exc:
            print(f"[retrieval_bridge] WARN: reranker fallback ({type(exc).__name__}: {exc})", file=sys.stderr, flush=True)
            self._rerank_retry_after = time.time() + LOAD_RETRY_BACKOFF_SECONDS
            self._reranker = None
            self._backend_mode = "deterministic-fallback"
        return self._reranker

    def embed(self, texts: List[str]) -> Dict[str, Any]:
        with self._lock:
            model = self._ensure_embedder()
            if model is not None:
                vecs = model.encode(texts, normalize_embeddings=True)
                return {
                    "model": EMBED_MODEL_ID,
                    "backend": self._backend_mode,
                    "vectors": [v.tolist() for v in vecs],
                }
            return {
                "model": "deterministic-384",
                "backend": self._backend_mode,
                "vectors": [deterministic_sparse_dense_vec(t, 384) for t in texts],
            }

    def rerank(self, query: str, documents: List[str], top_k: int = 8) -> Dict[str, Any]:
        with self._lock:
            self._touch()
            use_cross = os.environ.get("RETRIEVAL_USE_CROSS_ENCODER") == "1"
            if use_cross:
                reranker = self._ensure_reranker()
                if reranker is not None and documents:
                    import torch  # type: ignore

                    tok, mdl, dev = reranker
                    probs_all: List[float] = []
                    batch_size = 12
                    with torch.inference_mode():
                        for start in range(0, len(documents), batch_size):
                            slice_docs = documents[start : start + batch_size]
                            pairs = [(query, doc) for doc in slice_docs]
                            enc = tok(pairs, padding=True, truncation=True, max_length=384, return_tensors="pt").to(dev)
                            logits = mdl(**enc).logits.squeeze(-1)
                            probs = torch.sigmoid(logits).detach().cpu().tolist()
                            if isinstance(probs, float):
                                probs_all.append(probs)
                            else:
                                probs_all.extend(float(p) for p in probs)
                    scored = [{"index": idx, "score": round(sc, 5)} for idx, sc in enumerate(probs_all)]
                    scored.sort(key=lambda x: (-x["score"], x["index"]))
                    return {"model": RERANK_MODEL_ID, "backend": self._backend_mode, "results": scored[:top_k]}

            embedder = self._ensure_embedder()
            if embedder is not None and documents:
                instruct_q = (
                    "Instruct: Given a software engineering or Turkish technical query, "
                    "retrieve relevant coding guidance, architecture docs, or bug recipes.\n"
                    f"Query: {query}"
                )
                q_emb = embedder.encode([instruct_q], normalize_embeddings=True)[0]
                d_embs = embedder.encode(documents, batch_size=16, normalize_embeddings=True)
                sims = (d_embs @ q_emb).tolist()
                scored = [{"index": idx, "score": round(float(sc), 5)} for idx, sc in enumerate(sims)]
                scored.sort(key=lambda x: (-x["score"], x["index"]))
                return {"model": EMBED_MODEL_ID, "backend": self._backend_mode, "results": scored[:top_k]}

            q_vec = deterministic_sparse_dense_vec(query, 384)
            scored = []
            for idx, doc in enumerate(documents):
                d_vec = deterministic_sparse_dense_vec(doc, 384)
                cos = sum(a * b for a, b in zip(q_vec, d_vec))
                scored.append({"index": idx, "score": round(cos, 5)})
            scored.sort(key=lambda x: (-x["score"], x["index"]))
            return {"model": "deterministic-384", "backend": self._backend_mode, "results": scored[:top_k]}

    def unload_if_idle(self, now: float | None = None) -> bool:
        t = now or time.time()
        with self._lock:
            if (self._embedder is not None or self._reranker is not None) and (t - self._last_used_at) >= IDLE_UNLOAD_SECONDS:
                self._embedder = None
                self._reranker = None
                self._backend_mode = "unloaded"
                gc.collect()
                return True
            return False

    def status(self) -> Dict[str, Any]:
        loaded = self._embedder is not None or self._reranker is not None or self._backend_mode != "unloaded"
        rss_bytes = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        ram_mb = round(rss_bytes / (1024 * 1024), 1)
        state = "ready" if loaded else ("loading" if self._warming else "warming")
        active_reranker = RERANK_MODEL_ID if os.environ.get("RETRIEVAL_USE_CROSS_ENCODER") == "1" else EMBED_MODEL_ID
        return {
            "status": state,
            "embed_model": EMBED_MODEL_ID,
            "rerank_model": active_reranker,
            "backend": self._backend_mode,
            "loaded": loaded,
            "warming": self._warming,
            "ram_mb": ram_mb,
            "idle_seconds": round(max(0.0, time.time() - self._last_used_at), 1) if self._last_used_at else 0.0,
        }

    def start_background_warmup(self) -> bool:
        if self._warming or self._embedder is not None or self._reranker is not None:
            return False
        self._warming = True

        def _worker() -> None:
            try:
                self.rerank("warmup", ["swift actor concurrency"], top_k=1)
            finally:
                self._warming = False

        threading.Thread(target=_worker, daemon=True, name="retrieval-warmup").start()
        return True


ENGINE = LazyRetrievalEngine()


def _is_authorized(req: Any) -> bool:
    expected = (os.environ.get("RETRIEVAL_AUTH_TOKEN") or os.environ.get("SWARMS_AUTH_TOKEN") or "").strip()
    if not expected:
        return True
    tok = (req.headers.get("X-Swarms-Auth") or "").strip()
    if not tok:
        auth = (req.headers.get("Authorization") or "").strip()
        if auth.startswith("Bearer "):
            tok = auth[7:].strip()
    return bool(tok) and hmac.compare_digest(tok, expected)


def build_app():
    from starlette.applications import Starlette
    from starlette.requests import Request
    from starlette.responses import JSONResponse
    from starlette.routing import Route

    async def health(_: Request) -> JSONResponse:
        return JSONResponse(ENGINE.status())

    async def embed_ep(req: Request) -> JSONResponse:
        if not _is_authorized(req):
            return JSONResponse({"error": "Unauthorized"}, status_code=401)
        body = await _json_body(req)
        texts = [str(x)[:MAX_TEXT_CHARS] for x in (body.get("texts") or [])][:64]
        return JSONResponse(await asyncio.to_thread(ENGINE.embed, texts))

    async def rerank_ep(req: Request) -> JSONResponse:
        if not _is_authorized(req):
            return JSONResponse({"error": "Unauthorized"}, status_code=401)
        body = await _json_body(req)
        query = str(body.get("query") or "")[:MAX_TEXT_CHARS]
        docs = [str(x)[:MAX_TEXT_CHARS] for x in (body.get("documents") or body.get("candidates") or [])][:64]
        try:
            top_k = max(1, min(32, int(body.get("top_k") or 8)))
        except (TypeError, ValueError):
            top_k = 8
        return JSONResponse(await asyncio.to_thread(ENGINE.rerank, query, docs, top_k))

    async def warmup_ep(req: Request) -> JSONResponse:
        if not _is_authorized(req):
            return JSONResponse({"error": "Unauthorized"}, status_code=401)
        started = ENGINE.start_background_warmup()
        st = ENGINE.status()
        st["warmup_started"] = started
        return JSONResponse(st)

    return Starlette(
        routes=[
            Route("/health", health, methods=["GET"]),
            Route("/embed", embed_ep, methods=["POST"]),
            Route("/rerank", rerank_ep, methods=["POST"]),
            Route("/warmup", warmup_ep, methods=["POST"]),
        ]
    )


def _idle_reaper_loop(watch_ppid: int | None = None) -> None:
    tick = 0
    while True:
        time.sleep(1.0)
        tick += 1
        if watch_ppid is not None:
            if os.getppid() == 1:
                os._exit(0)
            try:
                os.kill(watch_ppid, 0)
            except ProcessLookupError:
                os._exit(0)
            except Exception:
                pass
        if tick % 15 == 0:
            ENGINE.unload_if_idle()


def main() -> None:
    if "--help" in sys.argv:
        print("Usage: retrieval_bridge.py [--host 127.0.0.1] [--port 8766] [--watch-ppid]")
        return
    import uvicorn

    watch = os.getppid() if ("--watch-ppid" in sys.argv or os.environ.get("RETRIEVAL_WATCH_PPID") == "1") else None
    t = threading.Thread(target=_idle_reaper_loop, args=(watch,), daemon=True)
    t.start()
    uvicorn.run(build_app(), host=DEFAULT_HOST, port=DEFAULT_PORT, log_level="warning")


if __name__ == "__main__":
    main()
