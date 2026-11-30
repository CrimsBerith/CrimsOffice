#!/usr/bin/env python3
"""Downloads the v8.0 zero-training local acceleration pack into Data/ on /Volumes/DATA:
- Data/models/Qwen3-Embedding-0.6B & Qwen3-Reranker-0.6B-turkish-triplet (~3.6 GB)
- Data/curated/parquet/ multi-shard HuggingFace datasets (~6-8 GB curated parquet backup)
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import sys
from pathlib import Path
from typing import Any, Dict, List

DATA_ROOT = Path(__file__).resolve().parent
MODELS_DIR = DATA_ROOT / "models"
PARQUET_DIR = DATA_ROOT / "curated" / "parquet"
RAW_DIR = DATA_ROOT / "raw"

os.environ["HF_HOME"] = str(MODELS_DIR)
os.environ["HF_HUB_CACHE"] = str(MODELS_DIR / "hub")
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

import httpx  # noqa: E402
from huggingface_hub import hf_hub_download, snapshot_download  # noqa: E402

PARQUET_DATASETS: List[Dict[str, Any]] = [
    {"slug": "iva_swift_codeint", "repo": "mvasiliniuc/iva-swift-codeint", "max_shards": 7, "domain": "swift_synthesis"},
    {"slug": "swe_hero_trajectories", "repo": "nvidia/SWE-Hero-openhands-trajectories", "max_shards": 14, "domain": "bug_repair"},
    {"slug": "toucan_mcp", "repo": "Agent-Ark/Toucan-1.5M", "max_shards": 20, "domain": "mcp_tool"},
    {"slug": "nvidia_opencodereasoning", "repo": "nvidia/OpenCodeReasoning", "max_shards": 10, "domain": "code_reasoning"},
    {"slug": "tr_cot", "repo": "AlicanKiraz0/Turkish-CoT-Instruct-Dataset", "max_shards": 1, "domain": "turkish_reasoning"},
    {"slug": "tr_reasoning", "repo": "erayalp/turkish-reasoning-instructions", "max_shards": 1, "domain": "turkish_reasoning"},
    {"slug": "nemotron_pii", "repo": "nvidia/Nemotron-PII", "max_shards": 2, "domain": "security_pii"},
    {"slug": "code_vuln_security", "repo": "CyberNative/Code_Vulnerability_Security_DPO", "max_shards": 1, "domain": "security_pii"},
    {"slug": "apigen_mt", "repo": "Salesforce/APIGen-MT-5k", "max_shards": 1, "domain": "mcp_tool"},
    {"slug": "hermes_function_calling", "repo": "NousResearch/hermes-function-calling-v1", "max_shards": 5, "domain": "tool_calling"},
    {"slug": "glaive_function_calling", "repo": "glaiveai/glaive-function-calling-v2", "max_shards": 1, "domain": "tool_calling"},
    {"slug": "svg_diagrams", "repo": "starvector/svg-diagrams", "max_shards": 4, "domain": "ui_svg_artifacts"},
    {"slug": "prompt_injections", "repo": "deepset/prompt-injections", "max_shards": 2, "domain": "security_pii"},
    {"slug": "turkish_openorca", "repo": "malhajar/OpenOrca-tr", "max_shards": 2, "domain": "turkish_reasoning"},
    {"slug": "turkish_instructions", "repo": "merve/turkish_instructions", "max_shards": 2, "domain": "turkish_reasoning"},
]

MODELS = [
    ("Qwen3-Embedding-0.6B", "Qwen/Qwen3-Embedding-0.6B"),
    ("Qwen3-Reranker-0.6B-turkish-triplet", "seroe/Qwen3-Reranker-0.6B-turkish-triplet"),
]


def download_models() -> List[Dict[str, Any]]:
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    results = []
    for folder, repo_id in MODELS:
        target = MODELS_DIR / folder
        print(f"Downloading model {repo_id} -> {target}", flush=True)
        snapshot_download(
            repo_id=repo_id,
            local_dir=str(target),
            max_workers=6,
        )
        size_bytes = sum(p.stat().st_size for p in target.rglob("*") if p.is_file())
        results.append({"repo": repo_id, "local_dir": str(target), "size_bytes": size_bytes})
        print(f"Finished {repo_id}: {size_bytes / 1e9:.2f} GB", flush=True)
    return results


def _download_file(url: str, dest: Path) -> Dict[str, Any]:
    if dest.exists() and dest.stat().st_size > 10_000:
        return {"file": dest.name, "bytes": dest.stat().st_size, "status": "cached"}
    tmp = dest.with_suffix(dest.suffix + ".part")
    with httpx.Client(timeout=180.0, follow_redirects=True) as client:
        with client.stream("GET", url, headers={"User-Agent": "ClawOffice-Pack/8.0"}) as r:
            r.raise_for_status()
            with tmp.open("wb") as fh:
                for chunk in r.iter_bytes(chunk_size=1024 * 1024):
                    fh.write(chunk)
    tmp.replace(dest)
    return {"file": dest.name, "bytes": dest.stat().st_size, "status": "downloaded"}


def download_parquet_datasets() -> List[Dict[str, Any]]:
    PARQUET_DIR.mkdir(parents=True, exist_ok=True)
    summary: List[Dict[str, Any]] = []
    tasks: List[tuple[str, str, Path]] = []

    with httpx.Client(timeout=20.0, follow_redirects=True) as client:
        for spec in PARQUET_DATASETS:
            slug = spec["slug"]
            repo = spec["repo"]
            max_shards = int(spec["max_shards"])
            ds_dir = PARQUET_DIR / slug
            ds_dir.mkdir(parents=True, exist_ok=True)

            r = client.get(f"https://huggingface.co/api/datasets/{repo}/parquet")
            if r.status_code != 200:
                print(f"WARN parquet API {r.status_code} for {repo}", file=sys.stderr, flush=True)
                continue
            urls: List[str] = []
            for cfg in r.json().values():
                for lst in cfg.values():
                    urls.extend(lst)
            picked = urls[:max_shards]
            for idx, u in enumerate(picked):
                dest = ds_dir / f"shard_{idx:03d}.parquet"
                tasks.append((slug, u, dest))

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        futs = {pool.submit(_download_file, url, dest): (slug, dest) for slug, url, dest in tasks}
        per_slug: Dict[str, Dict[str, Any]] = {}
        for fut in concurrent.futures.as_completed(futs):
            slug, dest = futs[fut]
            rec = fut.result()
            cur = per_slug.setdefault(slug, {"slug": slug, "shards": 0, "bytes": 0})
            cur["shards"] += 1
            cur["bytes"] += int(rec["bytes"])
            print(f"[{slug}] {rec['file']} -> {rec['bytes'] / 1e6:.1f} MB ({rec['status']})", flush=True)
        summary.extend(per_slug.values())

    # Also pull commitpackft Swift JSONL
    commit_dest = RAW_DIR / "commitpackft_swift.jsonl"
    if not commit_dest.exists() or commit_dest.stat().st_size < 10_000:
        dl = hf_hub_download(
            repo_id="bigcode/commitpackft",
            repo_type="dataset",
            filename="data/swift/data.jsonl",
            local_dir=str(PARQUET_DIR / "commitpackft_tmp"),
        )
        src_p = Path(dl)
        if src_p.exists():
            src_p.replace(commit_dest)
    if commit_dest.exists():
        summary.append({"slug": "commitpackft_swift", "shards": 1, "bytes": commit_dest.stat().st_size})

    return summary


def main() -> None:
    mode = sys.argv[1] if len(sys.argv) > 1 else "all"
    out: Dict[str, Any] = {}
    if mode in ("all", "models"):
        out["models"] = download_models()
    if mode in ("all", "datasets"):
        out["datasets"] = download_parquet_datasets()
    manifest_path = DATA_ROOT / "v8_pack_manifest.json"
    manifest_path.write_text(json.dumps(out, indent=2), encoding="utf-8")
    total_bytes = sum(m["size_bytes"] for m in out.get("models", [])) + sum(d["bytes"] for d in out.get("datasets", []))
    print(f"\n=== V8.0 PACK COMPLETE: {total_bytes / 1e9:.2f} GB -> {manifest_path} ===", flush=True)


if __name__ == "__main__":
    main()
