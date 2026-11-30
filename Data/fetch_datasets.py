#!/usr/bin/env python3
"""Downloads a balanced, non-gated slice of 11 public HuggingFace datasets into Data/raw."""

from __future__ import annotations

import asyncio
import hashlib
import json
import sys
from pathlib import Path
from typing import Any, Dict, List, Tuple

import httpx

DATA_ROOT = Path(__file__).resolve().parent
RAW_DIR = DATA_ROOT / "raw"

DATASET_SPECS: List[Dict[str, Any]] = [
    {"slug": "openai_humaneval", "dataset": "openai/openai_humaneval", "config": "openai_humaneval", "split": "test", "limit": 164},
    {"slug": "mbpp", "dataset": "google-research-datasets/mbpp", "config": "full", "split": "test", "limit": 300},
    {"slug": "multiple_humaneval_swift", "dataset": "nuprl/MultiPL-E", "config": "humaneval-swift", "split": "test", "limit": 160},
    {"slug": "multiple_mbpp_swift", "dataset": "nuprl/MultiPL-E", "config": "mbpp-swift", "split": "test", "limit": 200},
    {"slug": "humanevalpack_python", "dataset": "bigcode/humanevalpack", "config": "python", "split": "test", "limit": 164},
    {"slug": "swebench_lite", "dataset": "SWE-bench/SWE-bench_Lite", "config": "default", "split": "test", "limit": 200},
    {"slug": "swebench_smith", "dataset": "SWE-bench/SWE-smith", "config": "default", "split": "train", "limit": 150},
    {"slug": "hermes_function_calling", "dataset": "NousResearch/hermes-function-calling-v1", "config": "default", "split": "train", "limit": 300},
    {"slug": "glaive_function_calling", "dataset": "glaiveai/glaive-function-calling-v2", "config": "default", "split": "train", "limit": 300},
    {"slug": "nvidia_opencodereasoning", "dataset": "nvidia/OpenCodeReasoning", "config": "split_0", "split": "split_0", "limit": 200},
    {"slug": "gsm8k", "dataset": "openai/gsm8k", "config": "main", "split": "train", "limit": 250},
    {"slug": "ifeval", "dataset": "google/IFEval", "config": "default", "split": "train", "limit": 250},
    {"slug": "tr_cot", "dataset": "AlicanKiraz0/Turkish-CoT-Instruct-Dataset", "config": "default", "split": "train", "limit": 500},
    {"slug": "tr_reasoning", "dataset": "erayalp/turkish-reasoning-instructions", "config": "default", "split": "train", "limit": 400},
    {"slug": "iva_swift_codeint", "dataset": "mvasiliniuc/iva-swift-codeint", "config": "default", "split": "train", "limit": 600},
    {"slug": "svg_diagrams", "dataset": "starvector/svg-diagrams", "config": "default", "split": "train", "limit": 300},
    {"slug": "nemotron_pii", "dataset": "nvidia/Nemotron-PII", "config": "default", "split": "train", "limit": 300},
    {"slug": "turkish_pii", "dataset": "tugrulkaya/turkish-pii-dataset", "config": "default", "split": "train", "limit": 300},
    {"slug": "code_vuln_security", "dataset": "CyberNative/Code_Vulnerability_Security_DPO", "config": "default", "split": "train", "limit": 400},
    {"slug": "apigen_mt", "dataset": "Salesforce/APIGen-MT-5k", "config": "dataset", "split": "train", "limit": 400},
    {"slug": "toucan_mcp", "dataset": "Agent-Ark/Toucan-1.5M", "config": "Kimi-K2", "split": "train", "limit": 400},
]

BASE = "https://datasets-server.huggingface.co"


async def resolve_split(client: httpx.AsyncClient, dataset: str, preferred_config: str, preferred_split: str) -> Tuple[str, str]:
    try:
        r = await client.get(f"{BASE}/splits", params={"dataset": dataset}, timeout=20.0)
        if r.status_code == 200:
            splits = r.json().get("splits") or []
            for s in splits:
                if s.get("config") == preferred_config and s.get("split") == preferred_split:
                    return preferred_config, preferred_split
            for s in splits:
                if s.get("config") == preferred_config:
                    return s["config"], s["split"]
            if splits:
                return splits[0]["config"], splits[0]["split"]
    except Exception:
        pass
    return preferred_config, preferred_split


async def fetch_one(client: httpx.AsyncClient, sem: asyncio.Semaphore, spec: Dict[str, Any]) -> Dict[str, Any]:
    slug = spec["slug"]
    out_path = RAW_DIR / f"{slug}.jsonl"
    target_limit = int(spec["limit"])

    if out_path.exists() and out_path.stat().st_size > 1000:
        existing_lines = sum(1 for _ in out_path.open("r", encoding="utf-8", errors="ignore"))
        if existing_lines >= min(target_limit, 50):
            sha = hashlib.sha256(out_path.read_bytes()).hexdigest()
            return {"slug": slug, "dataset": spec["dataset"], "rows": existing_lines, "status": "cached", "sha256": sha}

    async with sem:
        cfg, split = await resolve_split(client, spec["dataset"], spec["config"], spec["split"])
        rows: List[Dict[str, Any]] = []
        offset = 0
        page_size = 100
        retries = 0
        while len(rows) < target_limit:
            length = min(page_size, target_limit - len(rows))
            try:
                resp = await client.get(
                    f"{BASE}/rows",
                    params={"dataset": spec["dataset"], "config": cfg, "split": split, "offset": offset, "length": length},
                    timeout=35.0,
                )
                if resp.status_code in (429, 500, 502, 503, 504) and retries < 3:
                    retries += 1
                    await asyncio.sleep(1.2 * retries)
                    continue
                if resp.status_code != 200:
                    break
                payload = resp.json()
                batch = payload.get("rows") or []
                if not batch:
                    break
                for item in batch:
                    row = item.get("row")
                    if isinstance(row, dict):
                        rows.append(row)
                offset += len(batch)
                retries = 0
                if len(batch) < length:
                    break
            except Exception:
                if retries < 2:
                    retries += 1
                    await asyncio.sleep(1.0)
                    continue
                break

        tmp = out_path.with_suffix(".jsonl.tmp")
        with tmp.open("w", encoding="utf-8") as fh:
            for row in rows:
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")
        tmp.replace(out_path)
        sha = hashlib.sha256(out_path.read_bytes()).hexdigest() if out_path.exists() else ""
        return {
            "slug": slug,
            "dataset": spec["dataset"],
            "config": cfg,
            "split": split,
            "rows": len(rows),
            "status": "downloaded" if rows else "empty",
            "sha256": sha,
        }


async def main() -> None:
    RAW_DIR.mkdir(parents=True, exist_ok=True)
    sem = asyncio.Semaphore(4)
    async with httpx.AsyncClient(headers={"User-Agent": "ClawOffice-DataBuilder/4.0"}, follow_redirects=True) as client:
        results = await asyncio.gather(*(fetch_one(client, sem, spec) for spec in DATASET_SPECS))

    manifest = {"datasets": results, "total_rows": sum(r["rows"] for r in results)}
    (RAW_DIR / "dataset_manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    if manifest["total_rows"] < 500:
        print("ERROR: Expected at least 500 downloaded dataset rows across public corpus.", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    asyncio.run(main())
