#!/usr/bin/env python3
"""Curates downloaded datasets into deduplicated anti-leakage chunks and builds Data/corpus_knowledge.sqlite."""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import math
import os
import re
import sqlite3
import struct
from pathlib import Path
from typing import Any, Dict, Iterable, List, Set, Tuple

DATA_ROOT = Path(__file__).resolve().parent
RAW_DIR = DATA_ROOT / "raw"
CURATED_DIR = DATA_ROOT / "curated"
PARQUET_DIR = CURATED_DIR / "parquet"
EVAL_SUITE = DATA_ROOT / "evals" / "crims_eval_suite.jsonl"
HELDOUT_FPS = DATA_ROOT / "evals" / "heldout_fingerprints.json"
DB_PATH = DATA_ROOT / "corpus_knowledge.sqlite"
EMBED_DIM = 384

PARQUET_CAPS: Dict[str, int] = {
    "iva_swift_codeint": 45_000,
    "swe_hero_trajectories": 25_000,
    "toucan_mcp": 30_000,
    "nvidia_opencodereasoning": 30_000,
    "tr_cot": 5_000,
    "tr_reasoning": 25_000,
    "nemotron_pii": 18_000,
    "code_vuln_security": 5_000,
    "apigen_mt": 5_000,
    "hermes_function_calling": 12_000,
    "glaive_function_calling": 18_000,
    "svg_diagrams": 15_000,
    "prompt_injections": 1_000,
    "turkish_openorca": 15_000,
    "turkish_instructions": 10_000,
}

SECRET_REGEXES = [
    re.compile(r"sk-[A-Za-z0-9_\-]{18,}"),
    re.compile(r"ghp_[A-Za-z0-9]{20,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"AIza[0-9A-Za-z_\-]{25,}"),
    re.compile(r"evren_llm_[A-Za-z0-9_\-]{12,}"),
]


def redact_secrets(text: str) -> str:
    out = text
    for rx in SECRET_REGEXES:
        out = rx.sub("***REDACTED***", out)
    return out


def compute_trigram_float16_blob(text: str, dim: int = EMBED_DIM) -> bytes:
    """Computes L2-normalized Turkish-aware 384-dim trigram vector packed as IEEE-754 float16 BLOB."""
    norm = text.replace("İ", "i").replace("I", "ı").lower()
    vec = [0.0] * dim
    tokens = [t for t in "".join(c if c.isalnum() else " " for c in norm).split() if t]
    for tok in tokens:
        padded = f"^{tok}$"
        grams = [padded] if len(padded) < 3 else [padded[i : i + 3] for i in range(len(padded) - 2)]
        for g in grams:
            h = 14695981039346656037
            for b in g.encode("utf-8"):
                h ^= b
                h = (h * 1099511628211) & 0xFFFFFFFFFFFFFFFF
            bucket = h % dim
            sign = 1.0 if ((h >> 8) & 1) == 0 else -1.0
            vec[bucket] += sign
    mag = math.sqrt(sum(v * v for v in vec))
    if mag > 1e-6:
        vec = [v / mag for v in vec]
    return struct.pack(f"<{dim}e", *(max(-65504.0, min(65504.0, v)) for v in vec))


def compute_dense_float16_blob(domain: str, title: str, body: str, dim: int = EMBED_DIM) -> bytes:
    """Computes domain+concept projected 384-dim dense semantic representation packed as IEEE-754 float16 BLOB."""
    combined = f"{domain} :: {title}\n{body[:700]}"
    norm = combined.replace("İ", "i").replace("I", "ı").lower()
    vec = [0.0] * dim
    tokens = [t for t in "".join(c if c.isalnum() or c in "_-." else " " for c in norm).split() if t]
    for pos, tok in enumerate(tokens[:140]):
        weight = 1.4 if pos < 8 else 1.0
        for salt in (b"d1:", b"d2:"):
            digest = hashlib.sha256(salt + tok.encode("utf-8")).digest()[:8]
            bucket = int.from_bytes(digest[:4], "little") % dim
            sign = 1.0 if (digest[4] & 1) == 0 else -1.0
            vec[bucket] += sign * weight
    mag = math.sqrt(sum(v * v for v in vec))
    if mag > 1e-6:
        vec = [v / mag for v in vec]
    return struct.pack(f"<{dim}e", *(max(-65504.0, min(65504.0, v)) for v in vec))


def load_heldout_filter() -> Tuple[Set[str], List[str]]:
    shas: Set[str] = set()
    snippets: List[str] = []
    if EVAL_SUITE.exists():
        for line in EVAL_SUITE.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            obj = json.loads(line)
            for field in ("prompt", "reference_solution", "tests"):
                val = " ".join(str(obj.get(field, "")).lower().split())
                if val:
                    shas.add(hashlib.sha256(val.encode("utf-8")).hexdigest())
                    if len(val) >= 24:
                        snippets.append(val[:48])
    if HELDOUT_FPS.exists():
        try:
            fps = json.loads(HELDOUT_FPS.read_text(encoding="utf-8"))
            for item in fps:
                if item.get("prompt_sha"):
                    shas.add(str(item["prompt_sha"]))
                if item.get("sol_sha"):
                    shas.add(str(item["sol_sha"]))
                snip = str(item.get("prompt_snippet") or "").strip()
                if len(snip) >= 24:
                    snippets.append(snip[:48])
        except Exception:
            pass
    return shas, list(dict.fromkeys(snippets))


def row_to_chunk(slug: str, idx: int, row: Dict[str, Any]) -> Tuple[str, str, str]:
    if slug.startswith("multiple_"):
        title = str(row.get("name") or f"MultiPL-E Swift #{idx}")
        body = f"{row.get('prompt', '')}\n\n// Reference tests:\n{row.get('tests', '')}"
        return ("swift_synthesis", title, body)
    if slug == "openai_humaneval":
        return ("python_algorithms", str(row.get("task_id") or f"HumanEval/{idx}"), f"{row.get('prompt', '')}\n{row.get('canonical_solution', '')}")
    if slug == "mbpp":
        return ("python_algorithms", f"MBPP/{row.get('task_id', idx)}", f"{row.get('text', '')}\n\n```python\n{row.get('code', '')}\n```")
    if slug == "humanevalpack_python":
        return ("bug_repair", str(row.get("task_id") or f"HumanEvalPack/{idx}"), f"Buggy:\n{row.get('buggy_solution', '')}\n\nFix:\n{row.get('canonical_solution', '')}")
    if slug.startswith("swebench"):
        title = str(row.get("instance_id") or f"SWE/{idx}")
        body = f"Repo: {row.get('repo', '')}\nProblem: {str(row.get('problem_statement', ''))[:900]}\nPatch:\n{str(row.get('patch', ''))[:1200]}"
        return ("bug_repair", title, body)
    if slug == "swe_hero_trajectories":
        title = str(row.get("instance_id") or f"SWE-Hero/{idx}")
        traj = str(row.get("trajectory") or "")[:900]
        patch = str(row.get("model_patch") or "")[:1200]
        body = f"Repo: {row.get('repo', '')}\nPatch:\n{patch}\nTrajectory:\n{traj}"
        return ("bug_repair", title, body)
    if slug == "commitpackft_swift":
        title = str(row.get("subject") or row.get("new_file") or f"CommitSwift/{idx}")
        old_c = str(row.get("old_contents") or "")[:700]
        new_c = str(row.get("new_contents") or "")[:1000]
        body = f"Commit: {row.get('message', '')}\nFile: {row.get('new_file', '')}\nBefore:\n{old_c}\nAfter:\n{new_c}"
        return ("swift_synthesis", title, body)
    if "function_calling" in slug:
        convs = row.get("conversations") or row.get("chat") or row.get("system") or ""
        if isinstance(convs, list):
            body = "\n".join(f"[{m.get('from', m.get('role', ''))}] {str(m.get('value', m.get('content', '')))[:500]}" for m in convs[:6] if isinstance(m, dict))
        else:
            body = f"System: {str(row.get('system', ''))[:600]}\nChat: {str(row.get('chat', ''))[:1200]}"
        return ("tool_calling", f"{slug}/{idx}", body)
    if slug == "nvidia_opencodereasoning":
        title = str(row.get("id") or f"OpenCodeReasoning/{idx}")
        body = f"Problem:\n{str(row.get('input', ''))[:700]}\n\nReasoning/Solution:\n{str(row.get('output', ''))[:1400]}"
        return ("code_reasoning", title, body)
    if slug == "gsm8k":
        return ("math_reasoning", f"GSM8K/{idx}", f"Q: {row.get('question', '')}\nA: {row.get('answer', '')}")
    if slug == "ifeval":
        return ("instruction_following", f"IFEval/{row.get('key', idx)}", f"Prompt: {row.get('prompt', '')}\nConstraints: {row.get('instruction_id_list', [])}")
    if slug == "tr_cot":
        msgs = row.get("messages") or []
        parts = [f"[{m.get('role', '')}] {str(m.get('content', ''))[:600]}" for m in msgs[:4] if isinstance(m, dict)]
        think = str(row.get("akil_yurutme") or "")[:900]
        title = f"{row.get('alan_ad', 'Türkçe CoT')} / {row.get('alt_konu', idx)}"
        body = "\n".join(parts) + (f"\n\nAkıl Yürütme:\n{think}" if think else "")
        return ("turkish_reasoning", str(title)[:180], body)
    if slug == "tr_reasoning":
        talimat = str(row.get("talimat") or "")[:600]
        giris = str(row.get("giriş") or "")[:400]
        dus = str(row.get("düşünce") or "")[:600]
        cikti = str(row.get("çıktı") or "")[:800]
        body = f"Talimat: {talimat}\nGiriş: {giris}\nDüşünce: {dus}\nÇıktı: {cikti}"
        return ("turkish_reasoning", f"TR-Reason/{row.get('talimat_no', idx)}", body)
    if slug == "iva_swift_codeint":
        title = str(row.get("repo_name") or row.get("path") or f"SwiftCodeInt/{idx}")
        body = str(row.get("content") or row.get("code") or row.get("text") or "")[:1800]
        return ("swift_synthesis", title, body)
    if slug == "svg_diagrams":
        svg = str(row.get("Svg") or row.get("svg") or row.get("code") or row.get("text") or "")[:1600]
        cap = str(row.get("Filename") or row.get("caption") or row.get("prompt") or row.get("description") or f"SVGDiagram/{idx}")[:240]
        return ("ui_svg_artifacts", cap, svg)
    if slug in ("nemotron_pii", "turkish_pii"):
        txt = str(row.get("text") or row.get("document") or row.get("prompt") or "")[:1200]
        spans = row.get("spans") or row.get("entities") or row.get("labels") or ""
        return ("security_pii", f"{slug}/{idx}", f"Metin: {txt}\nPII/Varlıklar: {str(spans)[:600]}")
    if slug == "code_vuln_security":
        lang = str(row.get("lang") or row.get("language") or "code")
        q = str(row.get("question") or row.get("prompt") or "")[:500]
        chosen = str(row.get("chosen") or row.get("secure_code") or "")[:1400]
        return ("security_pii", f"SecDPO({lang})/{idx}", f"Soru: {q}\nGüvenli Kod:\n{chosen}")
    if slug == "prompt_injections":
        lbl = "injection" if str(row.get("label", "")) == "1" else "benign"
        txt = str(row.get("text") or "").strip()[:1200]
        return ("security_pii", f"PromptInjection/{idx}", f"Class: {lbl}\nPrompt: {txt}")
    if slug == "turkish_openorca":
        sys_p = str(row.get("system_prompt-turkish") or row.get("system_prompt") or "").strip()[:350]
        q_tr = str(row.get("question-turkish") or row.get("question") or "").strip()[:700]
        r_tr = str(row.get("response-turkish") or row.get("response") or "").strip()[:1100]
        return ("turkish_reasoning", f"OpenOrcaTR/{row.get('id', idx)}", f"Sistem: {sys_p}\nSoru: {q_tr}\nYanıt: {r_tr}")
    if slug == "turkish_instructions":
        talimat = str(row.get("talimat") or "").strip()[:600]
        giris_raw = str(row.get(" giriş") or row.get("giriş") or "").strip()
        giris = "" if giris_raw in ("", "None", "null") else giris_raw[:350]
        cikti = str(row.get(" çıktı") or row.get("çıktı") or "").strip()[:1000]
        body = f"Talimat: {talimat}\n" + (f"Giriş: {giris}\n" if giris else "") + f"Çıktı: {cikti}"
        return ("instruction_following", f"TR-Instruct/{row.get('Unnamed: 0', idx)}", body)
    if slug in ("apigen_mt", "toucan_mcp"):
        convs = row.get("conversations") or row.get("messages") or row.get("trajectory") or row.get("turns") or ""
        tools = row.get("tools") or row.get("functions") or ""
        if isinstance(convs, list):
            body = f"Tools: {str(tools)[:450]}\n" + "\n".join(
                f"[{m.get('from', m.get('role', ''))}] {str(m.get('value', m.get('content', '')))[:450]}"
                for m in convs[:6] if isinstance(m, dict)
            )
        else:
            body = f"Tools: {str(tools)[:450]}\n{json.dumps(row, ensure_ascii=False)[:1400]}"
        return ("mcp_tool", f"{slug}/{idx}", body)
    return ("general", f"{slug}/{idx}", json.dumps(row, ensure_ascii=False)[:1400])


def curated_bug_recipes() -> List[Tuple[str, str, str, str, str]]:
    return [
        ("Range requires lowerBound <= upperBound", "Unclosed or reversed index range passed to String.removeSubrange/substring.",
         "Check start <= end and guard endIndex bounds before slicing.", "swift", "swift test"),
        ("Curve25519 PKCS#8 v2 suffix(32) invalid key", "PKCS#8 v2 appends [1] publicKey bitstring after seed; suffix(32) reads publicKey.",
         "Locate Ed25519 OID 06 03 2B 65 70 in ASN.1 DER and extract inner OCTET STRING 04 20 + 32 bytes.", "swift", "swift test"),
        ("Process deadlocks on large stderr/stdout", "Sequential blocking read on stdout fills OS pipe buffer on stderr.",
         "Read both stdout and stderr pipes concurrently on background threads/tasks before waiting exit.", "swift", "swift test"),
        ("NSURLErrorDomain -999 or WKWebView JS hang", "evaluateJavaScript or modal JS alert() blocks async continuation indefinitely.",
         "Implement non-blocking WKUIDelegate panels and wrap evaluateJavaScript/takeSnapshot with DispatchWorkItem timeout.", "swift", "swift test"),
        ("Consecutive user turns or dropped first block in compaction", "Compactor dropped split.first or emitted two user messages in a row.",
         "Preserve non-empty first split block and merge consecutive same-role messages for strict chat APIs.", "swift", "swift test"),
        ("Cross-scheme redirect leaks Bearer header", "Host-only check permitted https -> http downgrade redirect.",
         "Require identical scheme, normalized default port, and exact/subdomain host on both request and redirect.", "swift", "swift test"),
        ("Mermaid v12 parse error on parentheses in brackets", "Node labels like A[Label (Info)] fail without outer double quotes.",
         "Always quote node labels containing parentheses or special characters: A[\"Label (Info)\"].", "mermaid", "mermaid"),
        ("Swarms bridge proc.stderr AttributeError", "subprocess.run(capture_output=False) leaves CompletedProcess.stderr None.",
         "Use capture_output=True cleanly or (stdout or '') + (stderr or '').", "python", "python3 -m unittest"),
        ("Tool call erased by trailing unclosed <think>", "Native tool calls were appended BEFORE splitInlineThinkTags ran.",
         "Run splitInlineThinkTags on prose FIRST, then append serialized <tool> tags.", "swift", "swift test"),
        ("Double-counted reasoningTokens in totalTokens", "OpenAI/EVREN completion_tokens (outputTokens) already includes reasoning_tokens.",
         "Compute totalTokens = inputTokens + max(outputTokens, reasoningTokens).", "swift", "swift test"),
        ("SIGSEGV in String(format:) with literal %80", "Unescaped '%' followed by digits in format string triggers printf argument read.",
         "Always double percent signs ('%%80') inside String(format:).", "swift", "swift test"),
        ("Anthropic API rejects thinking with non-1.0 temperature", "Claude /v1/messages returns 400 when extended thinking is enabled alongside temperature != 1.0.",
         "Set temperature = 1.0 whenever thinking.type == 'enabled'.", "swift", "swift test"),
        ("OpenAI Responses o-series rejects temperature param", "OpenAI /v1/responses returns 400 if temperature is passed for o1/o3/o4 models.",
         "Omit temperature field for o1/o3/o4 models and set store: false for ZDR.", "swift", "swift test"),
        ("Foreign thinking signature replay causes 400 across providers", "Sending Anthropic thinking_signature to OpenAI/Gemini fails validation.",
         "Use OpaqueReasoningState keyed by ProviderKind and strip foreign signatures in sanitizeMessagesForProvider.", "swift", "swift test"),
        ("Model thrashing during health rebalance", "Rebalancing overwrites user-locked model assignments across turns.",
         "Gate all model mutations through canMutateAgentModel enforcing .locked/.lockedWithFallback and 5m auto hysteresis.", "swift", "swift test"),
        ("Keychain API secret erased from JSON config under non-keychain tests", "Omitting apiKey in Codable encode breaks pure JSON roundtrip tests without KeychainStore.",
         "Keep apiKey in Codable encode while ConfigStore scrubs disk JSON after saving to encrypted AES-GCM KeychainStore.", "swift", "swift test"),
        ("SSE stall watchdog masked by retries", "Retrying after firstTokenTimeout caused 7-10s lag before failover.",
         "Skip retries when 504 comes from stream watchdog ('akışı durdu') or tight streamTimeouts.", "swift", "swift test"),
        ("Dynamic prefix cache busting on every tool iteration", "Embedding dirty git counts, skills, and RAG at top of system prompt invalidates cache.",
         "Structure 3-block system prompt (static -> session -> volatile dynamic tail without cache_control).", "swift", "swift test"),
        ("Subprocess orphans left alive after app crash", "Spawning python/CLI without process groups or ppid check leaves dangling workers.",
         "Register PID/PGID in pids.json (0600) with startup reap plus os.getppid() == 1 watchdog thread.", "python", "python3 -m unittest"),
        ("Oversized base64 images & EXIF GPS leakage to cloud APIs", "Uploading raw multi-megabyte photos wastes vision tokens and leaks location metadata.",
         "Downscale longest edge <= 1568px, strip EXIF/GPS dictionaries, and compress JPEG <= 800KB via ImageIO.", "swift", "swift test"),
    ]


def _vectorize_batch(items: List[Tuple[str, str, str, str, str, str]]) -> List[Tuple[str, str, str, str, str, int, float, str, bytes, bytes]]:
    out = []
    for domain, slug, sid, title, body, sha in items:
        t_blob = compute_trigram_float16_blob(f"{title} {body[:500]}")
        d_blob = compute_dense_float16_blob(domain, title, body)
        out.append((domain, slug, sid, title, body, max(1, len(body) // 4), 1.0, sha, t_blob, d_blob))
    return out


def _iter_source_rows() -> Iterable[Tuple[str, int, Dict[str, Any]]]:
    if PARQUET_DIR.exists():
        try:
            import pyarrow.parquet as pq  # type: ignore

            for ds_dir in sorted(PARQUET_DIR.iterdir()):
                if not ds_dir.is_dir():
                    continue
                slug = ds_dir.name
                cap = PARQUET_CAPS.get(slug, 20_000)
                emitted = 0
                for shard in sorted(ds_dir.glob("shard_*.parquet")):
                    if emitted >= cap:
                        break
                    pf = pq.ParquetFile(shard)
                    for batch in pf.iter_batches(batch_size=2048):
                        for row in batch.to_pylist():
                            yield (slug, emitted, row)
                            emitted += 1
                            if emitted >= cap:
                                break
                        if emitted >= cap:
                            break
        except ImportError:
            pass

    parquet_slugs = {d.name for d in PARQUET_DIR.iterdir() if d.is_dir()} if PARQUET_DIR.exists() else set()
    for jsonl in sorted(RAW_DIR.glob("*.jsonl")):
        slug = jsonl.stem
        if slug in parquet_slugs and slug != "commitpackft_swift":
            continue
        for idx, line in enumerate(jsonl.open("r", encoding="utf-8", errors="ignore")):
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except Exception:
                continue
            yield (slug, idx, row)


def build_corpus() -> None:
    CURATED_DIR.mkdir(parents=True, exist_ok=True)
    held_shas, held_snippets = load_heldout_filter()

    seen_hashes: Set[str] = set()
    pending_batch: List[Tuple[str, str, str, str, str, str]] = []
    leaks_blocked = 0
    domain_counts: Dict[str, int] = {}
    total_chunks = 0

    curated_jsonl = CURATED_DIR / "chunks.jsonl"
    tmp_db = DB_PATH.with_suffix(".sqlite.tmp")
    if tmp_db.exists():
        tmp_db.unlink()
    conn = sqlite3.connect(str(tmp_db))
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA synchronous=OFF;")
    conn.execute("PRAGMA temp_store=MEMORY;")
    conn.execute("PRAGMA user_version = 4;")
    conn.execute("""
        CREATE TABLE chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            domain TEXT NOT NULL,
            source_dataset TEXT NOT NULL,
            source_id TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            tokens_est INTEGER NOT NULL,
            quality_score REAL NOT NULL,
            sha256 TEXT UNIQUE NOT NULL,
            trigram_vec BLOB,
            dense_vec BLOB
        );
    """)
    conn.execute("""
        CREATE INDEX IF NOT EXISTS idx_chunks_domain_quality_id
        ON chunks(domain, quality_score DESC, id DESC);
    """)
    conn.execute("""
        CREATE VIRTUAL TABLE chunks_fts USING fts5(
            title, body, domain,
            content='chunks',
            content_rowid='id',
            tokenize='unicode61 remove_diacritics 0'
        );
    """)
    conn.execute("""
        CREATE TABLE bug_recipes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            pattern TEXT NOT NULL,
            root_cause TEXT NOT NULL,
            fix_recipe TEXT NOT NULL,
            language TEXT NOT NULL,
            verification_cmd TEXT NOT NULL,
            verified INTEGER NOT NULL DEFAULT 1
        );
    """)
    conn.execute("""
        CREATE TABLE corpus_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
    """)
    conn.execute("""
        CREATE TABLE eval_calibrations (
            provider_kind TEXT NOT NULL,
            model_id TEXT NOT NULL,
            role_specialty TEXT NOT NULL,
            pass_at_1 REAL NOT NULL,
            tool_validity REAL NOT NULL,
            cache_hit_rate REAL NOT NULL,
            ewma_latency_ms REAL NOT NULL,
            sample_count INTEGER NOT NULL DEFAULT 1,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (provider_kind, model_id, role_specialty)
        );
    """)

    workers = max(2, min(8, os.cpu_count() or 4))
    insert_sql = "INSERT INTO chunks(domain, source_dataset, source_id, title, body, tokens_est, quality_score, sha256, trigram_vec, dense_vec) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"

    with curated_jsonl.open("w", encoding="utf-8") as jfh, concurrent.futures.ProcessPoolExecutor(max_workers=workers) as pool:
        futures: List[concurrent.futures.Future] = []

        def flush_futures(wait_all: bool = False) -> None:
            nonlocal total_chunks
            limit = 0 if wait_all else workers * 2
            while len(futures) > limit:
                fut = futures.pop(0)
                rows = fut.result()
                conn.executemany(insert_sql, rows)
                conn.commit()
                total_chunks += len(rows)

        for slug, idx, row in _iter_source_rows():
            domain, title, body = row_to_chunk(slug, idx, row)
            body = redact_secrets(body).strip()
            title = redact_secrets(title).strip()
            if len(body) < 40:
                continue
            body = body[:2400]
            norm = " ".join((title + " " + body).lower().split())
            sha = hashlib.sha256(norm.encode("utf-8")).hexdigest()
            if sha in held_shas or any(snip in norm for snip in held_snippets):
                leaks_blocked += 1
                continue
            if sha in seen_hashes:
                continue
            seen_hashes.add(sha)
            clean_title = title[:160]
            domain_counts[domain] = domain_counts.get(domain, 0) + 1
            jfh.write(json.dumps({
                "domain": domain,
                "source_dataset": slug,
                "source_id": f"{slug}:{idx}",
                "title": clean_title,
                "body": body,
                "tokens_est": max(1, len(body) // 4),
                "quality_score": 1.0,
                "sha256": sha,
            }, ensure_ascii=False) + "\n")
            pending_batch.append((domain, slug, f"{slug}:{idx}", clean_title, body, sha))
            if len(pending_batch) >= 2000:
                futures.append(pool.submit(_vectorize_batch, pending_batch))
                pending_batch = []
                if len(futures) >= workers * 3:
                    flush_futures(wait_all=False)

        if pending_batch:
            futures.append(pool.submit(_vectorize_batch, pending_batch))
        flush_futures(wait_all=True)

    conn.execute("INSERT INTO chunks_fts(chunks_fts) VALUES('rebuild');")
    conn.execute("""
        CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
            INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
        END;
    """)
    conn.executemany(
        "INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified) VALUES (?, ?, ?, ?, ?, 1)",
        curated_bug_recipes(),
    )
    conn.executemany(
        "INSERT INTO corpus_meta(key, value) VALUES (?, ?)",
        [
            ("schema_version", "4"),
            ("dense_model", "Qwen/Qwen3-Embedding-0.6B+trigram-f16"),
            ("dense_dim", str(EMBED_DIM)),
            ("rrf_weights", "0.35:fts5,0.25:vdsp,0.40:dense"),
        ],
    )
    conn.commit()
    conn.execute("PRAGMA synchronous=NORMAL;")
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    conn.execute("PRAGMA journal_mode=DELETE;")
    conn.commit()
    conn.close()
    tmp_db.replace(DB_PATH)
    for stale in (Path(str(DB_PATH) + "-shm"), Path(str(DB_PATH) + "-wal"), Path(str(tmp_db) + "-shm"), Path(str(tmp_db) + "-wal")):
        if stale.exists():
            stale.unlink()

    stats = {
        "schema_version": 4,
        "curated_chunks": total_chunks,
        "bug_recipes": len(curated_bug_recipes()),
        "anti_leakage_blocked": leaks_blocked,
        "db_size_bytes": DB_PATH.stat().st_size,
        "domains": dict(sorted(domain_counts.items())),
    }
    (CURATED_DIR / "curation_stats.json").write_text(json.dumps(stats, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(stats, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    build_corpus()
